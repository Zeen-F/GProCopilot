import Foundation
import Network

/// 客户端行式 TCP 传输。
///
/// - `connect` 阻塞到连接就绪或超时；
/// - `writeLine` 发送“一行 + LF”；
/// - `readLine` 阻塞到一行可用；返回 `nil` 表示对端关闭；
/// - `timeout == 0` 表示无限等待（用于认证后的读循环）。
protocol AgentTransport: AnyObject {
    func connect(host: String, port: UInt16, timeout: TimeInterval) throws
    func writeLine(_ line: String, timeout: TimeInterval) throws
    func readLine(timeout: TimeInterval) throws -> String?
    func close()
}

/// 基于 Network.framework 的生产传输。
///
/// 接收回调只负责把字节切行；读取方在自己的线程上阻塞等待。
/// `close()` 只取消连接并广播条件变量，不等待读循环退出。
final class NWAgentTransport: AgentTransport {
    /// 与设备端契约一致：单行上限 1 MiB，超限即断开。
    static let maxLineBytes = 1024 * 1024

    private let queue = DispatchQueue(label: "com.silencelee.gprocopilot.agent.transport")
    private let condition = NSCondition()

    private var connection: NWConnection?
    private var buffer: [UInt8] = []
    private var lines: [String] = []
    private var ready = false
    private var closed = false
    private var receiveStarted = false
    private var framingFailed = false
    private var failure: NWError?
    private var lastWaitingError: NWError?

