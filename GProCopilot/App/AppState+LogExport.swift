import AppKit
import Foundation
import UniformTypeIdentifiers

/// `AppState` 日志导出的可注入依赖；默认值保持生产行为不变。
struct LogExportOptions {
    var dismissDelayNanoseconds: UInt64
    var dismissSleep: @Sendable (UInt64) async throws -> Void
    var writer: @Sendable (LogExportSnapshot, AppLogger, URL) async throws -> Void

    init(
        dismissDelayNanoseconds: UInt64 = 8_000_000_000,
        dismissSleep: @escaping @Sendable (UInt64) async throws -> Void = { nanoseconds in
            try await Task.sleep(nanoseconds: nanoseconds)
        },
        writer: @escaping @Sendable (LogExportSnapshot, AppLogger, URL) async throws -> Void = {
            snapshot, logger, url in
            try await LogExportBuilder.writeReportInBackground(
                snapshot: snapshot, logger: logger, to: url)
        }
    ) {
        self.dismissDelayNanoseconds = dismissDelayNanoseconds
        self.dismissSleep = dismissSleep
        self.writer = writer
    }

    static let `default` = LogExportOptions()
}

extension AppState {
    // MARK: - 运行日志导出

    func exportLogReport() {
        let panel = NSSavePanel()
        panel.title = "导出运行日志"
        panel.nameFieldStringValue = "GProCopilot-\(LogExportBuilder.logFilenameTimestamp(now())).log"
        panel.allowedContentTypes = [UTType(filenameExtension: "log") ?? .plainText]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await exportLogReport(to: url) }
    }

    func exportLogReport(to url: URL) async {
        guard !isExportingLogReport else { return }
        invalidateExportFeedback()
        isExportingLogReport = true
        logExportError = nil
        lastLogExportURL = nil
        defer { isExportingLogReport = false }

        let snapshot = makeLogExportSnapshot()
        let logger = self.logger
        do {
            try await logExportOptions.writer(snapshot, logger, url)
            invalidateExportFeedback()
            lastLogExportURL = url
            scheduleExportFeedbackDismiss()
        } catch {
            invalidateExportFeedback()
            logExportError = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            logger.log(.warn, module: "App",
                       "导出运行日志失败：\(logExportError ?? "unknown")")
        }
    }

    /// 收起已完成的导出反馈（成功/失败）；导出进行中时跳过，避免抹掉进度状态。
    func clearLogExportFeedback() {
        guard !isExportingLogReport else { return }
        guard lastLogExportURL != nil || logExportError != nil else { return }
        invalidateExportFeedback()
        lastLogExportURL = nil
        logExportError = nil
    }

    private func invalidateExportFeedback() {
        dismissExportTask?.cancel()
        dismissExportTask = nil
        exportFeedbackEpoch &+= 1
    }

    private func scheduleExportFeedbackDismiss() {
        let expectedEpoch = exportFeedbackEpoch
        let delay = logExportOptions.dismissDelayNanoseconds
        let sleep = logExportOptions.dismissSleep
        dismissExportTask = Task { [weak self] in
            do {
                try await sleep(delay)
            } catch {
                return
            }
            guard !Task.isCancelled, let self,
                  self.exportFeedbackEpoch == expectedEpoch else { return }
            self.lastLogExportURL = nil
            self.logExportError = nil
            self.dismissExportTask = nil
        }
    }

    /// 在 @MainActor 同步采集 AppState 当前状态，构建单文件日志报告头部快照。
    func makeLogExportSnapshot() -> LogExportSnapshot {
        let current = now()
        let system = LogExportBuilder.currentSystemInfo()
        var snapshot = LogExportSnapshot()
        snapshot.exportedAt = current
        snapshot.appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        snapshot.appBuild = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"
        snapshot.runId = logger.runId
        snapshot.appStartedAt = appStartedAt
        snapshot.bundlePath = Bundle.main.bundlePath
        snapshot.osVersion = system.osVersion
        snapshot.architecture = system.architecture
        snapshot.model = system.model
        snapshot.isRosetta = system.isRosetta

        snapshot.savedMonitorHost = connection.savedMonitor?.host
        snapshot.savedMonitorPort = connection.savedMonitor?.port
        snapshot.savedMonitorModel = connection.savedMonitor?.model
        snapshot.savedDeviceId = connection.savedMonitor?.deviceId
        snapshot.activeMonitorModel = connection.activeMonitorModel.isIdentified
            ? connection.activeMonitorModel.displayName : nil
        snapshot.monitorEDIDIdentifier = connection.monitorEDIDIdentifier
        snapshot.activeSaleModelName = connection.activeSaleModelName
        snapshot.isMonitorAttachedToMac = isMonitorAttachedToMac

        let capabilities = connection.capabilities
        snapshot.agentVersionCode = capabilities.versionCode
        snapshot.agentVersionName = capabilities.versionName
        snapshot.agentCapabilitySummary = LogExportBuilder.capabilitySummary(capabilities)
        snapshot.bundledAgentVersionCode = AdbProvisioner.bundledAgentVersionCode()
        snapshot.agentUpgradeState = LogExportBuilder.describe(agentUpgradeState)
        snapshot.agentUninstallState = LogExportBuilder.describe(agentUninstallState)

        switch connection.sessionState {
        case .connected: snapshot.connectionStatus = "connected"
        case .connecting: snapshot.connectionStatus = "connecting"
        case .disconnected: snapshot.connectionStatus = "disconnected"
        case .failed(let message):
            snapshot.connectionStatus = "failed:\(LogRedactor.redact(message))"
        }
        snapshot.reconnectAttempt = connection.currentReconnectAttempt
        snapshot.lastSleepAt = connection.lastSleepAt
        snapshot.lastWakeAt = connection.lastWakeAt
        snapshot.lastConnectedAt = connection.lastConnectedAt
        snapshot.lastDisconnectedAt = connection.lastDisconnectedAt
        snapshot.networkPathSatisfied = connection.lastNetworkPathSatisfied
        snapshot.networkPathInterfaces = connection.lastNetworkPathInterfaces
        snapshot.lastFailureDetail = connection.lastFailureDetail

        let permission = input.mediaKeyPermissionStatus
        snapshot.axTrusted = permission.axTrusted
        snapshot.listenEventAccess = permission.listenEventAccess
        snapshot.postEventAccess = permission.postEventAccess
        snapshot.canCreateEventTap = permission.canCreateEventTap
        snapshot.mediaBrightnessKeysEnabled = input.mediaBrightnessKeysEnabled
        snapshot.mediaVolumeKeysEnabled = input.mediaVolumeKeysEnabled
        snapshot.mediaKeyCaptureMode = input.captureMode.rawValue
        snapshot.mediaKeyBackendStatus = input.mediaKeyBackendDiagnosticStatus
        snapshot.permissionGuideBranch = MediaKeyPermissionGuide.current.requiresManualAdd
            ? "systemAndAppProtection" : "accessibility"

        snapshot.autostartStatus = LogRedactor.redact(autostartStatus.label)
        snapshot.autoCheckForUpdates = autoCheckForUpdates
        snapshot.updateState = LogExportBuilder.describe(updateService.state)
        if let date = defaults.object(forKey: AppPreferenceKey.updateRateLimitUntil) as? Date {
            snapshot.updateRateLimitUntil = date
        } else if let interval = defaults.object(
            forKey: AppPreferenceKey.updateRateLimitUntil) as? Double, interval > 0 {
            snapshot.updateRateLimitUntil = Date(timeIntervalSince1970: interval)
        }
        snapshot.brightnessSyncEnabled = brightness.enabled
        snapshot.hdrDimmingEnabled = hdrDimming.enabled
        snapshot.synchronizeVRRSwitches = synchronizeVRRSwitches
        snapshot.restoreOnConnect = restoreOnConnect

        let stats = logger.stats()
        snapshot.loggerDroppedWrites = stats.droppedWrites
        snapshot.loggerDiskBytes = stats.fileBytes
        return snapshot
    }
}
