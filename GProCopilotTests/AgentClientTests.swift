import XCTest
import CryptoKit
@testable import GProCopilot

/// 协议 v3 客户端：握手、请求/响应、事件、迟到响应不断连。
final class AgentClientTests: XCTestCase {
    private static let deviceId = String(repeating: "1a", count: 16)
    private static let tokenBytes = (0..<32).map { UInt8($0) }
    private static let nonceBytes = (0..<32).map { UInt8(0x40 + $0) }

    private var transport: FakeTransport!
    private var client: AgentClient!

    override func setUpWithError() throws {
        transport = FakeTransport()
    }

    override func tearDown() {
        client?.close()
        client = nil
        transport = nil
    }

    // MARK: - Helpers

    private func makeClient(requestTimeout: TimeInterval = 1,
                            log: @escaping (LogLevel, String) -> Void = { _, _ in }) throws -> AgentClient {
        let credentials = try AgentCredentials(
            deviceId: Self.deviceId,
            token: AgentCredentials.encodeHex(Data(Self.tokenBytes)))
        let endpoint = try AgentEndpoint(host: "192.0.2.20", port: 39876)
        return try AgentClient(endpoint: endpoint, credentials: credentials,
                               transport: transport,
                               handshakeTimeout: 1, requestTimeout: requestTimeout,
                               writeTimeout: 1,
                               log: log)
    }

    private func hello(deviceId: String = AgentClientTests.deviceId,
                       nonce: String = AgentCredentials.encodeHex(Data(AgentClientTests.nonceBytes)),
                       caps: String = #"{"versionCode":7,"jniWrite":1}"#) -> String {
        #"{"t":"hello","v":3,"deviceId":"\#(deviceId)","nonce":"\#(nonce)","caps":\#(caps)}"#
    }

