import Foundation
import CryptoKit

/// 协议 v3 客户端：建连 → 挑战-响应认证 → 标准 JSON Lines 请求/响应/事件。
///
/// 线程模型：
/// - `sendLock` 串行化“分配 id + 写 socket”；
/// - `stateLock` 保护状态、pending 与回调；
/// - 独立 reader 队列负责读循环，事件回调在该队列触发；
/// - 关闭只关闭传输并唤醒等待者，不等待 reader 退出。
final class AgentClient {

    /// 迟到响应日志的 `id -> cmd` 记录上限，超限时淘汰最旧条目。
    private static let maxTimedOutCommandRecords = 64

    struct Response {
        let body: [String: Any]
    }

    enum State: Equatable {
        case disconnected
        case connecting
        case authenticated
        case closing
        case failed(AgentClientError)
    }

    let endpoint: AgentEndpoint
    private let expectedDeviceId: String
    private let token: Data
    private let transport: AgentTransport
    private let handshakeTimeout: TimeInterval
    private let requestTimeout: TimeInterval
    private let writeTimeout: TimeInterval
    private let log: (LogLevel, String) -> Void

    private let sendLock = NSLock()
    private let stateLock = NSLock()
    private let readerQueue = DispatchQueue(label: "com.silencelee.gprocopilot.agent.reader")

    private var currentState: State = .disconnected
    private var closing = false
    private var nextID: Int64 = 1
    private var pending: [Int64: Pending] = [:]
    private var timedOutCommands: [Int64: String] = [:]
    private var timedOutCommandOrder: [Int64] = []
    private var readerStarted = false
    private var eventHandler: ((AgentStateEvent) -> Void)?
    private var failureHandler: ((AgentClientError) -> Void)?
    private(set) var serverCaps: [String: Any]?

    private final class Pending {
        let command: String
        let semaphore = DispatchSemaphore(value: 0)
        var result: Result<Response, AgentClientError>?

        init(command: String) {
            self.command = command
        }
    }

    init(endpoint: AgentEndpoint,
         credentials: AgentCredentials,
         transport: AgentTransport,
         handshakeTimeout: TimeInterval = 5,
         requestTimeout: TimeInterval = 2,
         writeTimeout: TimeInterval = 5,
         log: @escaping (LogLevel, String) -> Void = { AppLogger.shared.log($0, module: "Protocol", $1) }) throws {
        guard let token = credentials.tokenBytes else {
            throw AgentClientError.credentialsCorrupt
        }
        self.endpoint = endpoint
        self.expectedDeviceId = credentials.deviceId
        self.token = token
        self.transport = transport
        self.handshakeTimeout = handshakeTimeout
        self.requestTimeout = requestTimeout
        self.writeTimeout = writeTimeout
        self.log = log
    }

    // MARK: - State

    var state: State {
        stateLock.lock()
        defer { stateLock.unlock() }
        return currentState
    }

