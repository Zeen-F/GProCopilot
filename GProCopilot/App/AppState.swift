import AppKit
import Combine
import Foundation
import SwiftUI

enum ConnectionStatus: Equatable {
    case disconnected
    case connecting
    case connected
}

/// 组合会话、控制管线与业务协调器，向 SwiftUI 提供状态和控制入口。
@MainActor
final class AppState: ObservableObject {
    // MARK: - 核心管线与协调器

    let provisioner: AdbProvisioner
    let session: MonitorSessionProtocol
    let pipeline: ControlPipeline
    let connection: ConnectionCoordinator
    let presets: ProfileCoordinator
    let brightness: BrightnessSyncCoordinator
    let input: InputCoordinator
    let hdrDimming: HDRDimmingCoordinator
    let updateService: AppUpdateService
    private let loginItemService: LoginItemService

    // MARK: - 响应式状态

    @Published private(set) var autostartStatus: LoginItemStatus = .notRegistered
    @Published var isReleaseNotesPresented = false

    @Published private(set) var snapshot: MonitorSnapshot = .empty
    /// 首个管线快照是否已应用；UI 测试据此等待订阅就绪，避免与乐观写入竞态。
    private(set) var hasReceivedInitialSnapshot = false
    /// 用于判断松手后的异步快照同步是否已被新的乐观/回读更新取代。
    private var snapshotRevision: UInt64 = 0
    @Published private(set) var loadingPages: Set<String> = []
    @Published private(set) var activeNativePage: NativePage = .overview
    enum SettingsSection { case connection, keyboard }
    @Published var pendingSettingsSection: SettingsSection?
    @Published var menuBarPanelVisible = false
    @Published var isExportingLogReport = false
    @Published var lastLogExportURL: URL?
    @Published var logExportError: String?
    var dismissExportTask: Task<Void, Never>?
    var exportFeedbackEpoch: UInt64 = 0
    @Published private(set) var isSwitchingSource = false
    @Published private(set) var sourceSwitchError: String?
    /// 概览/显示页与游戏页分别持有错误，避免跨页文案串台。
    @Published private(set) var pictureModeErrorMessage: String?
    @Published private(set) var gameControlErrorMessage: String?
    private var pictureModeOperation: UInt64 = 0
    private var gameControlOperation: UInt64 = 0
    @Published private(set) var systemHDRState: SystemHDRState = .unsupported
    @Published private(set) var isHDRToggling = false
    @Published var synchronizeVRRSwitches: Bool {
        didSet { defaults.set(synchronizeVRRSwitches, forKey: AppPreferenceKey.synchronizeVRRSwitches) }
    }
    @Published var restoreOnConnect: Bool {
        didSet {
            defaults.set(restoreOnConnect, forKey: AppPreferenceKey.restoreOnConnect)
        }
    }

    /// 是否允许启动时静默检查更新；关闭后手动检查仍不受影响。
    @Published var autoCheckForUpdates: Bool {
        didSet {
            guard autoCheckForUpdates != oldValue else { return }
            defaults.set(autoCheckForUpdates, forKey: AppPreferenceKey.updateAutoCheckEnabled)
            updateService.autoCheckEnabled = autoCheckForUpdates
            logger.log(.info, module: "Update",
                       "自动检查更新已\(autoCheckForUpdates ? "开启" : "关闭")")
        }
    }

    let logger: AppLogger
    let defaults: UserDefaults
    private let deviceStateStore: DeviceControlStateStore
    private let hdrController: DisplayHDRController
    private let externalDisplayIDProvider: @MainActor () -> CGDirectDisplayID?
    private let hdrRenegotiationDelay: Duration
    private let hdrScreenChangeSettleDelay: Duration
    private let persistStateDebounce: Duration
    private var cancellables: Set<AnyCancellable> = []
    private var snapshotTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var hdrToggleTask: Task<Void, Never>?
    private var persistStateTask: Task<Void, Never>?
    private var confirmedStateTask: Task<Void, Never>?
    private(set) var connectionGeneration: UInt64 = 0
    private var restoredConnectionGeneration: UInt64 = 0
    private var isConnectionInitializing = false
    /// 外接背光拖动期间暂停把管线快照广播到整个视图树；滑块由本地 @State 驱动。
    private var isMonitorBacklightDragging = false
    /// 音量拖动期间同样暂停全局快照广播，避免迟到回写覆盖滑块本地跟手值。
    private var isMonitorVolumeDragging = false
    /// 管线 VRR 事务过渡期：期间的画面模式瞬态不得触发控光绑定。
    private var isVRRTransitionActive = false
    private var lastLoadedAt: [String: Date] = [:]
    let now: () -> Date
    let appStartedAt: Date
    let logExportOptions: LogExportOptions
    private var refreshGeneration: UInt64 = 0
    private var loadingGenerations: [String: UInt64] = [:]
    private var refreshAfterFlight: Set<String> = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var activationObservers: [NSObjectProtocol] = []
    private var screenLockObservers: [NSObjectProtocol] = []
    private var hdrScreenObserver: NSObjectProtocol?
    private let attachmentOverride: (() -> Bool)?
    private var terminateObserver: NSObjectProtocol?

