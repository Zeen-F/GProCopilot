import Darwin
import Foundation

/// 同步采集的轻量环境快照，仅用于生成单份纯文本日志报告。
struct LogExportSnapshot: Equatable, Sendable {
    var exportedAt: Date = Date()
    var appVersion: String = "unknown"
    var appBuild: String = "unknown"
    var runId: String = ""
    var appStartedAt: Date = Date()
    var bundlePath: String = ""

    var osVersion: String = "unknown"
    var architecture: String = "unknown"
    var model: String = "unknown"
    var isRosetta: Bool = false

    var savedMonitorHost: String?
    var savedMonitorPort: Int?
    var savedMonitorModel: String?
    var savedDeviceId: String?
    var activeMonitorModel: String?
    var monitorEDIDIdentifier: String?
    var activeSaleModelName: String?
    var isMonitorAttachedToMac: Bool = false

    var agentVersionCode: Int = 0
    var agentVersionName: String = ""
    var agentCapabilitySummary: String = ""
    var bundledAgentVersionCode: Int?
    var agentUpgradeState: String = "idle"
    var agentUninstallState: String = "idle"

    var connectionStatus: String = "disconnected"
    var reconnectAttempt: Int = 0
    var lastSleepAt: Date?
    var lastWakeAt: Date?
    var lastConnectedAt: Date?
    var lastDisconnectedAt: Date?
    var networkPathSatisfied: Bool?
    var networkPathInterfaces: String?
    var lastFailureDetail: DiagnosticErrorDetail?

    var axTrusted: Bool = false
    var listenEventAccess: Bool = false
    var postEventAccess: Bool = false
    var canCreateEventTap: Bool = false
    var mediaBrightnessKeysEnabled: Bool = false
    var mediaVolumeKeysEnabled: Bool = false
    var mediaKeyCaptureMode: String = ""
    var mediaKeyBackendStatus: String = ""
    var permissionGuideBranch: String = ""

    var autostartStatus: String = ""
    var autoCheckForUpdates: Bool = true
    var updateState: String = "idle"
    var updateRateLimitUntil: Date?
    var brightnessSyncEnabled: Bool = false
    var hdrDimmingEnabled: Bool = false
    var synchronizeVRRSwitches: Bool = false
    var restoreOnConnect: Bool = true

    var loggerDroppedWrites: Int = 0
    var loggerDiskBytes: Int = 0
}

struct LogExportSystemInfo: Equatable, Sendable {
    var osVersion: String
    var architecture: String
    var model: String
    var isRosetta: Bool
}

/// 纯 Swift 的单文件日志报告构建器；零子进程、零网络、零额外持久化。
enum LogExportBuilder {
    static let reportHeader = "=== GPro Copilot Log Report ==="
    static let environmentHeader = "=== Environment ==="
    static let recentHeader = "=== Recent Warnings & Errors (Latest 30) ==="
    static let runtimeHeader = "=== Runtime Log ==="

    static func currentSystemInfo() -> LogExportSystemInfo {
        let process = ProcessInfo.processInfo
        return LogExportSystemInfo(
            osVersion: process.operatingSystemVersionString,
            architecture: sysctlString("hw.machine") ?? "unknown",
            model: sysctlString("hw.model") ?? "unknown",
            isRosetta: sysctlInt("sysctl.proc_translated") == 1)
    }

    /// 构建三段式纯文本报告，并在最终出口执行一次统一脱敏。
    /// `timeZone` 默认使用本机时区，输出带本地偏移的 ISO-8601 时间。
    static func build(snapshot: LogExportSnapshot,
                      runtimeLog: String,
                      timeZone: TimeZone = .current) -> String {
        let warningLines = runtimeLog
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { $0.contains("[WARN]") || $0.contains("[ERROR]") }
        let recentText = warningLines.isEmpty
            ? "None"
            : warningLines.suffix(30).joined(separator: "\n")

        var lines: [String] = [
            reportHeader,
            "ExportedAt: \(formatDate(snapshot.exportedAt, timeZone: timeZone))",
            "",
            environmentHeader,
        ]
        lines.append(contentsOf: environmentLines(snapshot, timeZone: timeZone))
        lines.append("")
        lines.append(recentHeader)
        lines.append(recentText)
        lines.append("")
        lines.append(runtimeHeader)

        let normalizedRuntime = runtimeLog.hasSuffix("\n")
            ? String(runtimeLog.dropLast())
            : runtimeLog
        if !normalizedRuntime.isEmpty {
            lines.append(normalizedRuntime)
        }
        return LogRedactor.redact(lines.joined(separator: "\n") + "\n")
    }

