import AppKit
import Foundation

/// 媒体键捕获层读取的用户偏好快照。
struct MediaKeyCapturePreferences: Equatable {
    var brightnessKeysEnabled: Bool
    var volumeKeysEnabled: Bool
    var brightnessTargetMode: BrightnessKeyTargetMode
}

/// 媒体键捕获层的平台依赖与测试注入收口。
struct MediaKeyCaptureDependencies {
    var captureMode: MediaKeyCaptureMode?
    var environment: [String: String]
    var permissionStatusProvider: (() -> MediaKeyPermissionStatus)?
    var passiveAuthorizationProvider: (() -> Bool)?
    var limitedAccessBackend: MediaKeyCaptureBackend?
    var fullAccessBackend: MediaKeyCaptureBackend?
    var audioOutputMatchesProvider: (@MainActor () -> Bool)?
    var hasOtherExternalDisplayProvider: (@MainActor () -> Bool)?
    var screenLockStateProvider: () -> Bool

    init(permissionStatusProvider: (() -> MediaKeyPermissionStatus)? = nil,
         captureMode: MediaKeyCaptureMode? = nil,
         environment: [String: String] = ProcessInfo.processInfo.environment,
         passiveAuthorizationProvider: (() -> Bool)? = nil,
         limitedAccessBackend: MediaKeyCaptureBackend? = nil,
         fullAccessBackend: MediaKeyCaptureBackend? = nil,
         audioOutputMatchesProvider: (@MainActor () -> Bool)? = nil,
         hasOtherExternalDisplayProvider: (@MainActor () -> Bool)? = nil,
         screenLockStateProvider: @escaping () -> Bool = ScreenLockProbe.isScreenLocked) {
        self.permissionStatusProvider = permissionStatusProvider
        self.captureMode = captureMode
        self.environment = environment
        self.passiveAuthorizationProvider = passiveAuthorizationProvider
        self.limitedAccessBackend = limitedAccessBackend
        self.fullAccessBackend = fullAccessBackend
        self.audioOutputMatchesProvider = audioOutputMatchesProvider
        self.hasOtherExternalDisplayProvider = hasOtherExternalDisplayProvider
        self.screenLockStateProvider = screenLockStateProvider
    }

    static let live = MediaKeyCaptureDependencies()
}

/// 媒体键捕获生命周期协调器：模式分流、权限诊断、两套后端启停、
/// 锁屏/休眠暂停状态机、音频路由监听与捕获计划计算。
@MainActor
final class MediaKeyCaptureCoordinator: ObservableObject {
    // MARK: - 公开状态

    @Published private(set) var captureMode: MediaKeyCaptureMode
    @Published private(set) var limitedAccessBackendAvailable = true
    /// 系统事件监听（CGEventTap）的真实授权状态；与当前模式是否需要权限分离。
    @Published private(set) var systemEventTapPermissionGranted: Bool

    /// 对外契约：Limited Access 不需要也不探测事件监听权限，因此始终视为可用。
    var mediaKeyPermissionGranted: Bool {
        captureMode == .limitedAccess ? true : systemEventTapPermissionGranted
    }

    var requiresMediaKeyPermission: Bool {
        captureMode == .fullAccess
            && (preferences.brightnessKeysEnabled || preferences.volumeKeysEnabled)
    }

    /// 仅完整权限模式且已开启媒体键接管但缺少权限时展示权限横幅。
    var shouldShowMediaKeyPermissionBanner: Bool {
        requiresMediaKeyPermission && !mediaKeyPermissionGranted
    }

    /// 免权限后端底层不可用时引导用户切回完整权限模式。
    var shouldShowLimitedAccessBackendWarning: Bool {
        captureMode == .limitedAccess && !limitedAccessBackendAvailable
    }

    /// 供诊断日志记录的当前激活后端状态；只读，不触发权限探测。
    var mediaKeyBackendDiagnosticStatus: String {
        switch captureMode {
        case .fullAccess:
            return "fullAccessEventTap(running=\(mediaKeyTap.isRunning), enabledKeys=\(mediaKeyTap.enabledKeys.count))"
        case .limitedAccess:
            return "limitedAccessHID(available=\(limitedAccessBackendAvailable), initialized=\(limitedBackend != nil))"
        }
    }