    private func expectedProof() -> String {
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data(Self.nonceBytes), using: SymmetricKey(data: Data(Self.tokenBytes)))
        return Data(mac).map { String(format: "%02x", $0) }.joined()
    }

    private func connectSuccessfully(log: @escaping (LogLevel, String) -> Void = { _, _ in }) throws {
        transport.push(hello())
        transport.onWrite = { [weak self] line in
            guard let self, line.contains("\"t\":\"auth\"") else { return }
            XCTAssertTrue(line.contains(self.expectedProof()), "proof 必须与约定向量一致")
            self.transport.push(#"{"t":"auth","ok":true}"#)
        }
        client = try makeClient(log: log)
        try client.connect()
        transport.onWrite = nil
    }

    // MARK: - Handshake

    func testHandshakeAuthenticatesAndParsesCaps() throws {
        transport.push(hello())
        transport.onWrite = { [weak self] line in
            guard let self, line.contains("\"t\":\"auth\"") else { return }
            XCTAssertTrue(line.contains(self.expectedProof()))
            self.transport.push(#"{"t":"auth","ok":true}"#)
        }
        client = try makeClient()
        try client.connect()

        XCTAssertTrue(client.isAuthenticated)
        XCTAssertEqual(client.serverCaps?["versionCode"] as? Int, 7)
        XCTAssertFalse(transport.isClosed)
    }

    func testUnpairedIsRejected() throws {
        transport.push(#"{"t":"hello","v":3,"error":"unpaired"}"#)
        client = try makeClient()
        XCTAssertThrowsError(try client.connect()) { error in
            XCTAssertEqual(error as? AgentClientError, .serverUnpaired)
        }
        XCTAssertTrue(transport.isClosed)
    }

    func testAuthenticationFailureIsRejected() throws {
        transport.push(hello())
        transport.onWrite = { [weak self] line in
            guard line.contains("\"t\":\"auth\"") else { return }
            self?.transport.push(#"{"t":"auth","ok":false,"error":"unauthorized"}"#)
        }
        client = try makeClient()
        XCTAssertThrowsError(try client.connect()) { error in
            XCTAssertEqual(error as? AgentClientError, .authenticationFailed)
        }
    }

    func testDeviceIdMismatchIsRejectedBeforeSendingProof() throws {
        transport.push(hello(deviceId: String(repeating: "ff", count: 16)))
        client = try makeClient()
        XCTAssertThrowsError(try client.connect()) { error in
            XCTAssertEqual(error as? AgentClientError, .deviceIdentityChanged)
        }
        XCTAssertTrue(transport.writtenLines.isEmpty, "身份不符时不得发送 proof")
    }

    func testMalformedHelloIsRejected() throws {
        transport.push("not json")
        client = try makeClient()
        XCTAssertThrowsError(try client.connect()) { error in
            XCTAssertEqual(error as? AgentClientError, .malformedServerHello)
        }
    }

    func testWrongProtocolVersionIsRejected() throws {
        transport.push(#"{"t":"hello","v":2,"deviceId":"1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a","nonce":"00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"}"#)
        client = try makeClient()
        XCTAssertThrowsError(try client.connect())
    }

    // MARK: - Requests

    func testRequestResponse() throws {
        try connectSuccessfully()
        transport.onWrite = { [weak self] line in
            guard line.contains("\"t\":\"req\"") else { return }
            self?.transport.push(#"{"t":"res","id":1,"ok":true,"b":{"volume":42,"muted":false}}"#)
        }
        let response = try client.request("state")
        XCTAssertEqual(response.body["volume"] as? Int, 42)
        XCTAssertEqual(response.body["muted"] as? Bool, false)
        XCTAssertTrue(transport.writtenLines.contains { $0.contains("\"p\":{}") })
    }

    func testServerRejectionThrows() throws {
        try connectSuccessfully()
        transport.onWrite = { [weak self] line in
            guard line.contains("\"t\":\"req\"") else { return }
            self?.transport.push(#"{"t":"res","id":1,"ok":false,"error":"jni rejected"}"#)
        }
        XCTAssertThrowsError(try client.request("jni.set", params: ["key": "x"])) { error in
            XCTAssertEqual(error as? AgentClientError, .requestRejected("jni rejected"))
        }
    }

    /// 超时后的迟到响应只记录并丢弃，连接与后续请求必须仍然可用。
    func testLateResponseAfterTimeoutDoesNotCloseConnection() throws {
        try connectSuccessfully()
        client.setFailureHandler { error in
            XCTFail("迟到响应不得触发会话失败：\(error)")
        }

        // 第一个请求：不回复，让它超时。
        XCTAssertThrowsError(try client.request("slow", timeout: 0.1)) { error in
            XCTAssertEqual(error as? AgentClientError, .requestTimeout)
        }

        // 迟到响应（id=1）到达：客户端必须忽略。
        transport.push(#"{"t":"res","id":1,"ok":true,"b":{"late":true}}"#)
        Thread.sleep(forTimeInterval: 0.1)

        // 同一连接上的下一个请求必须正常。
        transport.onWrite = { [weak self] line in
            guard line.contains("\"t\":\"req\"") else { return }
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = (object["id"] as? NSNumber)?.int64Value else { return }
            self?.transport.push(#"{"t":"res","id":\#(id),"ok":true,"b":{"pong":1}}"#)
        }
        let response = try client.request("ping")
        XCTAssertEqual(response.body["pong"] as? Int, 1)
        XCTAssertTrue(client.isAuthenticated)
        XCTAssertFalse(transport.isClosed)
    }

    // MARK: - Events

    func testStateEventDispatch() throws {
        try connectSuccessfully()
        let expectation = expectation(description: "收到 state 事件")
        client.setEventHandler { event in
            XCTAssertEqual(event.seq, 3)
            XCTAssertEqual(event.source, "device")
            XCTAssertEqual(event.volume, 55)
            XCTAssertEqual(event.muted, false)
            XCTAssertEqual(event.backlight, 70)
            expectation.fulfill()
        }
        transport.push(#"{"t":"ev","ev":"state","b":{"seq":3,"ts":1000,"source":"device","values":{"volume":55,"muted":false,"backlight":70}}}"#)
        wait(for: [expectation], timeout: 2)
    }

    func testUnknownEventIsIgnored() throws {
        try connectSuccessfully()
        transport.push(#"{"t":"ev","ev":"future","b":{}}"#)
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertTrue(client.isAuthenticated)
        XCTAssertFalse(transport.isClosed)
    }

    func testWriteFailureClosesSession() throws {
        try connectSuccessfully()
        transport.writeError = .transportFailed("boom")
        XCTAssertThrowsError(try client.request("ping"))
        XCTAssertFalse(client.isAuthenticated)
    }

    func testLateResponseLogsCommandNameThroughInjectedLogger() throws {
        let logs = ClientLogRecorder()
        try connectSuccessfully { level, message in
            logs.append("\(level.rawValue):\(message)")
        }
        client.setFailureHandler { error in
            XCTFail("迟到响应不得触发会话失败：\(error)")
        }

        XCTAssertThrowsError(try client.request("slowCommand", timeout: 0.05)) { error in
            XCTAssertEqual(error as? AgentClientError, .requestTimeout)
        }
        transport.push(#"{"t":"res","id":1,"ok":true,"b":{}}"#)

        let deadline = Date().addingTimeInterval(1)
        while !logs.values.contains(where: { $0.contains("slowCommand") }), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        XCTAssertTrue(logs.values.contains { $0.contains("迟到响应") && $0.contains("slowCommand") },
                      "迟到响应日志应经注入闭包输出并包含命令名：\(logs.values)")
    }

    func testStructuredTransportFailureIsPreserved() throws {
        try connectSuccessfully()
        let detail = DiagnosticErrorDetail(
            category: .refused, stage: .tcpConnect, posixCode: 61, retryable: true)
        transport.writeError = .transportFailure(detail)
        XCTAssertThrowsError(try client.request("ping")) { error in
            XCTAssertEqual(error as? AgentClientError, .transportFailure(detail))
        }
        XCTAssertFalse(client.isAuthenticated)
    }

    func testLateResponseCommandMapEvictsOldestBeyondCapacity() throws {
        let logs = ClientLogRecorder()
        try connectSuccessfully { level, message in
            logs.append("\(level.rawValue):\(message)")
        }
        client.setFailureHandler { error in
            XCTFail("迟到响应不得触发会话失败：\(error)")
        }

        for index in 1...65 {
            XCTAssertThrowsError(try client.request("slow\(index)", timeout: 0.005)) { error in
                XCTAssertEqual(error as? AgentClientError, .requestTimeout)
            }
        }
        XCTAssertEqual(timedOutCommandRecordCount(client), 64,
                       "超时命令映射表必须固定保留最近 64 条")

        // id=1 已被淘汰；id=2 仍在最近 64 条窗口内。
        transport.push(#"{"t":"res","id":1,"ok":true,"b":{}}"#)
        transport.push(#"{"t":"res","id":2,"ok":true,"b":{}}"#)

        let deadline = Date().addingTimeInterval(1)
        while !(logs.values.contains { $0.contains("id=1") }
                && logs.values.contains { $0.contains("id=2") }), Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        let lines = logs.values
        XCTAssertTrue(lines.contains { $0.contains("id=1") && $0.contains("cmd=unknown") },
                      "超过上限后最旧条目应被淘汰：\(lines)")
        XCTAssertTrue(lines.contains { $0.contains("id=2") && $0.contains("cmd=slow2") },
                      "未超出上限的迟到响应仍应记录命令名：\(lines)")
    }

    func testTimedOutCommandMapIsClearedOnClose() throws {
        try connectSuccessfully()
        XCTAssertThrowsError(try client.request("slow", timeout: 0.01)) { error in
            XCTAssertEqual(error as? AgentClientError, .requestTimeout)
        }
        XCTAssertEqual(timedOutCommandRecordCount(client), 1)

        client.close()
        XCTAssertEqual(timedOutCommandRecordCount(client), 0,
                       "断开/关闭连接后必须清空超时命令映射")
    }

    private func timedOutCommandRecordCount(_ client: AgentClient) -> Int {
        guard let value = Mirror(reflecting: client).children
            .first(where: { $0.label == "timedOutCommands" })?.value,
              let map = value as? [Int64: String] else {
            return -1
        }
        return map.count
    }
}

private final class ClientLogRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []

    func append(_ entry: String) {
        lock.lock()
        entries.append(entry)
        lock.unlock()
    }

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

// MARK: - Fake transport

private final class FakeTransport: AgentTransport {
    private let condition = NSCondition()
    private var lines: [String] = []
    private var closed = false
    private(set) var writtenLines: [String] = []

    var onWrite: ((String) -> Void)?
    var writeError: AgentClientError?

    func connect(host: String, port: UInt16, timeout: TimeInterval) throws {}

    func writeLine(_ line: String, timeout: TimeInterval) throws {
        condition.lock()
        if let writeError {
            condition.unlock()
            throw writeError
        }
        writtenLines.append(line)
        condition.unlock()
        onWrite?(line)
    }

    func readLine(timeout: TimeInterval) throws -> String? {
        condition.lock()
        defer { condition.unlock() }
        let deadline = timeout > 0 ? Date().addingTimeInterval(timeout) : Date.distantFuture
        while lines.isEmpty && !closed {
            if timeout > 0 {
                if !condition.wait(until: deadline) {
                    throw AgentClientError.requestTimeout
                }
            } else {
                condition.wait()
            }
        }
        guard !lines.isEmpty else { return nil }
        return lines.removeFirst()
    }

    func close() {
        condition.lock()
        closed = true
        condition.broadcast()
        condition.unlock()
    }

    var isClosed: Bool {
        condition.lock()
        defer { condition.unlock() }
        return closed
    }

    func push(_ line: String) {
        condition.lock()
        lines.append(line)
        condition.broadcast()
        condition.unlock()
    }
}