    func connect(host: String, port: UInt16, timeout: TimeInterval) throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port), port != 0 else {
            throw AgentClientError.invalidEndpoint
        }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: parameters)
        let startedAt = Date()

        condition.lock()
        connection = conn
        ready = false
        closed = false
        failure = nil
        lastWaitingError = nil
        conn.stateUpdateHandler = { [weak self] state in
            self?.handleStateChanged(state, connection: conn)
        }
        conn.start(queue: queue)

        let deadline = Date().addingTimeInterval(timeout)
        var timedOut = false
        while !ready && !closed {
            if !condition.wait(until: deadline) {
                timedOut = true
                break
            }
        }
        let readySnapshot = ready
        let failureSnapshot = failure
        let waitingSnapshot = lastWaitingError
        if timedOut {
            closed = true
            connection = nil
        }
        condition.unlock()

        if timedOut {
            let elapsedMs = max(0, Int(Date().timeIntervalSince(startedAt) * 1000))
            conn.stateUpdateHandler = nil
            conn.cancel()
            throw Self.timeoutError(lastWaitingError: waitingSnapshot, elapsedMs: elapsedMs)
        }
        if let failureSnapshot {
            throw AgentClientError.transportFailure(
                DiagnosticErrorDetail.from(nwError: failureSnapshot, stage: .tcpConnect))
        }
        guard readySnapshot else {
            throw AgentClientError.connectionClosed
        }
    }

    /// 将连接超时与最后一次 `.waiting(NWError)` 根因一起保留。
    static func timeoutError(lastWaitingError: NWError?, elapsedMs: Int?) -> AgentClientError {
        guard lastWaitingError != nil else {
            return .connectTimeout
        }
        let detail = DiagnosticErrorDetail.connectTimeout(
            waitingError: lastWaitingError, elapsedMs: elapsedMs)
        return .connectTimedOut(detail)
    }

    func writeLine(_ line: String, timeout: TimeInterval) throws {
        guard !line.contains("\n"), !line.contains("\r") else {
            throw AgentClientError.invalidRequestPayload
        }
        condition.lock()
        guard ready, !closed, let conn = connection else {
            condition.unlock()
            throw AgentClientError.connectionClosed
        }
        condition.unlock()

        let data = Data((line + "\n").utf8)
        let semaphore = DispatchSemaphore(value: 0)
        let result = SendResult()
        conn.send(content: data, completion: .contentProcessed { error in
            result.set(error)
            semaphore.signal()
        })
        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            throw AgentClientError.transportFailure(DiagnosticErrorDetail(
                category: .other,
                stage: .request,
                nwErrorDescription: "send timeout",
                retryable: true))
        }
        if let sendError = result.error {
            if let nwError = sendError as? NWError {
                throw AgentClientError.transportFailure(
                    DiagnosticErrorDetail.from(nwError: nwError, stage: .request))
            }
            throw AgentClientError.transportFailure(
                DiagnosticErrorDetail.from(error: sendError, stage: .request))
        }
    }

    func readLine(timeout: TimeInterval) throws -> String? {
        condition.lock()
        defer { condition.unlock() }
        let deadline = timeout > 0 ? Date().addingTimeInterval(timeout) : Date.distantFuture

        while true {
            if framingFailed { throw AgentClientError.malformedResponse }
            if !lines.isEmpty { return lines.removeFirst() }
            if closed {
                if let failure {
                    throw AgentClientError.transportFailure(
                        DiagnosticErrorDetail.from(nwError: failure, stage: .idle))
                }
                return nil
            }
            if timeout > 0 {
                if !condition.wait(until: deadline) {
                    throw AgentClientError.requestTimeout
                }
            } else {
                condition.wait()
            }
        }
    }

    func close() {
        condition.lock()
        closed = true
        let conn = connection
        connection = nil
        condition.broadcast()
        condition.unlock()
        conn?.stateUpdateHandler = nil
        conn?.cancel()
    }

    // MARK: - Connection callbacks

    private func handleStateChanged(_ state: NWConnection.State, connection conn: NWConnection) {
        var startReceiving = false
        condition.lock()
        if self.connection === conn {
            switch state {
            case .ready:
                ready = true
                lastWaitingError = nil
                if !receiveStarted && !closed {
                    receiveStarted = true
                    startReceiving = true
                }
            case .waiting(let error):
                // 记录 ARP 未解析、无路由或本地网络权限受限等底层原因，供超时错误使用。
                lastWaitingError = error
            case .failed(let error):
                failure = error
                closed = true
            case .cancelled:
                closed = true
            default:
                break
            }
        }
        condition.broadcast()
        condition.unlock()

        if startReceiving {
            receiveLoop(conn)
        }
    }

    private func receiveLoop(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            self.condition.lock()
            if let data, !data.isEmpty, !self.framingFailed {
                do {
                    self.lines.append(contentsOf: try self.appendAndSplit(data))
                } catch {
                    self.framingFailed = true
                    self.closed = true
                }
            }
            if let error, self.failure == nil {
                self.failure = error
            }
            if error != nil || isComplete {
                self.closed = true
            }
            self.condition.broadcast()
            let shouldContinue = !self.closed && self.connection === conn
            self.condition.unlock()

            if shouldContinue {
                self.receiveLoop(conn)
            }
        }
    }

    /// 以 LF 分隔、接受 CRLF；单行不超过 1 MiB，非法 UTF-8 直接失败。
    private func appendAndSplit(_ data: Data) throws -> [String] {
        buffer.append(contentsOf: data)
        var result: [String] = []
        var start = 0
        var index = 0
        while index < buffer.count {
            if buffer[index] == 0x0A {
                var end = index
                if end > start, buffer[end - 1] == 0x0D { end -= 1 }
                guard end - start <= Self.maxLineBytes,
                      let line = String(bytes: buffer[start..<end], encoding: .utf8) else {
                    throw AgentClientError.malformedResponse
                }
                result.append(line)
                start = index + 1
            }
            index += 1
        }
        if start > 0 {
            buffer.removeFirst(start)
        }
        guard buffer.count <= Self.maxLineBytes else {
            throw AgentClientError.malformedResponse
        }
        return result
    }
}

/// 同步 Network 发送回调中的错误，避免调用线程与回调线程无同步读写。
private final class SendResult: @unchecked Sendable {
    private let lock = NSLock()
    private var storedError: Error?

    func set(_ error: Error?) {
        lock.lock()
        storedError = error
        lock.unlock()
    }

    var error: Error? {
        lock.lock()
        defer { lock.unlock() }
        return storedError
    }
}