    /// 只读完整权限快照，供环境诊断采集；不会触发系统授权弹窗。
    var mediaKeyPermissionStatus: MediaKeyPermissionStatus {
        if captureMode == .limitedAccess {
            return MediaKeyPermissionStatus(
                axTrusted: false, listenEventAccess: false, postEventAccess: false,
                canCreateEventTap: true)
        }
        return permissionStatusProvider()
    }

    // MARK: - 回调与运行时注入

    /// 截获的媒体键事件统一向上抛出给门面层。
    var onTrigger: ((MediaKeyKind) async -> Void)?
    var onLog: ((LogLevel, String) -> Void)?

    var preferencesProvider: () -> MediaKeyCapturePreferences = {
        MediaKeyCapturePreferences(brightnessKeysEnabled: false,
                                   volumeKeysEnabled: false,
                                   brightnessTargetMode: .followMouse)
    }

    /// 有线模式只接管亮度键，保留原有 Agent 的音量与亮度跟随偏好。
    var cableBrightnessDisplay: (@MainActor () -> CGDirectDisplayID?)?
    private var hasCableBrightness: Bool { cableBrightnessDisplay?() != nil }
    var brightnessSyncActive: Bool {
        !hasCableBrightness && isBrightnessSyncActiveProvider?() == true
    }

    var canControlProvider: (@MainActor () -> Bool)?
    var isTargetAttachedProvider: (@MainActor () -> Bool)?
    var isBrightnessSyncActiveProvider: (@MainActor () -> Bool)?
    var isBuiltinBrightnessAvailableProvider: (@MainActor () -> Bool)?
    var autoMatchKeywordsProvider: (@MainActor () -> [String])?
    var audioOutputMatchesProvider: (@MainActor () -> Bool)?
    var hasOtherExternalDisplayProvider: (@MainActor () -> Bool)?

    // MARK: - 后端与系统状态

    let mediaKeyTap: MediaKeyTap
    private let fullAccessBackend: MediaKeyCaptureBackend
    private let defaults: UserDefaults
    private let limitedAccessBackendOverride: MediaKeyCaptureBackend?
    private let permissionStatusProvider: () -> MediaKeyPermissionStatus
    private let screenLockStateProvider: () -> Bool
    private var limitedBackend: MediaKeyCaptureBackend?
    private var audioRouteListener: AnyObject?
    private var isScreenLocked = false
    private var isSystemSleeping = false
    private var didShutdown = false

    private var preferences: MediaKeyCapturePreferences {
        var current = preferencesProvider()
        if hasCableBrightness { current.volumeKeysEnabled = false }
        return current
    }

    var isCaptureSuspended: Bool { isScreenLocked || isSystemSleeping }

    init(defaults: UserDefaults = .standard,
         dependencies: MediaKeyCaptureDependencies = .live) {
        self.defaults = defaults
        let tap = MediaKeyTap()
        self.mediaKeyTap = tap
        self.fullAccessBackend = dependencies.fullAccessBackend ?? tap
        self.limitedAccessBackendOverride = dependencies.limitedAccessBackend
        self.audioOutputMatchesProvider = dependencies.audioOutputMatchesProvider
        self.hasOtherExternalDisplayProvider = dependencies.hasOtherExternalDisplayProvider
        let screenLockProvider = dependencies.screenLockStateProvider
        self.screenLockStateProvider = screenLockProvider

        let persistedMode = defaults.string(forKey: AppPreferenceKey.mediaKeyCaptureMode)
            .flatMap(MediaKeyCaptureMode.init(rawValue:))
        var splitPassiveAuthorization: Bool?
        let resolvedMode: MediaKeyCaptureMode
        if let explicitMode = dependencies.captureMode {
            resolvedMode = explicitMode
        } else {
            let passiveCheck = dependencies.passiveAuthorizationProvider
                ?? MediaKeyCaptureMode.defaultPassiveAuthorizationCheck
            resolvedMode = MediaKeyCaptureMode.resolve(
                defaults: defaults,
                environment: dependencies.environment,
                isPassivelyAuthorized: {
                    let authorized = passiveCheck()
                    splitPassiveAuthorization = authorized
                    return authorized
                })
        }
        self.captureMode = resolvedMode

        let statusProvider = dependencies.permissionStatusProvider ?? { tap.permissionStatus }
        self.permissionStatusProvider = statusProvider
        // Limited Access 不创建 CGEventTap，也不在启动时探测事件监听权限。
        if resolvedMode == .limitedAccess {
            self.systemEventTapPermissionGranted = false
        } else if dependencies.captureMode == nil, persistedMode == nil,
                  let splitAuthorization = splitPassiveAuthorization {
            // 首次分流刚依据被动授权进入完整权限模式：初始化阶段不调用主动 tapCreate 探针。
            self.systemEventTapPermissionGranted = splitAuthorization
        } else {
            self.systemEventTapPermissionGranted = statusProvider().isGranted
        }

        self.limitedAccessBackendAvailable = resolvedMode == .limitedAccess
            ? (dependencies.limitedAccessBackend?.isAvailable ?? true)
            : true
        // 启动时即读取当前图形会话锁屏状态，避免锁屏状态下启动应用时误接管。
        self.isScreenLocked = screenLockProvider()

        wireBackends()
    }

