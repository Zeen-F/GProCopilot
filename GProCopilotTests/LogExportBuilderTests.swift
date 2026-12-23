import XCTest
@testable import GProCopilot

final class LogExportBuilderTests: XCTestCase {
    private let token = String(repeating: "ab", count: 32)
    private let deviceId = String(repeating: "cd", count: 16)
    private let fixedDate = Date(timeIntervalSince1970: 1_798_000_000)
    private let fixedTimeZone = TimeZone(secondsFromGMT: 8 * 3600)!

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeSnapshot() -> LogExportSnapshot {
        var snapshot = LogExportSnapshot()
        snapshot.exportedAt = fixedDate
        snapshot.appVersion = "1.0.7"
        snapshot.appBuild = "1"
        snapshot.runId = "0123abcd"
        snapshot.appStartedAt = fixedDate.addingTimeInterval(-3600)
        snapshot.bundlePath = "/Users/alice/Applications/GPro Copilot.app"
        snapshot.osVersion = "macOS 15.0"
        snapshot.architecture = "arm64"
        snapshot.model = "Mac15,6"
        snapshot.isRosetta = false
        snapshot.savedMonitorHost = "192.168.1.42"
        snapshot.savedMonitorPort = 39876
        snapshot.savedMonitorModel = "G Pro 27U 2026"
        snapshot.savedDeviceId = deviceId
        snapshot.activeMonitorModel = "G Pro 27U 2026"
        snapshot.monitorEDIDIdentifier = "XMI3009"
        snapshot.activeSaleModelName = "G Pro 27U"
        snapshot.isMonitorAttachedToMac = true
        snapshot.agentVersionCode = 12
        snapshot.agentVersionName = "1.2.0"
        snapshot.agentCapabilitySummary = "jniRead,jniWrite"
        snapshot.bundledAgentVersionCode = 13
        snapshot.agentUpgradeState = "idle"
        snapshot.agentUninstallState = "idle"
        snapshot.connectionStatus = "disconnected"
        snapshot.reconnectAttempt = 2
        snapshot.lastSleepAt = fixedDate.addingTimeInterval(-300)
        snapshot.lastWakeAt = fixedDate.addingTimeInterval(-200)
        snapshot.lastConnectedAt = fixedDate.addingTimeInterval(-100)
        snapshot.lastDisconnectedAt = fixedDate.addingTimeInterval(-50)
        snapshot.networkPathSatisfied = true
        snapshot.networkPathInterfaces = "en0(wifi),en0(wifi),en1(wired),en0(wifi)"
        snapshot.lastFailureDetail = DiagnosticErrorDetail(
            category: .refused, stage: .tcpConnect, posixCode: 61,
            nwErrorDescription: "token=\(token) /Users/alice/secret",
            retryable: true)
        snapshot.axTrusted = true
        snapshot.listenEventAccess = true
        snapshot.postEventAccess = false
        snapshot.canCreateEventTap = true
        snapshot.mediaBrightnessKeysEnabled = true
        snapshot.mediaVolumeKeysEnabled = false
        snapshot.permissionGuideBranch = "accessibility"
        snapshot.autostartStatus = "已开启"
        snapshot.autoCheckForUpdates = true
        snapshot.updateState = "idle"
        snapshot.updateRateLimitUntil = fixedDate.addingTimeInterval(600)
        snapshot.brightnessSyncEnabled = true
        snapshot.hdrDimmingEnabled = false
        snapshot.synchronizeVRRSwitches = true
        snapshot.restoreOnConnect = true
        snapshot.loggerDroppedWrites = 1
        snapshot.loggerDiskBytes = 2048
        return snapshot
    }

    private func section(_ title: String, in report: String) -> String {
        let marker = "\(title)\n"
        guard let start = report.range(of: marker) else { return "" }
        let remainder = report[start.upperBound...]
        if let next = remainder.range(of: "\n=== ") {
            return String(remainder[..<next.lowerBound]).trimmingCharacters(in: .newlines)
        }
        return String(remainder).trimmingCharacters(in: .newlines)
    }