    init(session: MonitorSessionProtocol? = nil,
         provisioner: AdbProvisioner? = nil,
         credentialsStore: AgentCredentialsStore = FileAgentCredentialsStore(),
         defaults: UserDefaults = .standard,
         isMonitorAttached: (() -> Bool)? = nil,
         hdrController: DisplayHDRController? = nil,
         externalDisplayIDProvider: (@MainActor () -> CGDirectDisplayID?)? = nil,
         hdrRenegotiationDelay: Duration = .seconds(2),
         hdrScreenChangeSettleDelay: Duration = .milliseconds(1200),
         profileVerifyDelay: Duration = .milliseconds(1800),
         persistStateDebounce: Duration = .milliseconds(300),
         logger: AppLogger = .shared,
         now: @escaping () -> Date = Date.init,
         loginItemService: LoginItemService? = nil,
         updateService: AppUpdateService? = nil,
         logExportOptions: LogExportOptions = .default) {
        self.now = now
        self.appStartedAt = now()
        self.logExportOptions = logExportOptions
        self.logger = logger
        self.defaults = defaults
        self.loginItemService = loginItemService ?? LoginItemService(defaults: defaults, logger: logger)
        self.updateService = updateService ?? AppUpdateService(defaults: defaults, logger: logger, now: now)
        self.synchronizeVRRSwitches = defaults.bool(forKey: AppPreferenceKey.synchronizeVRRSwitches)
        self.deviceStateStore = DeviceControlStateStore(defaults: defaults)
        self.restoreOnConnect = defaults.object(forKey: AppPreferenceKey.restoreOnConnect) as? Bool ?? true
        self.autoCheckForUpdates = defaults.object(
            forKey: AppPreferenceKey.updateAutoCheckEnabled) as? Bool ?? true
        self.provisioner = provisioner ?? AdbProvisioner(onLog: { [logger] level, message in
            logger.log(level, module: "ADB", message)
        })
        self.attachmentOverride = isMonitorAttached
        self.hdrController = hdrController ?? DisplayHDRController()
        self.hdrRenegotiationDelay = hdrRenegotiationDelay
        self.hdrScreenChangeSettleDelay = hdrScreenChangeSettleDelay
        self.persistStateDebounce = persistStateDebounce
        let activeSession = session ?? MonitorSession(onLog: { level, message in
            logger.log(level, module: "Session", message)
        })
        self.session = activeSession

        let conn = ConnectionCoordinator(
            session: activeSession,
            provisioner: self.provisioner,
            credentialsStore: credentialsStore,
            defaults: defaults)
        self.connection = conn
        self.externalDisplayIDProvider = externalDisplayIDProvider ?? {
            DisplayHDRProbe.targetExternalDisplayID(keywords: conn.autoMatchKeywords)
        }

        let pipe = ControlPipeline(session: activeSession)
        self.pipeline = pipe

        let bright = BrightnessSyncCoordinator(
            pipeline: pipe,
            session: activeSession,
            defaults: defaults)
        self.brightness = bright

        let presetCoord = ProfileCoordinator(
            pipeline: pipe,
            defaults: defaults,
            identityProvider: { conn.currentMonitorIdentity },
            excludeBacklightProvider: { bright.isActive },
            verifyDelay: profileVerifyDelay)
        self.presets = presetCoord

        self.input = InputCoordinator(pipeline: pipe, defaults: defaults)
        self.hdrDimming = HDRDimmingCoordinator(pipeline: pipe, defaults: defaults)

        wireCoordinators()
        wireTermination()
        wireWorkspace()
        wireSystemLock()
        wireActivation()
        wireHDRScreenObserver()
        refreshSystemHDRState()
        // 必须在启动接管写入新映射之前清理上次异常退出的残留；否则新写入会被误判为残留并删除。
        reconcileStaleHIDMediaKeyMappingsIfNeeded()
        startPipelines()
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        logger.log(.info, module: "App",
                   "启动 App \(version) runId=\(logger.runId) macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
    }

    /// 生产启动时清理上次异常退出残留的 Limited Access HID 映射；测试宿主不得触碰真实 HID。
    private func reconcileStaleHIDMediaKeyMappingsIfNeeded() {
        guard !AppRuntimeEnvironment.isRunningTests else { return }
        guard defaults.data(forKey: AppPreferenceKey.mediaKeyHIDOwnedMappings) != nil else { return }
        HIDUserKeyMapper.reconcileStaleOwnedMappings(
            access: DynamicIOHIDUserKeyMappingAccess(),
            defaults: defaults,
            log: { [weak self] level, message in
                self?.logger.log(level, module: "Input", message)
            })
    }

    deinit {
        snapshotTask?.cancel()
        eventTask?.cancel()
        hdrToggleTask?.cancel()
        persistStateTask?.cancel()
        confirmedStateTask?.cancel()
        dismissExportTask?.cancel()
        for observer in workspaceObservers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        for observer in activationObservers { NotificationCenter.default.removeObserver(observer) }
        for observer in screenLockObservers {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
        if let hdrScreenObserver {
            NotificationCenter.default.removeObserver(hdrScreenObserver)
        }
        if let terminateObserver {
            NotificationCenter.default.removeObserver(terminateObserver)
        }
    }

    private func wireCoordinators() {
        connection.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        connection.$sessionState.sink { [weak self] state in
            guard let self else { return }
            // `@Published` 在 willSet 阶段同步派发，延后到下一轮主线程再读取连接态。
            Task { @MainActor [weak self] in self?.input.applyMediaKeyTap() }
            guard !state.isConnected else { return }
            // 会话断开/失效时兜底释放拖动隔离，避免快照广播被永久屏蔽。
            self.isMonitorVolumeDragging = false
            self.isMonitorBacklightDragging = false
        }
        .store(in: &cancellables)
        presets.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        brightness.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        input.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        updateService.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        connection.onLog = { [logger] level, message in logger.log(level, module: "Connection", message) }
        connection.onConnected = { [weak self] in
            guard let self else { return }
            self.connectionGeneration &+= 1
            let generation = self.connectionGeneration
            self.beginConnectionInitialization(generation)
            self.invalidateRefreshes()
            self.refreshPage("overview")
            self.refreshPage("picture")
            self.refreshMonitorVolume()
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.presets.checkScheduleRules(at: self.now())
                await self.restoreLastConfirmedStateIfNeeded(for: generation)
                await self.finishConnectionInitialization(generation)
            }
        }

        connection.onAttachmentChanged = { [weak self] attached in
            guard let self else { return }
            self.input.applyMediaKeyTap()
            self.refreshSystemHDRState()
            guard attached else { return }
            self.invalidateRefreshes()
            self.refreshActivePage()
        }

        presets.onLog = { [logger] level, message in logger.log(level, module: "Presets", message) }

        brightness.onLog = { [logger] level, message in logger.log(level, module: "Brightness", message) }
        brightness.hasVisibleUI = { [weak self] in
            self?.menuBarPanelVisible == true || (NSApp.isActive && NSApp.windows.contains { $0.isVisible && $0.canBecomeMain })
        }
        brightness.onEnabledChanged = { [weak self] _ in
            self?.input.applyHotkeys()
        }
        brightness.onCaptureStateChanged = { [weak self] in
            self?.input.applyMediaKeyTap()
        }

        input.onLog = { [logger] level, message in logger.log(level, module: "Input", message) }
        input.snapshotProvider = { [weak self] in self?.snapshot ?? .empty }
        input.cableBrightnessDisplay = { [weak self] in
            guard let self, self.connection.cableValues?.brightness != nil else { return nil }
            return self.localCable?.displayID
        }
        input.adjustCable = { [weak self] parameter, direction, media in
            guard let self else { return }
            self.connection.adjustCable(parameter, direction: direction,
                                        mediaStep: media ? self.input.mediaBrightnessStep : nil)
        }
        // Read the current state after @Published has delivered its will-change notifications.
        connection.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let available = [CableParameter.brightness, .contrast].filter {
                    self.localCable != nil && self.connection.cableValues?[$0] != nil
                }
                self.input.setCableParameters(Set(available))
            }
            .store(in: &cancellables)
        input.canControlProvider = { [weak self] in
            guard let self else { return false }
            return self.isConnected
        }
        input.isTargetAttachedProvider = { [weak self] in
            self?.isMonitorAttachedToMac ?? false
        }
        input.isBrightnessSyncActiveProvider = { [weak self] in
            self?.brightness.isActive ?? false
        }
        input.isBuiltinBrightnessAvailableProvider = { [weak self] in
            self?.brightness.isBuiltinAvailable ?? false
        }
        input.currentBuiltinBrightnessProvider = { [weak self] in
            self?.brightness.currentBuiltinBrightness()
        }
        input.setBuiltinBrightnessProvider = { [weak self] value in
            self?.brightness.applyMediaKeyBuiltinBrightness(value) ?? false
        }
        hdrDimming.canControlProvider = { [weak self] in self?.isConnected ?? false }
        hdrDimming.isSuspendedProvider = { [weak self] in
            guard let self else { return true }
            return self.isVRRTransitionActive || self.presets.isBusy
        }
        hdrDimming.onLog = { [logger] level, message in logger.log(level, module: "Display", message) }
        hdrDimming.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        input.autoMatchKeywordsProvider = { [weak self] in
            self?.connection.autoMatchKeywords ?? [MonitorModelRegistry.edidProductName]
        }
        input.onUserBacklightAdjusted = { [weak self] value in
            self?.brightness.recordUserBacklight(value, source: .user)
        }
    }