    deinit {
        guard !didShutdown else { return }
        didShutdown = true
        fullAccessBackend.stop()
        limitedBackend?.stop()
        audioRouteListener = nil
    }

    // MARK: - 权限与后端切换

    func refreshMediaKeyPermissionStatus(userInitiated: Bool = false) {
        guard captureMode != .limitedAccess else {
            if userInitiated {
                onLog?(.info, "Limited Access 模式无需系统事件监听权限")
            }
            return
        }
        let status = permissionStatusProvider()
        let granted = status.isGranted
        if userInitiated {
            onLog?(.info, LogRedactor.redact(
                status.diagnostic(bundlePath: Bundle.main.bundlePath)))
        }
        if systemEventTapPermissionGranted != granted {
            systemEventTapPermissionGranted = granted
            onLog?(granted ? .info : .warn, granted
                   ? "媒体键接管权限已授权，正在重新注册监听"
                   : "媒体键接管权限已撤销，媒体键接管将失效")
        }
        if granted { applyMediaKeyTap() }
    }

    func requestMediaKeyPermission() {
        MediaKeyTap.requestPermission()
    }

    /// 运行时切换接管模式：立即落盘，先彻底停止旧后端，再激活新后端。
    func setMediaKeyCaptureMode(_ mode: MediaKeyCaptureMode) {
        guard mode != captureMode else { return }
        let previous = captureMode
        stopBackend(for: previous)
        captureMode = mode
        defaults.set(mode.rawValue, forKey: AppPreferenceKey.mediaKeyCaptureMode)
        switch mode {
        case .fullAccess:
            setLimitedAccessBackendAvailable(true)
            setSystemEventTapPermissionGranted(permissionStatusProvider().isGranted)
        case .limitedAccess:
            // Limited Access 不改写系统授权真值，对外由 mediaKeyPermissionGranted 统一返回。
            setLimitedAccessBackendAvailable(limitedBackend?.isAvailable ?? true)
        }
        if isCaptureSuspended {
            if mode == .limitedAccess {
                limitedBackend?.suspendForSystemLock()
                // 保持后端处于 suspended 时先更新计划，解锁后只由 resume 统一 reconcile。
                limitedBackend?.apply(plan: currentCapturePlan())
            }
            onLog?(.info, "媒体键接管模式切换为 \(mode.displayName)（系统锁定中，解锁后生效）")
            return
        }
        applyMediaKeyTap()
        onLog?(.info, "媒体键接管模式切换为 \(mode.displayName)")
    }

    private func stopBackend(for mode: MediaKeyCaptureMode) {
        switch mode {
        case .fullAccess:
            fullAccessBackend.stop()
        case .limitedAccess:
            limitedBackend?.stop()
        }
    }

    func applyMediaKeyTap() {
        guard !isCaptureSuspended else {
            // 锁屏/休眠期间保持卸载状态，仅让 Limited Access 后端记住最新计划，解锁/唤醒后应用。
            if captureMode == .limitedAccess, let limitedBackend {
                limitedBackend.apply(plan: currentCapturePlan())
            }
            return
        }
        switch captureMode {
        case .fullAccess:
            applyFullAccessTap()
        case .limitedAccess:
            applyLimitedAccessCapture()
        }
    }