    func testBuildsThreeSectionReportWithRedactedEnvironmentAndLatestWarnings() {
        var runtimeLines: [String] = ["[2026-12-21 00:00:00.000] [INFO] [Test] info line"]
        for index in 0..<35 {
            let level = index % 2 == 0 ? "WARN" : "ERROR"
            runtimeLines.append("[2026-12-21 00:00:\(String(format: "%02d", index)).000] [\(level)] [Test] event \(index)")
        }
        runtimeLines.append("[2026-12-21 00:01:00.000] [INFO] [Test] tail info")
        let runtime = runtimeLines.joined(separator: "\n") + "\n"

        let report = LogExportBuilder.build(snapshot: makeSnapshot(), runtimeLog: runtime,
                                            timeZone: fixedTimeZone)

        XCTAssertTrue(report.hasPrefix("=== GPro Copilot Log Report ===\nExportedAt: "))
        XCTAssertTrue(report.contains("\n=== Environment ===\n"))
        XCTAssertTrue(report.contains("\n=== Recent Warnings & Errors (Latest 30) ===\n"))
        XCTAssertTrue(report.contains("\n=== Runtime Log ===\n"))
        XCTAssertTrue(report.contains("ExportedAt: 2026-12-23T12:26:40+08:00"))
        XCTAssertFalse(report.contains("2026-12-23T04:26:40Z"))

        let environment = section("=== Environment ===", in: report)
        for prefix in ["App: 1.0.7 (build 1)", "System: macOS 15.0 | arm64 | Mac15,6",
                       "Monitor: ", "Agent: version=12", "Connection: status=disconnected",
                       "LastFailure: ", "Permissions: ax=true", "Preferences: autostart=已开启",
                       "Logger: droppedWrites=1 | diskBytes=2048"] {
            XCTAssertTrue(environment.contains(prefix), "环境段缺少 \(prefix)：\n\(environment)")
        }
        XCTAssertTrue(environment.contains("runId=0123abcd"))
        XCTAssertTrue(environment.contains("deviceId=cdcdcdcd…"))
        XCTAssertTrue(environment.contains("uptime=3600s"))
        XCTAssertTrue(environment.contains("reconnectAttempt=2"))
        XCTAssertTrue(environment.contains("pathSatisfied=true"))
        XCTAssertTrue(environment.contains("interfaces=en0(wifi),en1(wired)"))
        XCTAssertFalse(environment.contains("en0(wifi),en0(wifi)"))
        XCTAssertTrue(environment.contains("capabilities=jniRead,jniWrite"))
        XCTAssertTrue(environment.contains("sleep=2026-12-23T12:21:40+08:00"))
        XCTAssertTrue(environment.contains("wake=2026-12-23T12:23:20+08:00"))
        XCTAssertTrue(environment.contains("connected=2026-12-23T12:25:00+08:00"))
        XCTAssertTrue(environment.contains("disconnected=2026-12-23T12:25:50+08:00"))
        XCTAssertTrue(environment.contains("updateRateLimitUntil=2026-12-23T12:36:40+08:00"))
        XCTAssertFalse(environment.contains("Z"), "头部时间戳不得输出裸 UTC Z：\n\(environment)")
        XCTAssertFalse(environment.contains("/Users/alice"))
        XCTAssertTrue(environment.contains("/Users/<redacted>/Applications"))
        XCTAssertFalse(environment.contains(token))
        XCTAssertTrue(environment.contains("token=<redacted>"))

        let recent = section("=== Recent Warnings & Errors (Latest 30) ===", in: report)
        let recentLines = recent.split(separator: "\n")
        XCTAssertEqual(recentLines.count, 30)
        XCTAssertTrue(recent.contains("event 34"))
        XCTAssertTrue(recent.contains("event 5"))
        XCTAssertFalse(recent.contains("event 4"), "只能保留最新 30 条 WARN/ERROR")
        XCTAssertFalse(recent.contains("info line"))

        let runtimeSection = section("=== Runtime Log ===", in: report)
        XCTAssertTrue(runtimeSection.contains("info line"))
        XCTAssertTrue(runtimeSection.contains("event 0"))
        XCTAssertTrue(runtimeSection.contains("event 34"))
        XCTAssertTrue(runtimeSection.contains("tail info"))

        XCTAssertFalse(report.contains(token))
        XCTAssertFalse(report.contains("/Users/alice"))
    }