    /// 对原始文本兜底脱敏后原子写入；已构建好的报告请走内部 `writeRedacted`。
    static func write(_ report: String, to url: URL) throws {
        try writeRedacted(LogRedactor.redact(report), to: url)
    }

    private static func writeRedacted(_ report: String, to url: URL) throws {
        try Data(report.utf8).write(to: url, options: .atomic)
    }

    static func writeReport(snapshot: LogExportSnapshot,
                            logger: AppLogger,
                            to url: URL,
                            timeZone: TimeZone = .current) throws {
        let runtime = logger.readMergedLog()
        let report = build(snapshot: snapshot, runtimeLog: runtime, timeZone: timeZone)
        try writeRedacted(report, to: url)
    }

    /// 后台队列构建并落盘，避免阻塞 @MainActor。
    static func writeReportInBackground(snapshot: LogExportSnapshot,
                                        logger: AppLogger,
                                        to url: URL,
                                        timeZone: TimeZone = .current) async throws {
        try await Task.detached(priority: .utility) {
            try writeReport(snapshot: snapshot, logger: logger, to: url, timeZone: timeZone)
        }.value
    }

    // MARK: - Shared formatting

    static func capabilitySummary(_ capabilities: MonitorCapabilities) -> String {
        var enabled: [String] = []
        if capabilities.jniRead { enabled.append("jniRead") }
        if capabilities.jniWrite { enabled.append("jniWrite") }
        if capabilities.pqRefresh { enabled.append("pqRefresh") }
        if capabilities.backlightRamp { enabled.append("backlightRamp") }
        if capabilities.sourceSwitch { enabled.append("sourceSwitch") }
        if capabilities.stateEvents { enabled.append("stateEvents") }
        if capabilities.soundEffect { enabled.append("soundEffect") }
        if capabilities.usbCControl { enabled.append("usbCControl") }
        if capabilities.systemSettings { enabled.append("systemSettings") }
        if capabilities.videoSignal { enabled.append("videoSignal") }
        if capabilities.frontSightRefresh { enabled.append("frontSightRefresh") }
        return enabled.isEmpty ? "none" : enabled.joined(separator: ",")
    }

    static func logFilenameTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    static func describe(_ state: AgentUpgradeState) -> String {
        switch state {
        case .idle: return "idle"
        case .upgrading: return "upgrading"
        case .succeeded: return "succeeded"
        case .failed(let message): return "failed:\(LogRedactor.redact(message))"
        }
    }

    static func describe(_ state: AgentUninstallState) -> String {
        switch state {
        case .idle: return "idle"
        case .running: return "running"
        case .succeeded: return "succeeded"
        case .failed(let message): return "failed:\(LogRedactor.redact(message))"
        }
    }

    static func describe(_ state: AppUpdateState) -> String {
        switch state {
        case .idle: return "idle"
        case .checking: return "checking"
        case .upToDate: return "upToDate"
        case .available(let info): return "available:\(info.version)"
        case .downloading(let info, let progress):
            return "downloading:\(info.version):\(Int(progress * 100))%"
        case .installing(let info): return "installing:\(info.version)"
        case .failed(let message): return "failed:\(LogRedactor.redact(message))"
        }
    }

    // MARK: - Formatting