    private func applyFullAccessTap() {
        let canIntercept = hasCableBrightness || (canControlProvider?() == true
            && isTargetAttachedProvider?() == true)
        var enabledKeys: Set<MediaKeyKind> = []
        if canIntercept {
            let prefs = preferences
            if prefs.brightnessKeysEnabled {
                enabledKeys.insert(.brightnessUp)
                enabledKeys.insert(.brightnessDown)
            }
            if prefs.volumeKeysEnabled {
                enabledKeys.insert(.volumeUp)
                enabledKeys.insert(.volumeDown)
                enabledKeys.insert(.mute)
            }
        }

        fullAccessBackend.apply(plan: MediaKeyCapturePlan(keys: enabledKeys))
        if !enabledKeys.isEmpty {
            let granted = permissionStatusProvider().isGranted
            setSystemEventTapPermissionGranted(granted)
            if !granted {
                onLog?(.error, "媒体键 CGEventTap 启动失败，请检查系统权限")
            }
        }
    }

    private func applyLimitedAccessCapture() {
        if mediaKeyTap.isRunning || !mediaKeyTap.enabledKeys.isEmpty {
            mediaKeyTap.stop()
        }
        let plan = currentCapturePlan()
        // 未注入测试替身且当前无需接管时不创建真实 HID 后端，避免启动/测试阶段触碰 IOHID。
        if limitedBackend == nil && limitedAccessBackendOverride == nil && plan.keys.isEmpty {
            return
        }
        let backend = ensureLimitedBackend()
        backend.apply(plan: plan)
        syncLimitedAccessAvailability()
    }

    private func syncLimitedAccessAvailability() {
        setLimitedAccessBackendAvailable(limitedBackend?.isAvailable ?? true)
    }

    private func setLimitedAccessBackendAvailable(_ available: Bool) {
        if limitedAccessBackendAvailable != available {
            limitedAccessBackendAvailable = available
        }
    }

    private func setSystemEventTapPermissionGranted(_ granted: Bool) {
        if systemEventTapPermissionGranted != granted {
            systemEventTapPermissionGranted = granted
        }
    }