    private func wireTermination() {
        terminateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            // .main 队列保证主线程；退出通知返回前必须完成日志与子进程回收。
            MainActor.assumeIsolated {
                self?.logger.log(.info, module: "App", "应用退出")
                self?.provisioner.shutdown()
                self?.logger.flush()
            }
        }
    }

    private func wireWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.logger.log(.info, module: "App", "系统唤醒，刷新活跃页面")
                await self.connection.handleSystemWake()
                self.connection.refreshAttachmentState()
                self.input.resumeMediaKeyCaptureAfterSystemWake()
                self.refreshSystemHDRState()
                self.invalidateRefreshes()
                self.refreshActivePage()
            }
        })
        workspaceObservers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.input.suspendMediaKeyCaptureForSystemSleep()
                self?.connection.handleSystemSleep()
                self?.logger.log(.info, module: "App", "系统即将睡眠")
            }
        })
    }

    private func wireSystemLock() {
        let center = DistributedNotificationCenter.default()
        screenLockObservers.append(center.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.input.suspendMediaKeyCaptureForScreenLock()
            }
        })
        screenLockObservers.append(center.addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.input.resumeMediaKeyCaptureAfterScreenUnlock()
            }
        })
    }

    private func wireActivation() {
        // 状态栏面板、HUD 这类辅助窗口可能让 SwiftUI scenePhase 保持 active；
        // 以 AppKit 的真实激活事件为准。
        for name in [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeMainNotification] {
            activationObservers.append(NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] notification in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if name == NSWindow.didBecomeMainNotification {
                        guard let window = notification.object as? NSWindow, window.canBecomeMain else { return }
                    }
                    if name == NSApplication.didBecomeActiveNotification {
                        self.input.reconcileScreenLockState()
                    }
                    self.refreshMediaKeyPermissionStatus()
                    if !self.isConnected { self.connection.refreshAttachmentState() }
                    self.refreshSystemHDRState()
                    self.logger.log(.info, module: "App", "应用或主窗口激活，刷新活跃页面")
                    self.refreshActivePage()
                }
            })
        }
    }

    private func wireHDRScreenObserver() {
        hdrScreenObserver = DisplayHDRProbe.observeScreenParameterChanges { [weak self] in
            self?.handleScreenParametersChangedForHDR()
        }
    }

    private func handleScreenParametersChangedForHDR() {
        refreshSystemHDRState()
        guard isHDRToggling else { return }
        scheduleHDRToggleCompletion(after: hdrScreenChangeSettleDelay)
    }

    private func scheduleHDRToggleCompletion(after delay: Duration) {
        hdrToggleTask?.cancel()
        hdrToggleTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.finishHDRToggleTransition()
        }
    }

    private func finishHDRToggleTransition() {
        hdrToggleTask = nil
        refreshSystemHDRState()
        if isConnected {
            invalidateRefreshes()
            refreshPage("overview")
            refreshPage("picture")
        }
        isHDRToggling = false
    }

    // MARK: - 连接时自动恢复上次已确认状态

    private var currentDeviceId: String? {
        guard let savedId = connection.savedMonitor?.deviceId, !savedId.isEmpty else {
            return nil
        }
        return savedId
    }

    private func beginConnectionInitialization(_ generation: UInt64) {
        isConnectionInitializing = true
        persistStateTask?.cancel()
    }

    private func finishConnectionInitialization(_ generation: UInt64) async {
        guard generation == connectionGeneration else { return }
        isConnectionInitializing = false
        schedulePersistConfirmedState(await pipeline.confirmedControlState)
    }

    private func schedulePersistConfirmedState(_ confirmed: SavedDeviceControlState) {
        guard !isConnectionInitializing, isConnected, !confirmed.isEmpty,
              let deviceId = currentDeviceId else { return }
        let generation = connectionGeneration
        persistStateTask?.cancel()
        let debounce = persistStateDebounce
        persistStateTask = Task { [weak self] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled, let self, !self.isConnectionInitializing,
                  self.isConnected, self.connectionGeneration == generation,
                  self.currentDeviceId == deviceId else { return }
            self.deviceStateStore.save(confirmed, for: deviceId)
        }
    }

    func restoreLastConfirmedStateIfNeeded(for generation: UInt64) async {
        guard generation == connectionGeneration,
              restoredConnectionGeneration != generation else { return }
        restoredConnectionGeneration = generation

        guard restoreOnConnect, isConnected,
              let deviceId = currentDeviceId,
              let saved = deviceStateStore.load(deviceId: deviceId),
              !saved.isEmpty else { return }

        let isStillCurrent = { [weak self] in
            guard let self else { return false }
            return generation == self.connectionGeneration
                && self.isConnected
                && self.currentDeviceId == deviceId
        }
        guard isStillCurrent() else { return }

        let currentDevice = try? await session.fetchState()
        guard isStillCurrent() else { return }
        let currentState = SavedDeviceControlState(
            backlight: currentDevice?.backlight ?? snapshot.backlight,
            volume: currentDevice?.volume ?? snapshot.volume,
            muted: currentDevice?.muted ?? snapshot.muted
        )
        let activeSchedule = ProfileScheduleWindow.activeRule(
            in: presets.configuration.rules,
            atMinute: ProfileScheduleWindow.minute(from: now())
        )
        let skipBacklightForProfile = presets.isBusy
            || activeSchedule != nil
            || presets.configuration.session != nil

        let plan = ConnectionRestorePlan.resolve(
            restoreOnConnect: restoreOnConnect,
            isConnected: isConnected,
            saved: saved,
            current: currentState,
            brightnessSyncActive: brightness.isActive,
            skipBacklightForProfile: skipBacklightForProfile,
            volumeSetMayUnmute: true
        )
        guard isStillCurrent(), !plan.isEmpty else { return }

        if let targetBacklight = plan.targetBacklight {
            guard isStillCurrent() else { return }
            do {
                try await pipeline.setBacklight(
                    targetBacklight,
                    rampDurationMs: EaseOutQuadRamp.defaultDurationMs,
                    debounceMs: 0,
                    userInitiated: false
                )
            } catch {
                logger.log(.warn, module: "Connection",
                           "恢复上次背光失败（目标 \(targetBacklight)）：\(error.localizedDescription)")
            }
        }
        if let targetVolume = plan.targetVolume {
            guard isStillCurrent() else { return }
            do {
                try await pipeline.setVolume(targetVolume, debounceMs: 0)
            } catch {
                logger.log(.warn, module: "Connection",
                           "恢复上次音量失败（目标 \(targetVolume)）：\(error.localizedDescription)")
            }
        }
        if let targetMuted = plan.targetMuted {
            guard isStillCurrent() else { return }
            do {
                try await pipeline.setMuted(targetMuted)
            } catch {
                logger.log(.warn, module: "Connection",
                           "恢复上次静音状态失败（目标 \(targetMuted)）：\(error.localizedDescription)")
            }
        }
        logger.log(.info, module: "Connection",
                   "连接恢复上次状态：背光=\(plan.targetBacklight.map(String.init) ?? "跳过") 音量=\(plan.targetVolume.map(String.init) ?? "跳过") 静音=\(plan.targetMuted.map(String.init) ?? "跳过")")
    }

    private func startPipelines() {
        brightness.start(
            displayNameProvider: { [weak self] in
                // 亮度曲线档案按显示器 EDID 产品名归档；自动匹配名字的第一项就是它。
                self?.connection.autoMatchKeywords.first ?? MonitorModelRegistry.edidProductName
            },
            canControlProvider: { [weak self] in
                // 内建屏亮度跟随只在线缆挂载到本机时生效；纯网络控制不参与跟随。
                guard let self else { return false }
                return self.isConnected && self.isMonitorAttachedToMac
            },
            isPresetBusyProvider: { [weak self] in
                guard let self else { return true }
                return self.presets.isBusy || self.presets.configuration.applicationIncomplete
            },
            isHDRProvider: { [weak self] in self?.snapshot.isHDR ?? false },
            supportsBacklightRampProvider: { [weak self] in
                self?.connection.capabilities.backlightRamp ?? false
            })

        presets.startScheduling()
        input.applyHotkeys()
        if !AppRuntimeEnvironment.isRunningTests {
            input.startAudioRouteMonitoring()
        }

        Task { [weak self] in
            guard let self else { return }
            await self.pipeline.start()
            // 连接初始化可能立即刷新并发出首个 hdrChanged；必须先安装无重放的事件订阅。
            // 初始快照就绪也不能先于事件订阅，否则紧接着的用户刷新可能丢失联动事件。
            let eventStream = await self.pipeline.subscribeEvents()
            self.eventTask = Task { [weak self] in
                for await event in eventStream {
                    guard let self else { break }
                    await self.handlePipelineEvent(event)
                }
            }
            await self.connection.start()

            let snapStream = await self.pipeline.subscribeSnapshots()
            self.snapshotTask = Task { [weak self] in
                for await snap in snapStream {
                    guard let self else { break }
                    // 拖动期间只更新本地滑块，避免每帧触发全树重绘。
                    if !self.isMonitorBacklightDragging && !self.isMonitorVolumeDragging {
                        self.snapshot = snap
                        self.snapshotRevision &+= 1
                    }
                    self.hasReceivedInitialSnapshot = true
                    self.input.observeConfirmedLightMode(await self.pipeline.confirmedLightMode)
                }
            }

            let confirmedStream = await self.pipeline.subscribeConfirmedControlState()
            self.confirmedStateTask = Task { [weak self] in
                for await confirmed in confirmedStream {
                    guard let self else { break }
                    self.schedulePersistConfirmedState(confirmed)
                }
            }

            if self.connection.savedMonitor != nil {
                await self.connection.restoreSavedMonitor()
            }
        }
    }

    private func handlePipelineEvent(_ event: PipelineEvent) async {
        switch event {
        case .log(let message):
            logger.log(message.hasPrefix("刷新 ") ? .warn : .error, module: "Control", message)
        case .deviceBacklightChanged(let value):
            guard !isMonitorBacklightDragging else { break }
            brightness.recordUserBacklight(value, source: .remote)
        case .pictureEditedByUser:
            presets.scheduleAutosaveActiveProfile()
        case .vrrTransitionChanged(let isActive):
            isVRRTransitionActive = isActive
        case .hdrChanged:
            await hdrDimming.handlePipelineEvent(event)
        case .pictureModeChanged:
            break
        }
    }

    // MARK: - 连接与设备身份（转发至 ConnectionCoordinator）

    var isConnected: Bool { connection.isConnected }
    var agentPort: UInt16 { UInt16(connection.savedMonitor?.port ?? connection.defaultPort) }
    var agentCapabilities: MonitorCapabilities { connection.capabilities }

    var connectionStatus: ConnectionStatus {
        switch connection.sessionState {
        case .connected: return .connected
        case .connecting: return .connecting
        case .disconnected, .failed: return .disconnected
        }
    }

    var statusText: String {
        switch connection.sessionState {
        case .connected(let ep, _): return "已连接（\(ep.canonicalHost)）"
        case .connecting: return "连接中..."
        case .failed(let msg): return "连接失败：\(msg)"
        case .disconnected: return connection.savedMonitor == nil ? "未配置显示器" : "未连接"
        }
    }

    var savedMonitor: SavedMonitor? { connection.savedMonitor }
    var lastSleepAt: Date? { connection.lastSleepAt }
    var lastWakeAt: Date? { connection.lastWakeAt }
    var lastConnectedAt: Date? { connection.lastConnectedAt }
    var lastDisconnectedAt: Date? { connection.lastDisconnectedAt }
    var monitorCandidates: [MonitorCandidate] { connection.candidates }
    var isDiscoveringMonitor: Bool { connection.isDiscovering }
    var isMonitorSetupInProgress: Bool { connection.isSetupInProgress }
    var monitorSetupMessage: String? { connection.setupMessage }
    var monitorSetupError: String? { connection.setupError }
    var isMonitorAttachedToMac: Bool {
        attachmentOverride?() ?? connection.isMonitorAttachedToMac
    }
    var monitorControlAllowed: Bool { isConnected }
    var activeMonitorModel: MonitorModel? {
        connection.activeMonitorModel.isIdentified ? connection.activeMonitorModel : nil
    }
    var localCable: CableMonitor? {
        connection.wiredControlAvailable ? connection.cableDisplay : nil
    }
    var monitorEDIDIdentifier: String? { localCable?.identifier ?? connection.monitorEDIDIdentifier }
    var displayName: String {
        if let localCable { return localCable.name }
        let model = connection.activeMonitorModel
        if model.isIdentified { return model.displayName }
        if let sale = connection.activeSaleModelName, !sale.isEmpty { return sale }
        return "GPro Copilot"
    }
    var monitorModelSubtitle: String { localCable?.identifier ?? connection.activeMonitorModel.subtitle ?? "Monitor" }

    func discoverMonitors() {
        Task { await connection.discoverMonitors() }
    }

    func setupMonitor(_ candidate: MonitorCandidate) {
        Task { await connection.setupMonitor(candidate) }
    }

    func restoreSavedMonitor() {
        Task { await connection.restoreSavedMonitor() }
    }

    func forgetSavedMonitor() {
        Task { await connection.forgetSavedMonitor() }
    }

    var agentUninstallState: AgentUninstallState { connection.agentUninstallState }
    var agentUninstallWarning: String? { connection.agentUninstallWarning }

    func uninstallAgent() {
        Task { await connection.uninstallAgent() }
    }

    var agentUpgradeState: AgentUpgradeState { connection.agentUpgradeState }

    func retryAgentUpgrade() {
        Task { await connection.retryAgentUpgrade() }
    }

    // MARK: - 快照派生状态

    var activeSource: String { snapshot.activeSourceName }
    var isDesktopSource: Bool { snapshot.isDesktopSource == true }
    var supportsSoundEffect: Bool { agentCapabilities.soundEffect }
    var supportsUsbCControl: Bool { agentCapabilities.usbCControl }
    var isHDRNow: Bool { snapshot.isHDR }
    var showHdrToneMapping: Bool { snapshot.isHDR }
    var canToggleSystemHDR: Bool { isMonitorAttachedToMac && systemHDRState.isSupported }

    func refreshSystemHDRState() {
        guard isMonitorAttachedToMac else {
            systemHDRState = .unsupported
            return
        }
        let displayID = externalDisplayIDProvider()
        systemHDRState = hdrController.queryState(for: displayID)
    }

    func setSystemHDREnabled(_ enabled: Bool) {
        guard canToggleSystemHDR, !isHDRToggling else { return }
        guard let displayID = externalDisplayIDProvider() else {
            refreshSystemHDRState()
            return
        }
        let current = hdrController.queryState(for: displayID)
        guard current.isSupported else {
            systemHDRState = .unsupported
            return
        }
        if current.isEnabled == enabled {
            systemHDRState = current
            return
        }

        isHDRToggling = true
        logger.log(.info, module: "Display", "切换外接显示器系统 HDR：\(enabled ? "开启" : "关闭")（displayID=\(displayID)）")

        guard hdrController.setEnabled(enabled, for: displayID) else {
            isHDRToggling = false
            refreshSystemHDRState()
            logger.log(.warn, module: "Display", "系统 HDR 切换失败（displayID=\(displayID)）")
            return
        }

        systemHDRState = SystemHDRState(isSupported: true, isEnabled: enabled)
        scheduleHDRToggleCompletion(after: hdrRenegotiationDelay)
    }
    var isCustomColorTemp: Bool { snapshot.colorTemp == 3 }
    var monitorVolume: Int? { snapshot.volume }
    var monitorMuted: Bool? { snapshot.muted }
    var monitorBrightnessValue: Int? {
        MonitorBrightnessResolver.resolve(
            sync: brightness.controller?.lastTargetBacklight,
            current: snapshot.backlight,
            lastKnown: snapshot.backlight,
            syncEnabled: brightness.isActive)
    }

    var gameModeHintText: String {
        if !snapshot.gameModeKnown { return "尚未读取当前画面模式" }
        return snapshot.isGameMode
            ? "当前处于游戏模式，准星与辅助功能可用"
            : "当前非游戏模式，部分辅助功能可能不生效"
    }

    var gameModeHintIsWarning: Bool {
        snapshot.gameModeKnown && !snapshot.isGameMode
    }

    // MARK: - 页面刷新（统一走 ControlPipeline）

    /// 兼容入口：与侧边栏、主菜单共用同一个同步页面状态源。
    func navigate(to page: NativePage) {
        selectPage(page)
    }

    func showSettingsSection(_ section: SettingsSection) {
        pendingSettingsSection = section
        selectPage(.settings)
    }

    func canOpenPage(_ page: NativePage) -> Bool {
        !page.needsConnection || isConnected ||
            (localCable != nil && (page == .picture || page == .audio))
    }

    /// 侧边栏与主菜单共用的页面切换入口：当前页以 `activeNativePage` 为单一数据源，
    /// 需要连接的页面在未连接时回退到概览。
    func selectPage(_ page: NativePage) {
        let target = canOpenPage(page) ? page : .overview
        guard activeNativePage != target else { return }
        if target != .settings { pendingSettingsSection = nil }
        activeNativePage = target
        refreshActivePage()
    }

    func onNativePageAppear(_ page: NativePage) {
        activeNativePage = page
        refreshActivePage()
    }

    func refreshActivePage() {
        if localCable != nil {
            if activeNativePage.section == .control { connection.readCableValues() }
            return
        }
        switch activeNativePage {
        case .overview: refreshPage("overview")
        case .picture: refreshPage("picture")
        case .audio: refreshPage("audio")
        case .game: refreshPage("game")
        case .light: refreshPage("light")
        case .automation, .settings: break
        }
    }

    private func invalidateRefreshes() {
        refreshGeneration &+= 1
        lastLoadedAt.removeAll()
    }

    func refreshPage(_ page: String) {
        guard isConnected, let scope = RefreshScope(rawValue: page) else { return }
        if loadingPages.contains(page) {
            if loadingGenerations[page] != refreshGeneration { refreshAfterFlight.insert(page) }
            return
        }
        guard PageRefreshPolicy.shouldLoad(isLoaded: lastLoadedAt[page] != nil,
                                          isLoading: false, loadedAt: lastLoadedAt[page], now: now()) else { return }
        runRefresh(page: page, scope: scope)
    }

    func refreshMonitorVolume() { refreshPage("audio") }

    private func runRefresh(page: String, scope: RefreshScope) {
        let generation = refreshGeneration
        loadingPages.insert(page)
        loadingGenerations[page] = generation
        Task { [weak self] in
            guard let self else { return }
            await self.pipeline.refresh(scope)
            self.loadingPages.remove(page)
            self.loadingGenerations.removeValue(forKey: page)
            if self.refreshGeneration == generation, self.isConnected { self.lastLoadedAt[page] = self.now() }
            if self.refreshAfterFlight.remove(page) != nil { self.refreshPage(page) }
        }
    }

    // MARK: - 画面 / 音频 / 游戏 / 信号源写入（统一走 ControlPipeline）

    /// 在主线程同步写入乐观快照，避免滑块松手瞬间先弹回旧值再等异步快照跳回新值。
    /// 若底层管线拒绝或写入失败，会在异步任务 catch 时回读管线权威快照覆盖。
    private func applyOptimisticSnapshot(_ mutate: (inout MonitorSnapshot) -> Void) {
        guard monitorControlAllowed, !isPresetBusy else { return }
        var next = snapshot
        mutate(&next)
        if next != snapshot {
            snapshot = next
            snapshotRevision &+= 1
        }
    }

    func setMonitorVolume(_ value: Int, live: Bool = false) {
        let clamped = min(max(value, 0), 100)
        if !live {
            applyOptimisticSnapshot {
                $0.volume = clamped
                $0.muted = false
            }
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.pipeline.setVolume(clamped,
                                                  debounceMs: live ? 0 : 40,
                                                  notifySnapshot: !live)
            } catch {
                if !live || !self.isMonitorVolumeDragging {
                    self.snapshot = await self.pipeline.snapshot
                }
            }
        }
    }

    /// 外接音量拖动生命周期：期间暂停全局快照广播，仅由滑块本地状态驱动。
    func beginMonitorVolumeDrag() {
        isMonitorVolumeDragging = true
    }

    func endMonitorVolumeDrag() {
        isMonitorVolumeDragging = false
        syncSnapshotAfterDrag { $0.isMonitorVolumeDragging }
    }

    private func syncSnapshotAfterDrag(isStillDragging: @escaping @MainActor (AppState) -> Bool) {
        let revision = snapshotRevision
        Task { @MainActor [weak self] in
            guard let self else { return }
            let latest = await self.pipeline.snapshot
            guard !isStillDragging(self), self.snapshotRevision == revision else { return }
            if latest != self.snapshot {
                self.snapshot = latest
            }
            self.snapshotRevision &+= 1
        }
    }

    func setMonitorMuted(_ muted: Bool) {
        // 取消静音且当前音量为 0 时不抢先乐观展示 (muted: false, volume: 0)，
        // 等待管线返回确认快照后一次性刷新 UI。
        if muted || (snapshot.volume ?? 0) > 0 {
            applyOptimisticSnapshot { $0.muted = muted }
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.pipeline.setMuted(muted)
            } catch {
                self.snapshot = await self.pipeline.snapshot
            }
        }
    }

    func setPictureSlider(title: String, value: Int, jniKey: String?, settingsKeys: [String],
                          rampDurationMs: Int? = nil, debounceMs: UInt64 = 40,
                          live: Bool = false) {
        let kind: PictureSliderKind
        switch settingsKeys.first {
        case "picture_backlight", "xiaomi_picture_backlight": kind = .backlight
        case "picture_brightness": kind = .brightness
        case "picture_contrast": kind = .contrast
        case "picture_saturation": kind = .saturation
        case "picture_hue": kind = .hue
        case "picture_sharpness": kind = .sharpness
        default: return
        }
        let clamped = min(max(value, kind.range.lowerBound), kind.range.upperBound)
        if !live {
            applyOptimisticSnapshot { $0[kind.field] = .int(clamped) }
            if kind == .backlight {
                brightness.recordUserBacklight(clamped, source: .user)
            }
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.pipeline.setSlider(kind, value: clamped,
                                                  rampDurationMs: rampDurationMs,
                                                  debounceMs: debounceMs,
                                                  notifySnapshot: !live)
            } catch {
                // 拖动中的失败先不打断本地跟手；松手后的失败再回读权威快照。
                if !live || !self.isMonitorBacklightDragging {
                    self.snapshot = await self.pipeline.snapshot
                }
            }
        }
    }

    /// 外接背光拖动生命周期：期间暂停全局快照广播，仅由滑块本地状态驱动。
    func beginMonitorBacklightDrag() {
        isMonitorBacklightDragging = true
    }

    func endMonitorBacklightDrag() {
        isMonitorBacklightDragging = false
        syncSnapshotAfterDrag { $0.isMonitorBacklightDragging }
    }

    func setColorGain(title: String, settingsKey: String, jniKey: String, value: Int) {
        let r = min(max(settingsKey == "picture_red_gain" ? value : (snapshot.redGain ?? 1024), 524), 1524)
        let g = min(max(settingsKey == "picture_green_gain" ? value : (snapshot.greenGain ?? 1024), 524), 1524)
        let b = min(max(settingsKey == "picture_blue_gain" ? value : (snapshot.blueGain ?? 1024), 524), 1524)
        applyOptimisticSnapshot {
            $0.colorTemp = 3
            $0.redGain = r
            $0.greenGain = g
            $0.blueGain = b
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.pipeline.setColorGains(red: r, green: g, blue: b, debounceMs: 80)
            } catch {
                self.snapshot = await self.pipeline.snapshot
            }
        }
    }

    func dismissPictureModeError() {
        pictureModeOperation &+= 1
        pictureModeErrorMessage = nil
    }

    func dismissGameControlError() {
        gameControlOperation &+= 1
        gameControlErrorMessage = nil
    }

    func setMode(_ mode: Int) {
        dismissPictureModeError()
        let operation = pictureModeOperation
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.pipeline.setPictureMode(mode)
            } catch {
                guard self.pictureModeOperation == operation else { return }
                self.pictureModeErrorMessage = error.localizedDescription
                self.logger.log(.error, module: "Control",
                                "画面模式切换失败：\(error.localizedDescription)")
                // 跨域拒绝时管线已同步真实信号域；这里再取一次快照并刷新当前页，
                // 让模式按钮立刻收敛到正确的 HDR / SDR 分组。
                self.snapshot = await self.pipeline.snapshot
                self.refreshActivePage()
            }
        }
    }

    func setColorTemp(_ uiValue: Int) {
        applyOptimisticSnapshot { $0.colorTemp = uiValue }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.pipeline.setColorTemp(uiValue)
            } catch {
                self.snapshot = await self.pipeline.snapshot
            }
        }
    }

    func setLocalDimming(_ value: Int) {
        Task { try? await pipeline.setLocalDimming(value) }
    }

    func setHdrToneMapping(_ uiValue: Int) {
        Task { try? await pipeline.setHdrToneMapping(uiValue) }
    }

    func setDynamicDefinition(_ value: Int) {
        Task { try? await pipeline.setDynamicDefinition(value) }
    }

    func setResponseTime(_ value: Int) {
        Task { try? await pipeline.setResponseTime(value) }
    }

    func setGamut(_ value: Int) {
        Task { try? await pipeline.setColorSpace(value) }
    }

    func setLightSensor(_ enabled: Bool) {
        Task { try? await pipeline.setLightSensor(enabled) }
    }

    func setCrosshair(_ index: Int) {
        Task {
            try? await pipeline.setCrosshair(index)
        }
    }

    func setGameFeature(_ kind: GameFeatureKind, value: Int) {
        Task { try? await pipeline.setGameFeature(kind, value: value) }
    }

    func setMode320(_ enabled: Bool) {
        let linked = synchronizeVRRSwitches
        performGameControl { [pipeline] in
            if linked { try await pipeline.setVRR(mode320: enabled, freesync: enabled) }
            else { try await pipeline.setMode320Hz(enabled) }
        }
    }

    func setFreesync(_ enabled: Bool) {
        let linked = synchronizeVRRSwitches
        performGameControl { [pipeline] in
            if linked { try await pipeline.setVRR(mode320: enabled, freesync: enabled) }
            else { try await pipeline.setFreesync(enabled) }
        }
    }

    var hdrDimmingBindingEnabled: Bool {
        get { hdrDimming.enabled }
        set { hdrDimming.enabled = newValue }
    }
    var hdrDimmingHDRLevel: Int {
        get { hdrDimming.hdrLevel }
        set { Task { await hdrDimming.setLevel(newValue, forHDR: true) } }
    }
    var hdrDimmingSDRLevel: Int {
        get { hdrDimming.sdrLevel }
        set { Task { await hdrDimming.setLevel(newValue, forHDR: false) } }
    }

    func setGamePreset(_ preset: GamePreset) {
        let isHDR = isHDRNow
        performGameControl { [pipeline] in
            try await pipeline.setGamePreset(preset, isHDR: isHDR)
        }
    }

    private func performGameControl(_ work: @escaping () async throws -> Void) {
        dismissGameControlError()
        let operation = gameControlOperation
        Task { [weak self] in
            guard let self else { return }
            do {
                try await work()
            } catch {
                guard self.gameControlOperation == operation else { return }
                self.gameControlErrorMessage = error.localizedDescription
                self.snapshot = await self.pipeline.snapshot
            }
        }
    }

    func setSource(_ input: Int) {
        guard !isSwitchingSource else { return }
        isSwitchingSource = true
        sourceSwitchError = nil
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.pipeline.switchSource(input)
            } catch {
                self.sourceSwitchError = error.localizedDescription
            }
            self.isSwitchingSource = false
        }
    }

    // MARK: - 声音 / USB-C / 画质扩展

    func setSoundMode(_ mode: Int) {
        applyOptimisticSnapshot { $0.soundMode = mode }
        Task { try? await pipeline.setSoundMode(mode) }
    }

    func setAudioOutputDevice(_ device: Int) {
        applyOptimisticSnapshot { $0.audioOutputDevice = device }
        Task { try? await pipeline.setAudioOutputDevice(device) }
    }

    func setDap(_ kind: SoundDapKind, value: Int) {
        let clamped = min(max(value, 0), 10)
        applyOptimisticSnapshot { snapshot in
            switch kind {
            case .surround: snapshot.dapSurround = clamped
            case .dialogue: snapshot.dapDialogueEnhance = clamped
            case .bass: snapshot.dapBassEnhance = clamped
            }
        }
        Task { [weak self] in
            try? await self?.pipeline.setDapParam(kind, value: clamped, debounceMs: 120)
        }
    }

    func setEqualizerBand(index: Int, value: Int, debounceMs: UInt64 = 150) {
        let clamped = min(max(value, -10), 10)
        applyOptimisticSnapshot { snapshot in
            switch index {
            case 0: snapshot.eqBand120 = clamped
            case 1: snapshot.eqBand500 = clamped
            case 2: snapshot.eqBand1500 = clamped
            case 3: snapshot.eqBand4500 = clamped
            case 4: snapshot.eqBand10000 = clamped
            default: break
            }
        }
        Task { [weak self] in
            try? await self?.pipeline.setEqualizerBand(
                index: index, value: clamped, debounceMs: debounceMs)
        }
    }

    func resetEqualizer() {
        applyOptimisticSnapshot { snapshot in
            snapshot.eqBand120 = 0
            snapshot.eqBand500 = 0
            snapshot.eqBand1500 = 0
            snapshot.eqBand4500 = 0
            snapshot.eqBand10000 = 0
        }
        Task { [weak self] in
            try? await self?.pipeline.resetEqualizer()
        }
    }

    func setUsbCType(_ value: Int) {
        applyOptimisticSnapshot { $0.usbCType = value }
        Task { try? await pipeline.setUsbCType(value) }
    }

    func setUsbPowerSupply(_ value: Int) {
        applyOptimisticSnapshot { $0.usbPowerSupply = value }
        Task { try? await pipeline.setUsbPowerSupply(value) }
    }

    func setLowBlueLight(_ value: Int) {
        let clamped = min(max(value, 0), 100)
        applyOptimisticSnapshot { $0.lowBlueLight = clamped }
        Task { try? await pipeline.setLowBlueLight(clamped) }
    }

    func setGamma(_ value: Int) {
        let clamped = min(max(value, 0), 1)
        applyOptimisticSnapshot { $0.gamma = clamped }
        Task { try? await pipeline.setGamma(clamped) }
    }

    func setGammaOffset(_ value: Int) {
        let clamped = min(max(value, -4), 4)
        applyOptimisticSnapshot { $0.gammaOffset = clamped }
        Task { try? await pipeline.setGammaOffset(clamped) }
    }

    // MARK: - 氛围灯（乐观快照 + 管线权威回滚）

    func setLightMode(_ value: Int) {
        applyOptimisticSnapshot { $0.lightMode = value }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.pipeline.setLightMode(value)
                self.input.observeConfirmedLightMode(await self.pipeline.confirmedLightMode)
            } catch {
                self.snapshot = await self.pipeline.snapshot
            }
        }
    }

    func setLightIllumination(_ uiValue: Int) {
        let value = min(max(uiValue, 1), 15) - 1
        applyOptimisticSnapshot { $0.lightIllumination = value }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.pipeline.setLightIllumination(value, debounceMs: 60)
            } catch {
                self.snapshot = await self.pipeline.snapshot
            }
        }
    }

    func setLightColorTemp(_ value: Int) {
        guard snapshot.lightMode == 0 else { return }
        let clamped = min(max(value, 0), 2)
        applyOptimisticSnapshot { $0.lightColorTemp = clamped }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.pipeline.setLightColorTemp(clamped)
            } catch {
                self.snapshot = await self.pipeline.snapshot
            }
        }
    }

    func setLightColor(_ value: Int) {
        guard snapshot.lightMode == 2 else { return }
        let clamped = min(max(value, 0), 4)
        applyOptimisticSnapshot { $0.lightColorValue = clamped }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.pipeline.setLightColorValue(clamped)
            } catch {
                self.snapshot = await self.pipeline.snapshot
            }
        }
    }

    // MARK: - 预设与自动任务（转发至 ProfileCoordinator）

    var presetConfiguration: DisplayProfileStoreConfig { presets.configuration }
    var activePresetID: String? { presets.activeProfileID }
    var activePresetName: String { presets.activeProfileName ?? "未启用" }
    var isPresetBusy: Bool { presets.isBusy }
    var presetOperationText: String { presets.operationText ?? "" }
    var presetError: String? {
        get { presets.profileError }
        set { presets.profileError = newValue }
    }
    var automaticTaskStatus: String { presets.scheduleStatusText }

    func createPreset(name: String) { Task { await presets.createProfile(name: name) } }
    func applyPreset(id: String, edit: Bool = false) {
        Task {
            if activePresetID != id || presetConfiguration.applicationIncomplete {
                await presets.applyProfile(id: id)
            }
            if edit, presets.profileError == nil {
                selectPage(.picture)
            }
        }
    }
    func deletePreset(id: String) { Task { await presets.deleteProfile(id: id) } }
    func renamePreset(id: String, name: String) { presets.renameProfile(id: id, name: name) }
    func saveAutomaticTask(_ rule: ProfileScheduleRule) { presets.saveScheduleRule(rule) }
    func deleteAutomaticTask(id: String) { presets.deleteScheduleRule(id: id) }
    func moveAutomaticTask(id: String, offset: Int) { presets.moveScheduleRule(id: id, offset: offset) }
    func checkAutomaticTasks() { Task { await presets.checkScheduleRules() } }

    // MARK: - 亮度跟随（转发至 BrightnessSyncCoordinator）

    var brightnessSync: BrightnessSyncController? { brightness.controller }
    var brightnessSyncEnabled: Bool {
        get { brightness.enabled }
        set { brightness.enabled = newValue }
    }
    var builtinBrightness: Double? { brightness.builtinBrightness }
    var builtinBrightnessAvailable: Bool { brightness.isBuiltinAvailable }
    func setBuiltinBrightness(_ value: Double, animated: Bool = false, live: Bool = false) {
        brightness.setBuiltinBrightness(value, animated: animated, publish: !live)
    }

    /// 内建屏亮度拖动生命周期：期间抑制系统亮度通知与 @Published 刷新。
    func beginBuiltinBrightnessDrag() {
        brightness.beginBuiltinBrightnessDrag()
    }

    func endBuiltinBrightnessDrag() {
        brightness.endBuiltinBrightnessDrag()
    }

    // MARK: - 快捷键与媒体键（转发至 InputCoordinator）

    var mediaKeyCaptureMode: MediaKeyCaptureMode { input.captureMode }
    var mediaKeyPermissionGranted: Bool { input.mediaKeyPermissionGranted }
    var shouldShowMediaKeyPermissionBanner: Bool { input.shouldShowMediaKeyPermissionBanner }
    var shouldShowLimitedAccessBackendWarning: Bool { input.shouldShowLimitedAccessBackendWarning }
    var customHotkeys: [ShortcutBinding] { input.customHotkeys }
    func addCustomHotkey(_ binding: ShortcutBinding = ShortcutBinding(action: .localDimmingToggle)) throws { try input.addCustomHotkey(binding) }
    func updateCustomHotkey(_ binding: ShortcutBinding) throws { try input.updateCustomHotkey(binding) }
    func recordCustomHotkey(id: UUID, modifier: String, key: String) throws { try input.recordCustomHotkey(id: id, modifier: modifier, key: key) }
    func removeCustomHotkey(id: UUID) { input.removeCustomHotkey(id: id) }
    var cableKeysEnabled: Bool {
        get { input.cableKeysEnabled }
        set { input.cableKeysEnabled = newValue }
    }
    var mediaBrightnessKeysEnabled: Bool {
        get { input.mediaBrightnessKeysEnabled }
        set { input.mediaBrightnessKeysEnabled = newValue }
    }
    var mediaVolumeKeysEnabled: Bool {
        get { input.mediaVolumeKeysEnabled }
        set { input.mediaVolumeKeysEnabled = newValue }
    }
    var mediaBrightnessStep: Int {
        get { input.mediaBrightnessStep }
        set { input.mediaBrightnessStep = newValue }
    }
    var mediaVolumeStep: Int {
        get { input.mediaVolumeStep }
        set { input.mediaVolumeStep = newValue }
    }
    var mediaBrightnessTargetMode: BrightnessKeyTargetMode {
        get { input.mediaBrightnessTargetMode }
        set { input.mediaBrightnessTargetMode = newValue }
    }

    func setMediaKeyCaptureMode(_ mode: MediaKeyCaptureMode) {
        input.setMediaKeyCaptureMode(mode)
    }
    func refreshMediaKeyPermissionStatus(userInitiated: Bool = false) {
        input.refreshMediaKeyPermissionStatus(userInitiated: userInitiated)
    }
    func requestMediaKeyPermission() { input.requestMediaKeyPermission() }
    func shutdownMediaKeyCapture() { input.shutdownCaptureBackends() }

    // MARK: - 系统工具与日志

    var isAutostartEnabled: Bool { autostartStatus == .enabled }

    func refreshAutostartStatus() {
        autostartStatus = loginItemService.status
    }

    func reconcileAutostartOnLaunch() {
        autostartStatus = loginItemService.reconcileOnLaunch()
    }

    func setAutostart(_ enabled: Bool) {
        let status = loginItemService.setEnabled(enabled)
        autostartStatus = status
        switch status {
        case .enabled:
            log("登录自启已开启")
        case .requiresApproval:
            log("登录自启需在系统设置中批准")
        case .notRegistered:
            log(enabled ? "登录自启未注册" : "登录自启已关闭")
        case .notFound:
            logger.log(.warn, module: "App", "登录自启项未找到")
        case .failed(let message):
            logger.log(.warn, module: "App", "登录自启设置失败：\(message)")
        }
    }

    func openLoginItemsSettings() {
        loginItemService.openLoginItemsSettings()
    }

    // MARK: - 应用更新

    var updateState: AppUpdateState { updateService.state }
    var hasUnignoredUpdate: Bool { updateService.hasUnignoredUpdate }
    var currentAppVersion: String { updateService.currentVersion }

    func checkForUpdates(userInitiated: Bool = false) {
        guard !updateState.isBusy else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.updateService.checkForUpdates(userInitiated: userInitiated)
            guard userInitiated, case .available = self.updateState else { return }
            self.presentReleaseNotes()
        }
    }

    func presentReleaseNotes() {
        guard updateState.releaseInfo != nil else { return }
        isReleaseNotesPresented = true
    }

    func dismissReleaseNotes() {
        if case .installing = updateState { return }
        isReleaseNotesPresented = false
    }

    func ignoreAvailableUpdate() {
        guard case .available(let info) = updateState else { return }
        isReleaseNotesPresented = false
        updateService.ignoreVersion(info.version)
    }

    func canInstallInPlace(_ info: AppReleaseInfo) -> Bool {
        updateService.canInstallInPlace(info)
    }

    func installUpdate(_ info: AppReleaseInfo) {
        guard !updateState.isBusy else { return }
        if !canInstallInPlace(info) { isReleaseNotesPresented = false }
        updateService.installUpdate(info)
    }

    func cancelInstall() { updateService.cancelInstall() }
    func openReleasesPage() { updateService.openReleasesPage() }

    func openUpdateDownload() {
        isReleaseNotesPresented = false
        guard case .available(let info) = updateState else { return }
        updateService.openReleasePage(info)
    }

    func log(_ message: String) { logger.log(.info, module: "App", message) }
}
