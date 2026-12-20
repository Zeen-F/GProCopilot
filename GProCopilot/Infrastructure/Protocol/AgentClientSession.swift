import Foundation

/// AppState / MonitorSession 使用的客户端抽象。
///
/// 只暴露连接、命令、事件与失败回调，不暴露 Token、nonce 或 framing。
protocol AgentClientSession: AnyObject {
    var isAuthenticated: Bool { get }
    var serverCaps: [String: Any]? { get }
    func connect() throws
    func close()
    func sendCommand(_ cmd: String, params: [String: Any],
                     timeout: TimeInterval?) throws -> AgentCommandResult
    func setStateEventHandler(_ handler: ((AgentStateEvent) -> Void)?)
    func setFailureHandler(_ handler: ((AgentClientError) -> Void)?)
}

/// 命令成功时的业务体；`ok=false` 已由客户端抛成 `requestRejected`。
struct AgentCommandResult {
    let body: [String: Any]
}

protocol AgentClientSessionFactory {
    func makeSession(for endpoint: AgentEndpoint,
                     credentials: AgentCredentials) -> AgentClientSession
}

/// 生产工厂：为每个端点 + 凭据创建 `AgentClient`。
final class LiveAgentClientSessionFactory: AgentClientSessionFactory {
    private let transportFactory: () -> AgentTransport
    private let log: (LogLevel, String) -> Void

    init(transportFactory: @escaping () -> AgentTransport = { NWAgentTransport() },
         log: @escaping (LogLevel, String) -> Void = {
             AppLogger.shared.log($0, module: "Protocol", $1)
         }) {
        self.transportFactory = transportFactory
        self.log = log
    }

    func makeSession(for endpoint: AgentEndpoint,
                     credentials: AgentCredentials) -> AgentClientSession {
        // 凭据已在保存时校验过 hex 形状；极端情况下仍可能失败。
        (try? AgentClient(endpoint: endpoint,
                          credentials: credentials,
                          transport: transportFactory(),
                          log: log))
            ?? FailingAgentClientSession()
    }
}

/// 凭据损坏时返回连接错误的客户端。
private final class FailingAgentClientSession: AgentClientSession {
    var isAuthenticated: Bool { false }
    var serverCaps: [String: Any]? { nil }
    func connect() throws { throw AgentClientError.credentialsCorrupt }
    func close() {}
    func sendCommand(_ cmd: String, params: [String: Any],
                     timeout: TimeInterval?) throws -> AgentCommandResult {
        throw AgentClientError.notAuthenticated
    }
    func setStateEventHandler(_ handler: ((AgentStateEvent) -> Void)?) {}
    func setFailureHandler(_ handler: ((AgentClientError) -> Void)?) {}
}

extension AgentClient: AgentClientSession {
    func sendCommand(_ cmd: String, params: [String: Any],
                     timeout: TimeInterval?) throws -> AgentCommandResult {
        AgentCommandResult(body: try request(cmd, params: params, timeout: timeout).body)
    }

    func setStateEventHandler(_ handler: ((AgentStateEvent) -> Void)?) {
        setEventHandler(handler)
    }
}