    private func ensureLimitedBackend() -> MediaKeyCaptureBackend {
        if let limitedBackend { return limitedBackend }
        let backend: MediaKeyCaptureBackend
        if let limitedAccessBackendOverride {
            backend = limitedAccessBackendOverride
        } else {
            backend = LimitedAccessHIDBackend(
                defaults: defaults,
                log: { [weak self] level, message in
                    Task { @MainActor [weak self] in
                        self?.onLog?(level, message)
                    }
                })
        }
        backend.onTrigger = { [weak self] kind in
            Task { @MainActor [weak self] in
                await self?.emitTrigger(kind)
            }
        }
        backend.onAvailabilityChanged = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.syncLimitedAccessAvailability()
                self.onLog?(.warn, "Limited Access 媒体键后端可用性发生变化")
            }
        }
        limitedBackend = backend
        return backend
    }

    private func emitTrigger(_ kind: MediaKeyKind) async {
        await onTrigger?(kind)
    }

    // MARK: - 捕获计划与事件拦截

    /// 按当前状态生成 Limited Access 事前捕获计划。
    func currentCapturePlan() -> MediaKeyCapturePlan {
        let prefs = preferences
        let brightnessEnabled = prefs.brightnessKeysEnabled
        let builtinAvailable = brightnessEnabled
            ? (isBuiltinBrightnessAvailableProvider?() ?? false)
            : false
        let syncActive = brightnessEnabled && brightnessSyncActive
        let audioMatches: Bool
        if prefs.volumeKeysEnabled {
            audioMatches = currentAudioOutputMatchesTargetMonitor()
        } else {
            audioMatches = false
        }
        let hasOtherExternal = hasOtherExternalDisplayProvider?() ?? currentHasOtherExternalDisplay()
        return MediaKeyCapturePlan.resolve(MediaKeyCaptureState(
            canControl: hasCableBrightness || canControlProvider?() == true,
            targetAttached: hasCableBrightness || isTargetAttachedProvider?() == true,
            brightnessKeysEnabled: brightnessEnabled,
            volumeKeysEnabled: prefs.volumeKeysEnabled,
            brightnessSyncActive: syncActive,
            targetMode: prefs.brightnessTargetMode,
            builtinAvailable: builtinAvailable,
            hasOtherExternalDisplay: hasOtherExternal,
            audioOutputMatches: audioMatches))
    }

    func shouldInterceptMediaKey(_ kind: MediaKeyKind) -> Bool {
        let prefs = preferences
        let isBrightness = kind.isBrightness
        return MediaKeyInterception.shouldHandle(
            kind: kind,
            canControl: hasCableBrightness || canControlProvider?() == true,
            targetAttached: hasCableBrightness || isTargetAttachedProvider?() != false,
            brightnessKeysEnabled: prefs.brightnessKeysEnabled,
            volumeKeysEnabled: prefs.volumeKeysEnabled,
            brightnessSyncActive: brightnessSyncActive,
            targetMode: prefs.brightnessTargetMode,
            currentScreen: isBrightness ? currentBrightnessScreen() : .externalTarget,
            builtinAvailable: isBrightness
                ? (isBuiltinBrightnessAvailableProvider?() ?? false)
                : false,
            audioOutputMatches: prefs.volumeKeysEnabled && currentAudioOutputMatchesTargetMonitor())
    }

    func currentAudioOutputMatchesTargetMonitor() -> Bool {
        audioOutputMatchesProvider?() ?? isAudioOutputTargetMonitor()
    }

    /// 当前是否存在除目标外接屏之外的其它外接屏。
    private func currentHasOtherExternalDisplay() -> Bool {
        MediaKeyScreenRouting.hasOtherExternalDisplay(
            keywords: autoMatchKeywordsProvider?() ?? [], selectedDisplayID: cableBrightnessDisplay?())
    }

    /// 当前默认音频输出是不是显示器（含 eqMac 之类带后缀的转发设备）。
    private func isAudioOutputTargetMonitor() -> Bool {
        SystemAudioRoute.defaultOutputMatches(keywords: autoMatchKeywordsProvider?() ?? [])
    }

    /// 鼠标所在屏幕相对目标显示器的分类，严格区分内建屏、目标外接屏与其他外接屏。
    func currentBrightnessScreen() -> BrightnessTargetScreen {
        MediaKeyScreenRouting.currentBrightnessScreen(
            keywords: autoMatchKeywordsProvider?() ?? [], selectedDisplayID: cableBrightnessDisplay?())
    }

    /// 监听 CoreAudio 默认输出设备变化并重算捕获计划。
    func startAudioRouteMonitoring() {
        guard audioRouteListener == nil else { return }
        audioRouteListener = SystemAudioRoute.addDefaultOutputListener { [weak self] in
            Task { @MainActor [weak self] in
                self?.applyMediaKeyTap()
            }
        }
    }

    // MARK: - 系统锁定 / 休眠暂停与恢复

    private var activeBackend: MediaKeyCaptureBackend? {
        captureMode == .fullAccess ? fullAccessBackend : limitedBackend
    }

    func suspendMediaKeyCaptureForScreenLock() {
        guard !isScreenLocked else { return }
        let wasSuspended = isCaptureSuspended
        isScreenLocked = true
        if !wasSuspended { activeBackend?.suspendForSystemLock() }
    }

    func suspendMediaKeyCaptureForSystemSleep() {
        guard !isSystemSleeping else { return }
        let wasSuspended = isCaptureSuspended
        isSystemSleeping = true
        if !wasSuspended { activeBackend?.suspendForSystemLock() }
    }

    func resumeMediaKeyCaptureAfterScreenUnlock() {
        guard isScreenLocked else { return }
        isScreenLocked = false
        guard !isCaptureSuspended else { return }
        resumeCaptureBackendsAfterSystemResume()
    }

    func resumeMediaKeyCaptureAfterSystemWake() {
        let wasSleeping = isSystemSleeping
        isSystemSleeping = false
        guard !isCaptureSuspended else { return }
        if wasSleeping {
            resumeCaptureBackendsAfterSystemResume()
        } else {
            applyMediaKeyTap()
        }
    }

    /// 应用激活时以系统会话锁屏状态对账，兜底偶发丢失的解锁通知。
    func reconcileScreenLockState() {
        let locked = screenLockStateProvider()
        if locked && !isScreenLocked {
            suspendMediaKeyCaptureForScreenLock()
        } else if !locked && isScreenLocked {
            resumeMediaKeyCaptureAfterScreenUnlock()
        }
    }

    private func resumeCaptureBackendsAfterSystemResume() {
        activeBackend?.resumeAfterSystemUnlock()
        applyMediaKeyTap()
    }

    func shutdownCaptureBackends() {
        guard !didShutdown else { return }
        didShutdown = true
        fullAccessBackend.stop()
        limitedBackend?.stop()
        audioRouteListener = nil
    }

    // MARK: - 回调接线

    private func wireBackends() {
        fullAccessBackend.onTrigger = { [weak self] kind in
            Task { @MainActor [weak self] in
                await self?.emitTrigger(kind)
            }
        }
        fullAccessBackend.onAvailabilityChanged = { [weak self] in
            Task { @MainActor [weak self] in self?.refreshMediaKeyPermissionStatus() }
        }
        if let tap = fullAccessBackend as? FullAccessEventTapBackend {
            tap.shouldHandle = { [weak self] kind in
                guard let self else { return false }
                return MainActor.assumeIsolated {
                    self.shouldInterceptMediaKey(kind)
                }
            }
        }
    }
}