    func testCapabilitiesNoneWhenAllDisabled() {
        var snapshot = makeSnapshot()
        snapshot.agentCapabilitySummary = LogExportBuilder.capabilitySummary(MonitorCapabilities())
        let report = LogExportBuilder.build(snapshot: snapshot, runtimeLog: "",
                                            timeZone: fixedTimeZone)
        let environment = section("=== Environment ===", in: report)
        XCTAssertTrue(environment.contains("capabilities=none"), environment)
        XCTAssertFalse(environment.contains("jniRead=false"), environment)

        snapshot.agentCapabilitySummary = ""
        let emptyReport = LogExportBuilder.build(snapshot: snapshot, runtimeLog: "",
                                                 timeZone: fixedTimeZone)
        XCTAssertTrue(section("=== Environment ===", in: emptyReport)
            .contains("capabilities=none"))
    }

    func testCapabilitySummaryListsOnlyEnabledCapabilitiesInOrder() {
        var capabilities = MonitorCapabilities()
        XCTAssertEqual(LogExportBuilder.capabilitySummary(capabilities), "none")
        capabilities.jniRead = true
        capabilities.jniWrite = true
        capabilities.pqRefresh = true
        capabilities.sourceSwitch = true
        XCTAssertEqual(LogExportBuilder.capabilitySummary(capabilities),
                       "jniRead,jniWrite,pqRefresh,sourceSwitch")
    }

    func testDescribeHelpersKeepExistingFormatAndRedaction() {
        let token = String(repeating: "ab", count: 32)
        XCTAssertEqual(LogExportBuilder.describe(AgentUpgradeState.idle), "idle")
        XCTAssertEqual(LogExportBuilder.describe(AgentUpgradeState.failed("token=\(token)")),
                       "failed:token=<redacted>")
        XCTAssertEqual(LogExportBuilder.describe(AgentUninstallState.succeeded), "succeeded")
        XCTAssertEqual(LogExportBuilder.describe(AgentUninstallState.failed("token=\(token)")),
                       "failed:token=<redacted>")
        XCTAssertEqual(LogExportBuilder.describe(AppUpdateState.idle), "idle")
        XCTAssertEqual(LogExportBuilder.describe(AppUpdateState.checking), "checking")
        XCTAssertEqual(LogExportBuilder.describe(AppUpdateState.upToDate), "upToDate")
        XCTAssertEqual(LogExportBuilder.describe(AppUpdateState.failed("token=\(token)")),
                       "failed:token=<redacted>")
    }

    func testEnvironmentIncludesMediaKeyCaptureModeAndBackendStatus() {
        var snapshot = makeSnapshot()
        snapshot.mediaKeyCaptureMode = "limitedAccess"
        snapshot.mediaKeyBackendStatus = "limitedAccessHID(available=true, initialized=true)"
        let report = LogExportBuilder.build(snapshot: snapshot, runtimeLog: "",
                                            timeZone: fixedTimeZone)
        let environment = section("=== Environment ===", in: report)
        XCTAssertTrue(environment.contains("captureMode=limitedAccess"), environment)
        XCTAssertTrue(environment.contains(
            "backend=limitedAccessHID(available=true, initialized=true)"), environment)

        var empty = makeSnapshot()
        empty.mediaKeyCaptureMode = ""
        empty.mediaKeyBackendStatus = ""
        let emptyReport = LogExportBuilder.build(snapshot: empty, runtimeLog: "",
                                                 timeZone: fixedTimeZone)
        let emptyEnvironment = section("=== Environment ===", in: emptyReport)
        XCTAssertTrue(emptyEnvironment.contains("captureMode=None"), emptyEnvironment)
        XCTAssertTrue(emptyEnvironment.contains("backend=None"), emptyEnvironment)
    }

