import Network
import XCTest
@testable import GProCopilot

final class DiagnosticErrorDetailTests: XCTestCase {
    func testAgentCredentialsDescriptionsRedactTokenAndTruncateDeviceId() throws {
        let deviceId = String(repeating: "ab", count: 16)
        let token = String(repeating: "cd", count: 32)
        let credentials = try AgentCredentials(deviceId: deviceId, token: token)

        let described = String(describing: credentials)
        let reflected = String(reflecting: credentials)

        for text in [described, reflected] {
            XCTAssertFalse(text.contains(token), "不得输出明文 token：\(text)")
            XCTAssertTrue(text.contains("<redacted>"), "token 应显式脱敏：\(text)")
            XCTAssertTrue(text.contains("abababab…"), "deviceId 仅保留前 8 位：\(text)")
            XCTAssertFalse(text.contains(deviceId), "不得输出完整 deviceId：\(text)")
        }
    }

    func testAgentCredentialsShortDeviceIdFullyRedacted() {
        // 正常构造器要求 32 位 hex；直接验证脱敏规则对短值的兜底。
        XCTAssertEqual(AgentCredentials.maskedDeviceId("short"), "<redacted>")
        XCTAssertEqual(AgentCredentials.maskedDeviceId("12345678"), "12345678…")
        XCTAssertEqual(AgentCredentials.maskedDeviceId("1234567890"), "12345678…")
    }

    func testPosixErrorMappingAndLogSummary() {
        let refused = DiagnosticErrorDetail.from(error: POSIXError(.ECONNREFUSED), stage: .tcpConnect)
        XCTAssertEqual(refused.category, .refused)
        XCTAssertEqual(refused.stage, .tcpConnect)
        XCTAssertEqual(refused.posixCode, 61)
        XCTAssertEqual(refused.errorCode, 61)
        XCTAssertTrue(refused.retryable)
        XCTAssertTrue(refused.logSummary.contains("category=refused"))
        XCTAssertTrue(refused.logSummary.contains("stage=tcpConnect"))
        XCTAssertTrue(refused.logSummary.contains("posix=61"))

        XCTAssertEqual(
            DiagnosticErrorDetail.from(error: POSIXError(.EHOSTUNREACH), stage: .tcpConnect).category,
            .noRoute)
        XCTAssertEqual(
            DiagnosticErrorDetail.from(error: POSIXError(.ENETUNREACH), stage: .tcpConnect).category,
            .noRoute)
        XCTAssertEqual(
            DiagnosticErrorDetail.from(error: POSIXError(.EPERM), stage: .tcpConnect).category,
            .permissionDenied)
        XCTAssertEqual(
            DiagnosticErrorDetail.from(error: POSIXError(.ETIMEDOUT), stage: .tcpConnect).category,
            .connectTimeout)
        XCTAssertEqual(
            DiagnosticErrorDetail.from(error: POSIXError(.ECONNRESET), stage: .request).category,
            .connectionClosed)
    }

    func testNWWaitingErrorIsRetainedInConnectTimeoutError() {
        let waiting = NWError.posix(.EHOSTUNREACH)
        let error = NWAgentTransport.timeoutError(lastWaitingError: waiting, elapsedMs: 1500)
        guard case AgentClientError.connectTimedOut(let detail) = error else {
            return XCTFail("应携带等待错误的超时类型，实际：\(error)")
        }
        XCTAssertEqual(detail.category, .noRoute)
        XCTAssertEqual(detail.stage, .tcpConnect)
        XCTAssertEqual(detail.posixCode, 65)
        XCTAssertEqual(detail.elapsedMs, 1500)
        XCTAssertNotNil(detail.nwErrorDescription)
        XCTAssertTrue(detail.retryable)
        XCTAssertEqual(error.localizedDescription, "连接显示器超时")

        let plain = NWAgentTransport.timeoutError(lastWaitingError: nil, elapsedMs: 900)
        XCTAssertEqual(plain, .connectTimeout)
    }

    func testLocalizedDescriptionsAndRetryableClassification() {
        XCTAssertEqual(AgentClientError.connectTimeout.localizedDescription, "连接显示器超时")
        XCTAssertEqual(AgentClientError.handshakeTimeout.localizedDescription, "握手认证超时")
        XCTAssertEqual(AgentClientError.authenticationFailed.localizedDescription, "设备身份认证失败")
        XCTAssertEqual(AgentClientError.serverUnpaired.localizedDescription, "显示器端未完成配对")
        XCTAssertEqual(AgentClientError.deviceIdentityChanged.localizedDescription,
                       "显示器身份发生变化，请重新配对")
        XCTAssertEqual(AgentClientError.requestRejected("bad").localizedDescription, "bad")
        XCTAssertEqual(AgentClientError.requestTimeout.localizedDescription, "设备响应超时")
        XCTAssertFalse(AgentClientError.authenticationFailed.diagnosticDetail.retryable)
        XCTAssertFalse(AgentClientError.serverUnpaired.diagnosticDetail.retryable)
        XCTAssertFalse(AgentClientError.deviceIdentityChanged.diagnosticDetail.retryable)
        XCTAssertTrue(AgentClientError.connectTimeout.diagnosticDetail.retryable)
    }
}
