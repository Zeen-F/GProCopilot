import Foundation

/// 协议 v3 客户端的错误分类。
///
/// 错误描述不包含 Token、nonce 或完整报文。
enum AgentClientError: Error, Equatable, LocalizedError {
    case invalidEndpoint
    case credentialsNotFound
    case credentialsCorrupt
    case transportFailed(String)
    case transportFailure(DiagnosticErrorDetail)
    case connectTimeout
    case connectTimedOut(DiagnosticErrorDetail)
    case handshakeTimeout
    case malformedServerHello
    case authenticationFailed
    case serverUnpaired
    case deviceIdentityChanged
    case malformedResponse
    case requestTimeout
    case connectionClosed
    case notAuthenticated
    case invalidRequestPayload
    /// 设备端返回 `ok=false`；`error` 是服务端给出的简短代码。
    case requestRejected(String)

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            return "显示器地址无效"
        case .credentialsNotFound, .credentialsCorrupt:
            return "配对凭据缺失或已损坏"
        case .transportFailed(let message):
            return "连接异常（\(message)）"
        case .transportFailure(let detail):
            return Self.userMessage(for: detail)
        case .connectTimeout, .connectTimedOut:
            return "连接显示器超时"
        case .handshakeTimeout:
            return "握手认证超时"
        case .malformedServerHello, .malformedResponse:
            return "协议校验失败"
        case .authenticationFailed:
            return "设备身份认证失败"
        case .serverUnpaired:
            return "显示器端未完成配对"
        case .deviceIdentityChanged:
            return "显示器身份发生变化，请重新配对"
        case .requestTimeout:
            return "设备响应超时"
        case .connectionClosed:
            return "与显示器的连接已断开"
        case .notAuthenticated:
            return "显示器尚未完成认证"
        case .invalidRequestPayload:
            return "请求格式无效"
        case .requestRejected(let message):
            return message.isEmpty ? "设备端拒绝了请求" : message
        }
    }

    /// 结构化错误详情；旧式/纯文案错误也给出最小分类，便于日志统一输出 `logSummary`。
    var diagnosticDetail: DiagnosticErrorDetail {
        switch self {
        case .invalidEndpoint:
            return DiagnosticErrorDetail(category: .other, stage: .tcpConnect,
                                         command: nil, retryable: false)
        case .credentialsNotFound, .credentialsCorrupt:
            return DiagnosticErrorDetail(category: .other, stage: .auth, retryable: false)
        case .transportFailed(let message):
            return DiagnosticErrorDetail(category: .other, stage: .tcpConnect,
                                         nwErrorDescription: message, retryable: true)
        case .transportFailure(let detail):
            return detail
        case .connectTimeout:
            return DiagnosticErrorDetail(category: .connectTimeout, stage: .tcpConnect, retryable: true)
        case .connectTimedOut(let detail):
            return detail
        case .handshakeTimeout:
            return DiagnosticErrorDetail(category: .handshakeTimeout, stage: .hello, retryable: true)
        case .malformedServerHello:
            return DiagnosticErrorDetail(category: .malformedResponse, stage: .hello, retryable: true)
        case .authenticationFailed:
            return DiagnosticErrorDetail(category: .authFailed, stage: .auth, retryable: false)
        case .serverUnpaired:
            return DiagnosticErrorDetail(category: .serverUnpaired, stage: .hello, retryable: false)
        case .deviceIdentityChanged:
            return DiagnosticErrorDetail(category: .identityChanged, stage: .hello, retryable: false)
        case .malformedResponse:
            return DiagnosticErrorDetail(category: .malformedResponse, stage: .idle, retryable: true)
        case .requestTimeout:
            return DiagnosticErrorDetail(category: .requestTimeout, stage: .request, retryable: true)
        case .connectionClosed:
            return DiagnosticErrorDetail(category: .connectionClosed, stage: .idle, retryable: true)
        case .notAuthenticated:
            return DiagnosticErrorDetail(category: .other, stage: .request, retryable: true)
        case .invalidRequestPayload:
            return DiagnosticErrorDetail(category: .other, stage: .request, retryable: false)
        case .requestRejected:
            return DiagnosticErrorDetail(category: .requestRejected, stage: .request, retryable: false)
        }
    }

    private static func userMessage(for detail: DiagnosticErrorDetail) -> String {
        switch detail.category {
        case .refused:
            return "显示器拒绝连接"
        case .connectTimeout:
            return "连接显示器超时"
        case .noRoute, .unreachable:
            return "无法到达显示器"
        case .permissionDenied:
            return "本地网络访问被拒绝"
        case .handshakeTimeout:
            return "握手认证超时"
        case .authFailed:
            return "设备身份认证失败"
        case .identityChanged:
            return "显示器身份发生变化，请重新配对"
        case .serverUnpaired:
            return "显示器端未完成配对"
        case .connectionClosed:
            return "与显示器的连接已断开"
        case .requestTimeout:
            return "设备响应超时"
        case .malformedResponse:
            return "协议校验失败"
        case .requestRejected:
            return "设备端拒绝了请求"
        case .other:
            return "连接异常"
        }
    }
}