    var isAuthenticated: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return currentState == .authenticated && !closing
    }

    func setEventHandler(_ handler: ((AgentStateEvent) -> Void)?) {
        stateLock.lock()
        eventHandler = handler
        stateLock.unlock()
    }

    /// 已认证会话异常终止时触发；主动 `close()` 不触发。
    func setFailureHandler(_ handler: ((AgentClientError) -> Void)?) {
        stateLock.lock()
        failureHandler = handler
        stateLock.unlock()
    }

    // MARK: - Connect / handshake

    func connect() throws {
        stateLock.lock()
        guard currentState == .disconnected else {
            stateLock.unlock()
            throw AgentClientError.notAuthenticated
        }
        currentState = .connecting
        closing = false
        serverCaps = nil
        timedOutCommands.removeAll()
        timedOutCommandOrder.removeAll()
        stateLock.unlock()

        do {
            try transport.connect(host: endpoint.canonicalHost, port: endpoint.port,
                                  timeout: handshakeTimeout)
            try performHandshake()
        } catch let error as AgentClientError {
            shutdown(failure: error)
            throw error
        } catch {
            let mapped = AgentClientError.transportFailure(
                DiagnosticErrorDetail.from(error: error, stage: .tcpConnect))
            shutdown(failure: mapped)
            throw mapped
        }

        stateLock.lock()
        if closing {
            stateLock.unlock()
            shutdown(failure: .connectionClosed)
            throw AgentClientError.connectionClosed
        }
        currentState = .authenticated
        let startReader = !readerStarted
        readerStarted = true
        stateLock.unlock()

        if startReader {
            readerQueue.async { [weak self] in self?.readLoop() }
        }
    }

    private func performHandshake() throws {
        guard let hello = Self.parseObject(try readHandshakeLine()) else {
            throw AgentClientError.malformedServerHello
        }
        if let error = hello["error"] as? String, error == "unpaired" {
            throw AgentClientError.serverUnpaired
        }
        guard Self.int64(hello["v"]) == 3,
              let deviceId = hello["deviceId"] as? String,
              AgentCredentials.isLowerHex(deviceId, byteCount: AgentCredentials.deviceIdByteCount),
              Self.constantTimeEquals(deviceId, expectedDeviceId) else {
            throw AgentClientError.deviceIdentityChanged
        }
        guard let nonceHex = hello["nonce"] as? String,
              AgentCredentials.isLowerHex(nonceHex, byteCount: 32),
              let nonce = AgentCredentials.decodeHex(nonceHex) else {
            throw AgentClientError.malformedServerHello
        }
        serverCaps = hello["caps"] as? [String: Any]

        let mac = HMAC<SHA256>.authenticationCode(
            for: nonce, using: SymmetricKey(data: token))
        let proof = Data(mac).map { String(format: "%02x", $0) }.joined()
        try transport.writeLine(
            #"{"t":"auth","proof":"\#(proof)"}"#, timeout: writeTimeout)

        guard let auth = Self.parseObject(try readHandshakeLine()),
              auth["ok"] as? Bool == true else {
            throw AgentClientError.authenticationFailed
        }
    }

    private func readHandshakeLine() throws -> String {
        do {
            guard let line = try transport.readLine(timeout: handshakeTimeout) else {
                throw AgentClientError.connectionClosed
            }
            return line
        } catch AgentClientError.requestTimeout {
            throw AgentClientError.handshakeTimeout
        }
    }

    // MARK: - Requests

    func request(_ cmd: String, params: [String: Any] = [:],
                 timeout: TimeInterval? = nil) throws -> Response {
        guard Self.isValidCommand(cmd), JSONSerialization.isValidJSONObject(params) else {
            throw AgentClientError.invalidRequestPayload
        }

        sendLock.lock()
        stateLock.lock()
        guard currentState == .authenticated, !closing, nextID < Int64.max else {
            stateLock.unlock()
            sendLock.unlock()
            throw AgentClientError.notAuthenticated
        }
        let id = nextID
        nextID += 1
        let entry = Pending(command: cmd)
        pending[id] = entry
        stateLock.unlock()

        do {
            let frame = try Self.encodeObject(
                ["t": "req", "id": id, "cmd": cmd, "p": params])
            try transport.writeLine(frame, timeout: writeTimeout)
        } catch {
            stateLock.lock()
            pending.removeValue(forKey: id)
            stateLock.unlock()
            sendLock.unlock()
            let mapped: AgentClientError
            if let clientError = error as? AgentClientError {
                mapped = clientError
            } else {
                mapped = .transportFailure(DiagnosticErrorDetail.from(
                    error: error, stage: .request, command: cmd))
            }
            shutdown(failure: mapped)
            throw mapped
        }
        sendLock.unlock()

        if entry.semaphore.wait(timeout: .now() + (timeout ?? requestTimeout)) == .timedOut {
            stateLock.lock()
            pending.removeValue(forKey: id)
            if timedOutCommands.updateValue(entry.command, forKey: id) == nil {
                timedOutCommandOrder.append(id)
                while timedOutCommandOrder.count > Self.maxTimedOutCommandRecords {
                    let oldest = timedOutCommandOrder.removeFirst()
                    timedOutCommands.removeValue(forKey: oldest)
                }
            }
            stateLock.unlock()
            throw AgentClientError.requestTimeout
        }
        guard let result = entry.result else {
            throw AgentClientError.connectionClosed
        }
        return try result.get()
    }

    // MARK: - Reader

    private func readLoop() {
        while true {
            let line: String?
            do {
                line = try transport.readLine(timeout: 0)
            } catch {
                if isClosing { return }
                let mapped = (error as? AgentClientError)
                    ?? .transportFailure(DiagnosticErrorDetail.from(error: error, stage: .idle))
                shutdown(failure: mapped)
                return
            }
            guard let line else {
                if isClosing { return }
                shutdown(failure: .connectionClosed)
                return
            }
            do {
                try handleFrame(line)
            } catch {
                if isClosing { return }
                shutdown(failure: (error as? AgentClientError) ?? .malformedResponse)
                return
            }
        }
    }

    private func handleFrame(_ line: String) throws {
        guard let frame = Self.parseObject(line), let type = frame["t"] as? String else {
            throw AgentClientError.malformedResponse
        }
        switch type {
        case "res": try handleResponse(frame)
        case "ev": handleEvent(frame)
        default: break // 未知帧类型直接忽略，便于向前兼容
        }
    }

    private func handleResponse(_ frame: [String: Any]) throws {
        guard let id = Self.int64(frame["id"]), let ok = frame["ok"] as? Bool else {
            throw AgentClientError.malformedResponse
        }
        let body = frame["b"] as? [String: Any] ?? [:]

        stateLock.lock()
        let entry = pending.removeValue(forKey: id)
        var timedOutCommand: String?
        if entry == nil {
            timedOutCommand = timedOutCommands.removeValue(forKey: id)
            if timedOutCommand != nil {
                timedOutCommandOrder.removeAll { $0 == id }
            }
        }
        stateLock.unlock()

        guard let entry else {
            // 请求超时后的迟到响应仅记录并丢弃。
            let command = timedOutCommand ?? "unknown"
            log(.warn, "迟到响应 id=\(id) cmd=\(command) 已丢弃")
            return
        }
        entry.result = ok ? .success(Response(body: body))
            : .failure(.requestRejected(frame["error"] as? String ?? ""))
        entry.semaphore.signal()
    }

    private func handleEvent(_ frame: [String: Any]) {
        guard frame["ev"] as? String == "state",
              let body = frame["b"] as? [String: Any],
              let event = AgentStateEvent(json: body) else {
            return
        }
        stateLock.lock()
        let handler = eventHandler
        stateLock.unlock()
        handler?(event)
    }

    // MARK: - Close / failure

    func close() {
        stateLock.lock()
        guard currentState != .disconnected else {
            stateLock.unlock()
            return
        }
        currentState = .closing
        stateLock.unlock()

        shutdown(failure: nil)

        stateLock.lock()
        if currentState == .closing { currentState = .disconnected }
        stateLock.unlock()
    }

    private func shutdown(failure: AgentClientError?) {
        stateLock.lock()
        let wasClosing = closing
        let wasAuthenticated = currentState == .authenticated
        let handler = (!wasClosing && wasAuthenticated) ? failureHandler : nil
        closing = true
        let waiters = pending
        pending.removeAll()
        timedOutCommands.removeAll()
        timedOutCommandOrder.removeAll()
        if !wasClosing {
            currentState = failure.map { .failed($0) } ?? .closing
        }
        stateLock.unlock()

        let waiterError = failure ?? .connectionClosed
        for (_, entry) in waiters {
            entry.result = .failure(waiterError)
            entry.semaphore.signal()
        }
        transport.close()
        if let failure {
            handler?(failure)
        }
    }

    private var isClosing: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return closing
    }

    // MARK: - Encoding helpers

    static func parseObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let map = object as? [String: Any] else { return nil }
        return map
    }

    static func encodeObject(_ object: [String: Any]) throws -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else {
            throw AgentClientError.invalidRequestPayload
        }
        return text
    }

    static func isValidCommand(_ cmd: String) -> Bool {
        guard !cmd.isEmpty, cmd.utf8.count <= 64 else { return false }
        return cmd.range(of: "^[a-z][A-Za-z0-9.]*$", options: .regularExpression) != nil
    }

    static func int64(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber else { return nil }
        // JSONSerialization 的布尔值也是 NSNumber；`is Bool` 对任意数字都为真，
        // 必须按 CFTypeID 区分，否则 id/seq 会被误判。
        guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number.int64Value
    }

    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let left = Array(a.utf8)
        let right = Array(b.utf8)
        guard left.count == right.count else { return false }
        var difference: UInt8 = 0
        for index in left.indices {
            difference |= left[index] ^ right[index]
        }
        return difference == 0
    }
}

/// 设备端推送的 `state` 事件。
struct AgentStateEvent: Equatable {
    let seq: Int64
    let ts: Int64
    let source: String
    let volume: Int?
    let muted: Bool?
    let backlight: Int?

    init(seq: Int64, ts: Int64, source: String,
         volume: Int?, muted: Bool?, backlight: Int?) {
        self.seq = seq
        self.ts = ts
        self.source = source
        self.volume = volume
        self.muted = muted
        self.backlight = backlight
    }

    init?(json: [String: Any]) {
        guard let seq = AgentClient.int64(json["seq"]), seq >= 0,
              let ts = AgentClient.int64(json["ts"]), ts >= 0,
              let source = json["source"] as? String, !source.isEmpty else {
            return nil
        }
        let values = json["values"] as? [String: Any] ?? [:]
        self.init(seq: seq, ts: ts, source: source,
                  volume: (values["volume"] as? NSNumber)?.intValue,
                  muted: values["muted"] as? Bool,
                  backlight: (values["backlight"] as? NSNumber)?.intValue)
    }
}