    func testNoWarningsOrErrorsWritesNone() {
        let runtime = "[2026-12-21 00:00:00.000] [INFO] [App] started\n"
        let report = LogExportBuilder.build(snapshot: LogExportSnapshot(), runtimeLog: runtime)
        let recent = section("=== Recent Warnings & Errors (Latest 30) ===", in: report)
        XCTAssertEqual(recent, "None")
        XCTAssertTrue(section("=== Runtime Log ===", in: report).contains("[INFO] [App] started"))
        XCTAssertTrue(section("=== Environment ===", in: report).contains("LastFailure: None"))
    }

    func testWriteReportRedactsRawLegacyMergedLog() throws {
        let root = try temporaryDirectory()
        let logDirectory = root.appendingPathComponent("logs")
        try FileManager.default.createDirectory(at: logDirectory, withIntermediateDirectories: true)
        try Data("legacy token=\(token) /Users/alice/x\n".utf8)
            .write(to: logDirectory.appendingPathComponent("runtime.log"))
        let logger = AppLogger(directory: logDirectory)
        let destination = root.appendingPathComponent("GProCopilot-raw-legacy.log")

        try LogExportBuilder.writeReport(
            snapshot: makeSnapshot(), logger: logger, to: destination, timeZone: fixedTimeZone)

        let text = try String(contentsOf: destination, encoding: .utf8)
        XCTAssertTrue(text.contains("token=<redacted>"), text)
        XCTAssertFalse(text.contains(token))
        XCTAssertFalse(text.contains("/Users/alice"))
    }

    func testBackgroundWriteAtomicallyWritesRedactedReport() async throws {
        let root = try temporaryDirectory()
        let logger = AppLogger(directory: root.appendingPathComponent("logs"))
        logger.log(.info, module: "Test", "hello export")
        logger.log(.warn, module: "Test", "token=\(token) path=/Users/alice/Library")
        logger.flush()

        let destination = root.appendingPathComponent("GProCopilot-20261221-010000.log")
        try await LogExportBuilder.writeReportInBackground(
            snapshot: makeSnapshot(), logger: logger, to: destination, timeZone: fixedTimeZone)

        let text = try String(contentsOf: destination, encoding: .utf8)
        XCTAssertTrue(text.hasPrefix("=== GPro Copilot Log Report ==="))
        XCTAssertTrue(text.contains("ExportedAt: 2026-12-23T12:26:40+08:00"))
        XCTAssertTrue(text.contains("connected=2026-12-23T12:25:00+08:00"))
        XCTAssertTrue(text.contains("=== Environment ==="))
        XCTAssertTrue(text.contains("=== Recent Warnings & Errors (Latest 30) ==="))
        XCTAssertTrue(text.contains("=== Runtime Log ==="))
        XCTAssertTrue(section("=== Runtime Log ===", in: text).contains("hello export"))
        XCTAssertTrue(section("=== Recent Warnings & Errors (Latest 30) ===", in: text).contains("[WARN]"))
        XCTAssertFalse(text.contains(token))
        XCTAssertFalse(text.contains("/Users/alice"))
        XCTAssertTrue(text.contains("<redacted>"))

        let direct = root.appendingPathComponent("direct.log")
        try LogExportBuilder.write("token=\(token) /Users/alice/x\n", to: direct)
        let directText = try String(contentsOf: direct, encoding: .utf8)
        XCTAssertFalse(directText.contains(token))
        XCTAssertFalse(directText.contains("/Users/alice"))
        XCTAssertTrue(directText.contains("<redacted>"))
    }

    func testCurrentSystemInfoReadsSysctlFields() {
        let info = LogExportBuilder.currentSystemInfo()
        XCTAssertFalse(info.osVersion.isEmpty)
        XCTAssertNotEqual(info.architecture, "unknown")
        XCTAssertNotEqual(info.model, "unknown")
    }
}
