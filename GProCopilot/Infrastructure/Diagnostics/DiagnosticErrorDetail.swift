import Darwin
import Foundation
import Network

/// 连接/传输层失败的结构化描述。
struct DiagnosticErrorDetail: Equatable, Sendable {
    enum Category: String, Equatable, Sendable {
        case connectTimeout
        case refused
        case unreachable
        case noRoute
        case permissionDenied
        case handshakeTimeout
        case authFailed
        case identityChanged
        case serverUnpaired
        case connectionClosed
        case requestTimeout
        case malformedResponse
        case requestRejected
        case other
    }

    enum Stage: String, Equatable, Sendable {
        case tcpConnect
        case hello
        case auth
        case request
        case idle
    }

    var category: Category
    var stage: Stage
    var errorDomain: String?
    var errorCode: Int?
    var posixCode: Int32?
    var nwErrorDescription: String?
    var command: String?
    var elapsedMs: Int?
    var retryable: Bool

    init(category: Category,
         stage: Stage,
         errorDomain: String? = nil,
         errorCode: Int? = nil,
         posixCode: Int32? = nil,
         nwErrorDescription: String? = nil,
         command: String? = nil,
         elapsedMs: Int? = nil,
         retryable: Bool = true) {
        self.category = category
        self.stage = stage
        self.errorDomain = errorDomain
        self.errorCode = errorCode
        self.posixCode = posixCode
        self.nwErrorDescription = nwErrorDescription
        self.command = command
        self.elapsedMs = elapsedMs
        self.retryable = retryable
    }

    /// 紧凑单行摘要，用于现有日志行尾附加，避免塞入整段 JSON。
    var logSummary: String {
        var parts = ["category=\(category.rawValue)", "stage=\(stage.rawValue)"]
        if let errorDomain { parts.append("domain=\(errorDomain)") }
        if let errorCode { parts.append("code=\(errorCode)") }
        if let posixCode { parts.append("posix=\(posixCode)") }
        if let elapsedMs { parts.append("elapsedMs=\(elapsedMs)") }
        if let command { parts.append("command=\(command)") }
        parts.append("retryable=\(retryable)")
        if let nwErrorDescription {
            let sanitized = nwErrorDescription
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\r", with: " ")
            parts.append("detail=\"\(sanitized)\"")
        }
        return parts.joined(separator: " ")
    }

    /// 补全在抛出点尚不可用的上下文（例如耗时/命令名）。
    func filling(command: String? = nil, elapsedMs: Int? = nil) -> DiagnosticErrorDetail {
        var copy = self
        if copy.command == nil { copy.command = command }
        if copy.elapsedMs == nil { copy.elapsedMs = elapsedMs }
        return copy
    }

    // MARK: - 映射

    static func from(error: Error,
                     stage: Stage,
                     command: String? = nil,
                     elapsedMs: Int? = nil) -> DiagnosticErrorDetail {
        if let sessionError = error as? MonitorSessionError,
           let detail = sessionError.diagnosticDetail {
            return detail.filling(command: command, elapsedMs: elapsedMs)
        }
        if let clientError = error as? AgentClientError {
            return clientError.diagnosticDetail
                .filling(command: command, elapsedMs: elapsedMs)
        }
        if let nwError = error as? NWError {
            return from(nwError: nwError, stage: stage, elapsedMs: elapsedMs)
                .filling(command: command)
        }
        if let posixError = error as? POSIXError {
            return from(posix: posixError.code, stage: stage, elapsedMs: elapsedMs)
                .filling(command: command)
        }
        let nsError = error as NSError
        let domain = nsError.domain
        let code = nsError.code
        let mappedCategory: Category
        if domain == NSPOSIXErrorDomain,
           let posix = POSIXErrorCode(rawValue: Int32(code)) {
            mappedCategory = mapPOSIXCategory(posix, stage: stage)
        } else {
            mappedCategory = .other
        }
        return DiagnosticErrorDetail(
            category: mappedCategory,
            stage: stage,
            errorDomain: domain,
            errorCode: code,
            posixCode: domain == NSPOSIXErrorDomain && POSIXErrorCode(rawValue: Int32(code)) != nil
                ? Int32(code) : nil,
            command: command,
            elapsedMs: elapsedMs,
            retryable: true)
    }

    static func from(nwError: NWError,
                     stage: Stage,
                     elapsedMs: Int? = nil) -> DiagnosticErrorDetail {
        switch nwError {
        case .posix(let code):
            return from(posix: code, stage: stage, elapsedMs: elapsedMs)
                .with(nwErrorDescription: String(describing: nwError),
                      errorDomain: "Network.NWError")
        case .dns(let code):
            return DiagnosticErrorDetail(
                category: .other,
                stage: stage,
                errorDomain: "Network.NWError.dns",
                errorCode: Int(code),
                nwErrorDescription: String(describing: nwError),
                elapsedMs: elapsedMs,
                retryable: true)
        case .tls(let status):
            return DiagnosticErrorDetail(
                category: .other,
                stage: stage,
                errorDomain: "Network.NWError.tls",
                errorCode: Int(status),
                nwErrorDescription: String(describing: nwError),
                elapsedMs: elapsedMs,
                retryable: true)
        default:
            return DiagnosticErrorDetail(
                category: .other,
                stage: stage,
                errorDomain: "Network.NWError",
                nwErrorDescription: String(describing: nwError),
                elapsedMs: elapsedMs,
                retryable: true)
        }
    }

    static func from(posix code: POSIXErrorCode,
                     stage: Stage,
                     elapsedMs: Int? = nil) -> DiagnosticErrorDetail {
        let raw = code.rawValue
        return DiagnosticErrorDetail(
            category: mapPOSIXCategory(code, stage: stage),
            stage: stage,
            errorDomain: NSPOSIXErrorDomain,
            errorCode: Int(raw),
            posixCode: raw,
            nwErrorDescription: nil,
            elapsedMs: elapsedMs,
            retryable: true)
    }

    /// 连接等待最终超时时，保留最后一次 `.waiting(NWError)` 的根因分类。
    static func connectTimeout(waitingError: NWError?, elapsedMs: Int?) -> DiagnosticErrorDetail {
        guard let waitingError else {
            return DiagnosticErrorDetail(
                category: .connectTimeout,
                stage: .tcpConnect,
                elapsedMs: elapsedMs,
                retryable: true)
        }
        var detail = from(nwError: waitingError, stage: .tcpConnect, elapsedMs: elapsedMs)
        if detail.category == .other {
            detail.category = .connectTimeout
        }
        detail.retryable = true
        return detail
    }

    private static func mapPOSIXCategory(_ code: POSIXErrorCode, stage: Stage) -> Category {
        switch code {
        case .ECONNREFUSED:
            return .refused
        case .ETIMEDOUT:
            switch stage {
            case .tcpConnect:
                return .connectTimeout
            case .request, .idle:
                return .requestTimeout
            case .hello, .auth:
                return .handshakeTimeout
            }
        case .EHOSTUNREACH, .ENETUNREACH:
            return .noRoute
        case .EHOSTDOWN, .ENETDOWN:
            return .unreachable
        case .EPERM, .EACCES:
            return .permissionDenied
        case .ECONNRESET, .EPIPE, .ENOTCONN, .ECONNABORTED:
            return .connectionClosed
        default:
            return .other
        }
    }

    private func with(nwErrorDescription: String, errorDomain: String) -> DiagnosticErrorDetail {
        var copy = self
        copy.nwErrorDescription = nwErrorDescription
        copy.errorDomain = errorDomain
        return copy
    }
}