/// 媒体键相关的屏幕分类与匹配辅助，由捕获层与亮度键路由共享。
enum MediaKeyScreenRouting {
    static func currentBrightnessScreen(keywords: [String], selectedDisplayID: CGDirectDisplayID? = nil) -> BrightnessTargetScreen {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) else {
            return .otherExternal
        }
        let screenID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) } ?? 0
        let isBuiltin = screenID != 0 && CGDisplayIsBuiltin(screenID) != 0
        let targetID = selectedDisplayID ?? DisplayHDRProbe.targetExternalDisplayID(keywords: keywords)
        return brightnessTargetScreen(
            screenDisplayID: screenID,
            isBuiltin: isBuiltin,
            screenName: screen.localizedName,
            targetDisplayID: targetID,
            keywords: keywords)
    }

    static func brightnessTargetScreen(screenDisplayID: CGDirectDisplayID,
                                       isBuiltin: Bool,
                                       screenName: String?,
                                       targetDisplayID: CGDirectDisplayID?,
                                       keywords: [String]) -> BrightnessTargetScreen {
        if isBuiltin { return .builtin }
        if isMouseOnTargetMonitor(
            screenDisplayID: screenDisplayID,
            isBuiltin: false,
            screenName: screenName,
            targetDisplayID: targetDisplayID,
            keywords: keywords) {
            return .externalTarget
        }
        return .otherExternal
    }

    static func isMouseOnTargetMonitor(screenDisplayID: CGDirectDisplayID,
                                       isBuiltin: Bool,
                                       screenName: String?,
                                       targetDisplayID: CGDirectDisplayID?,
                                       keywords: [String]) -> Bool {
        guard !isBuiltin else { return false }
        if let targetDisplayID, targetDisplayID != 0, screenDisplayID != 0 {
            return screenDisplayID == targetDisplayID
        }
        return MonitorAutoMatch.matches(screenName, keywords: keywords)
    }

    static func hasOtherExternalDisplay(keywords: [String], selectedDisplayID: CGDirectDisplayID? = nil) -> Bool {
        let targetID = selectedDisplayID ?? DisplayHDRProbe.targetExternalDisplayID(keywords: keywords)
        let externalIDs: [CGDirectDisplayID] = NSScreen.screens.compactMap { screen in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            let id = CGDirectDisplayID(number.uint32Value)
            return CGDisplayIsBuiltin(id) == 0 ? id : nil
        }
        if let targetID, targetID != 0 {
            return externalIDs.contains { $0 != targetID }
        }
        return externalIDs.count > 1
    }
}