    private static func environmentLines(_ snapshot: LogExportSnapshot,
                                         timeZone: TimeZone) -> [String] {
        let savedMonitor: String
        if let host = snapshot.savedMonitorHost {
            savedMonitor = "\(host):\(snapshot.savedMonitorPort ?? 0)"
        } else {
            savedMonitor = "None"
        }
        let deviceId = snapshot.savedDeviceId.map(LogRedactor.maskedIdentifier) ?? "None"
        let agentName = snapshot.agentVersionName.isEmpty ? "None" : snapshot.agentVersionName
        let capabilities = snapshot.agentCapabilitySummary.isEmpty
            ? "none" : snapshot.agentCapabilitySummary
        let guide = snapshot.permissionGuideBranch.isEmpty
            ? "None" : snapshot.permissionGuideBranch
        let captureMode = snapshot.mediaKeyCaptureMode.isEmpty
            ? "None" : snapshot.mediaKeyCaptureMode
        let backendStatus = snapshot.mediaKeyBackendStatus.isEmpty
            ? "None" : snapshot.mediaKeyBackendStatus
        let autostart = snapshot.autostartStatus.isEmpty ? "None" : snapshot.autostartStatus

        let uptime = max(0, Int(snapshot.exportedAt.timeIntervalSince(snapshot.appStartedAt)))
        let app = "App: \(snapshot.appVersion) (build \(snapshot.appBuild))"
            + " | runId=\(snapshot.runId) | uptime=\(uptime)s"
            + " | bundle=\(snapshot.bundlePath)"
        let system = "System: \(snapshot.osVersion) | \(snapshot.architecture)"
            + " | \(snapshot.model) | rosetta=\(snapshot.isRosetta)"
        let monitor = "Monitor: saved=\(savedMonitor)"
            + " | model=\(snapshot.savedMonitorModel ?? "None")"
            + " | deviceId=\(deviceId)"
            + " | identified=\(snapshot.activeMonitorModel ?? "None")"
            + " | edid=\(snapshot.monitorEDIDIdentifier ?? "None")"
            + " | sale=\(snapshot.activeSaleModelName ?? "None")"
            + " | attached=\(snapshot.isMonitorAttachedToMac)"
        let agent = "Agent: version=\(snapshot.agentVersionCode) | name=\(agentName)"
            + " | capabilities=\(capabilities)"
            + " | bundledVersionCode=\(snapshot.bundledAgentVersionCode.map(String.init) ?? "None")"
            + " | upgrade=\(snapshot.agentUpgradeState)"
            + " | uninstall=\(snapshot.agentUninstallState)"
        let connection = "Connection: status=\(snapshot.connectionStatus)"
            + " | reconnectAttempt=\(snapshot.reconnectAttempt)"
            + " | sleep=\(formatDate(snapshot.lastSleepAt, timeZone: timeZone))"
            + " | wake=\(formatDate(snapshot.lastWakeAt, timeZone: timeZone))"
            + " | connected=\(formatDate(snapshot.lastConnectedAt, timeZone: timeZone))"
            + " | disconnected=\(formatDate(snapshot.lastDisconnectedAt, timeZone: timeZone))"
            + " | pathSatisfied=\(formatOptionalBool(snapshot.networkPathSatisfied))"
            + " | interfaces=\(compactInterfaces(snapshot.networkPathInterfaces))"
        let lastFailure = "LastFailure: \(snapshot.lastFailureDetail?.logSummary ?? "None")"
        let permissions = "Permissions: ax=\(snapshot.axTrusted)"
            + " | listen=\(snapshot.listenEventAccess)"
            + " | post=\(snapshot.postEventAccess)"
            + " | tapCreate=\(snapshot.canCreateEventTap)"
            + " | mediaBrightness=\(snapshot.mediaBrightnessKeysEnabled)"
            + " | mediaVolume=\(snapshot.mediaVolumeKeysEnabled)"
            + " | captureMode=\(captureMode)"
            + " | backend=\(backendStatus)"
            + " | guide=\(guide)"
        let preferences = "Preferences: autostart=\(autostart)"
            + " | autoUpdate=\(snapshot.autoCheckForUpdates)"
            + " | updateState=\(snapshot.updateState)"
            + " | updateRateLimitUntil=\(formatDate(snapshot.updateRateLimitUntil, timeZone: timeZone))"
            + " | brightnessSync=\(snapshot.brightnessSyncEnabled)"
            + " | hdrDimming=\(snapshot.hdrDimmingEnabled)"
            + " | vrr=\(snapshot.synchronizeVRRSwitches)"
            + " | restore=\(snapshot.restoreOnConnect)"
        let logger = "Logger: droppedWrites=\(snapshot.loggerDroppedWrites)"
            + " | diskBytes=\(snapshot.loggerDiskBytes)"
        return [app, system, monitor, agent, connection, lastFailure,
                permissions, preferences, logger]
    }

    private static func formatDate(_ date: Date?, timeZone: TimeZone) -> String {
        guard let date else { return "None" }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = timeZone
        return formatter.string(from: date)
    }

    private static func compactInterfaces(_ raw: String?) -> String {
        guard let raw else { return "None" }
        var seen = Set<String>()
        var result: [String] = []
        for part in raw.split(separator: ",") {
            let item = part.trimmingCharacters(in: .whitespaces)
            guard !item.isEmpty, seen.insert(item).inserted else { continue }
            result.append(item)
        }
        return result.isEmpty ? "None" : result.joined(separator: ",")
    }

    private static func formatOptionalBool(_ value: Bool?) -> String {
        guard let value else { return "unknown" }
        return value ? "true" : "false"
    }

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }

    private static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }
}
