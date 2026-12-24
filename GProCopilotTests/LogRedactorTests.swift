import XCTest
@testable import GProCopilot

final class LogRedactorTests: XCTestCase {
    private let token = String(repeating: "ab", count: 32)
    private let deviceId = String(repeating: "cd", count: 16)

    func testRedactsLongHexAndCredentialKeyValues() {
        let input = """
        token=\(token) nonce=deadbeef proof:feedface password=hunter2 secret=s3cr3t
        {"token":"\(token)","deviceId":"\(deviceId)"}
        Authorization: Bearer top-secret-value
        """
        let output = LogRedactor.redact(input)
        XCTAssertFalse(output.contains(token))
        XCTAssertFalse(output.contains("deadbeef"))
        XCTAssertFalse(output.contains("feedface"))
        XCTAssertFalse(output.contains("hunter2"))
        XCTAssertFalse(output.contains("s3cr3t"))
        XCTAssertFalse(output.contains("top-secret-value"))
        XCTAssertTrue(output.contains("token=<redacted>"))
        XCTAssertTrue(output.contains("password=<redacted>"))
        XCTAssertTrue(output.contains("Authorization: Bearer <redacted>"))
        XCTAssertTrue(output.contains("\"token\":\"<redacted>\""))
    }

    func testMasksHexadecimalDeviceIdentifierWithPrefix() {
        let output = LogRedactor.redact("deviceId=\(deviceId) connected")
        XCTAssertFalse(output.contains(deviceId))
        XCTAssertTrue(output.contains("deviceId=cdcdcdcd…"))
        XCTAssertTrue(output.contains("connected"))
    }

    func testRedactsHomeDirectoryAndFileURLsButKeepsNetworkFacts() {
        let home = NSHomeDirectory()
        let input = """
        bundle=\(home)/Library/Application Support/GPro Copilot.app
        url=file:///Users/alice/Library/Logs/GProCopilot/runtime.log
        other=/Users/bob/Desktop/file.txt
        host=192.168.1.42 port=39876 iface=en0 gateway=192.168.1.1 model=G Pro 27U 2026
        """
        let output = LogRedactor.redact(input)
        XCTAssertFalse(output.contains(home))
        XCTAssertFalse(output.contains("/Users/alice"))
        XCTAssertFalse(output.contains("/Users/bob"))
        XCTAssertTrue(output.contains("/Users/<redacted>/Library/Application Support"))
        XCTAssertTrue(output.contains("file:///Users/<redacted>/Library"))
        XCTAssertTrue(output.contains("other=/Users/<redacted>/Desktop"))
        for kept in ["192.168.1.42", "39876", "en0", "192.168.1.1", "G Pro 27U 2026"] {
            XCTAssertTrue(output.contains(kept), "应保留排障信息 \(kept)")
        }
    }

    func testSummaryAndTailAreRedactedAndCharacterSafe() {
        let raw = "line1 token=\(token)\nline2 /Users/alice/path 😀😀😀"
        let summary = LogRedactor.summary(raw, maxLength: 40)
        XCTAssertFalse(summary.contains(token))
        XCTAssertFalse(summary.contains("/Users/alice"))
        XCTAssertLessThanOrEqual(summary.count, 40)
        XCTAssertFalse(summary.contains("\n"))

        let tail = LogRedactor.tail(raw, maxLength: 24)
        XCTAssertFalse(tail.contains(token))
        XCTAssertTrue(tail.contains("😀"))
        XCTAssertLessThanOrEqual(tail.count, 24)
        XCTAssertFalse(tail.contains("\n"))
    }

    func testMaskedIdentifierHandlesShortAndEmptyValues() {
        XCTAssertEqual(LogRedactor.maskedIdentifier(deviceId), "cdcdcdcd…")
        XCTAssertEqual(LogRedactor.maskedIdentifier("short"), LogRedactor.placeholder)
        XCTAssertEqual(LogRedactor.maskedIdentifier(""), "")
    }

    func testRedactionIsIdempotent() {
        let once = LogRedactor.redact("token=\(token) /Users/alice/x \(deviceId)")
        XCTAssertEqual(LogRedactor.redact(once), once)
    }
}
