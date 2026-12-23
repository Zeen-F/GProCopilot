import AppKit
import Foundation

/// 负责全局快捷键、硬件媒体亮度/音量键拦截与 HUD/OSD 反馈。
/// 不包含画质/VRR 自动记忆规则。
@MainActor
final class InputCoordinator: ObservableObject {
    // MARK: - 快捷键与媒体键配置

    @Published private(set) var customHotkeys: [ShortcutBinding]
    @Published var mediaKeyPermissionGranted: Bool
    @Published var mediaBrightnessKeysEnabled: Bool {
        didSet {
            defaults.set(mediaBrightnessKeysEnabled, forKey: AppPreferenceKey.mediaBrightness)
            applyMediaKeyTap()
        }
    }

    @Published var mediaVolumeKeysEnabled: Bool {
        didSet {
            defaults.set(mediaVolumeKeysEnabled, forKey: AppPreferenceKey.mediaVolume)
            applyMediaKeyTap()
        }
    }

    /// 自定义媒体键步长：`0` 表示系统默认 16 档，`1...100` 为百分比步长。
    @Published var mediaBrightnessStep: Int {
        didSet {
            let normalized = Self.normalizedStep(mediaBrightnessStep)
            if normalized != mediaBrightnessStep { mediaBrightnessStep = normalized }
            defaults.set(normalized, forKey: AppPreferenceKey.mediaBrightnessStep)
        }
    }

    @Published var mediaVolumeStep: Int {
        didSet {
            let normalized = Self.normalizedStep(mediaVolumeStep)
            if normalized != mediaVolumeStep { mediaVolumeStep = normalized }
            defaults.set(normalized, forKey: AppPreferenceKey.mediaVolumeStep)
        }
    }

    @Published var mediaBrightnessTargetMode: BrightnessKeyTargetMode {
        didSet {
            defaults.set(mediaBrightnessTargetMode.rawValue,
                         forKey: AppPreferenceKey.mediaBrightnessTargetMode)
            applyMediaKeyTap()
        }
    }

    var onLog: ((LogLevel, String) -> Void)?
    var showHUD: (String, String, String) -> Void = {
        TopCapsuleHUD.shared.showStatus(symbol: $0, title: $1, value: $2)
    }
    var showLevelHUD: (String, String, Double, String) -> Void = {
        TopCapsuleHUD.shared.showLevel(symbol: $0, title: $1, fraction: $2, valueText: $3)
    }
    /// 自动匹配关键字（EDID 产品名 + 已识别机型名 + 注册表产品名）。
    /// 为空表示不做设备过滤，只保留连接/挂载判断。
    var autoMatchKeywordsProvider: (@MainActor () -> [String])?
    private var lastNonOffLightMode = 0
    var snapshotProvider: (@MainActor () -> MonitorSnapshot)?
    var canControlProvider: (@MainActor () -> Bool)?
    /// 目标显示器是否通过线缆挂载到本机；媒体键只在挂载时接管，避免误控其他外接屏。
    var isTargetAttachedProvider: (@MainActor () -> Bool)?
    var isBrightnessSyncActiveProvider: (@MainActor () -> Bool)?
    var isBuiltinBrightnessAvailableProvider: (@MainActor () -> Bool)?
    var currentBuiltinBrightnessProvider: (@MainActor () -> Double?)?
    var setBuiltinBrightnessProvider: (@MainActor (Double) -> Bool)?
    var onUserBacklightAdjusted: ((Int) -> Void)?
    /// 当前系统默认音频输出是否匹配目标显示器；未注入时实时查询 CoreAudio。
    var audioOutputMatchesProvider: (@MainActor () -> Bool)?
    /// 除目标外接屏外是否还有其它外接屏；未注入时按当前 NSScreen 实时计算。
    var hasOtherExternalDisplayProvider: (@MainActor () -> Bool)?

    private let pipeline: ControlPipeline
    private let defaults: UserDefaults
    private let shortcutRegistrar: GlobalShortcutRegistrar
    let mediaKeyTap: MediaKeyTap
    @Published private(set) var captureMode: MediaKeyCaptureMode
    @Published private(set) var limitedAccessBackendAvailable = true
    private let limitedAccessBackendOverride: MediaKeyCaptureBackend?
    private let fullAccessBackendOverride: MediaKeyCaptureBackend?
    private var limitedBackend: MediaKeyCaptureBackend?
    private var audioRouteListener: AnyObject?
    private var isScreenLocked = false
    private var isSystemSleeping = false
    private let permissionStatusProvider: () -> MediaKeyPermissionStatus
    private let screenLockStateProvider: () -> Bool

    init(pipeline: ControlPipeline, defaults: UserDefaults = .standard,
         permissionStatusProvider: (() -> MediaKeyPermissionStatus)? = nil,
         captureMode: MediaKeyCaptureMode? = nil,
         environment: [String: String] = ProcessInfo.processInfo.environment,
         passiveAuthorizationProvider: (() -> Bool)? = nil,
         limitedAccessBackend: MediaKeyCaptureBackend? = nil,
         fullAccessBackend: MediaKeyCaptureBackend? = nil,
         audioOutputMatchesProvider: (@MainActor () -> Bool)? = nil,
         hasOtherExternalDisplayProvider: (@MainActor () -> Bool)? = nil,
         screenLockStateProvider: @escaping () -> Bool = ScreenLockProbe.isScreenLocked) {
        self.pipeline = pipeline
        self.defaults = defaults
        let registrar = GlobalShortcutRegistrar()
        let tap = MediaKeyTap()
        self.shortcutRegistrar = registrar
        self.mediaKeyTap = tap
        let persistedMode = defaults.string(forKey: AppPreferenceKey.mediaKeyCaptureMode)
            .flatMap(MediaKeyCaptureMode.init(rawValue:))
        var splitPassiveAuthorization: Bool?
        let resolvedMode: MediaKeyCaptureMode
        if let explicitMode = captureMode {
            resolvedMode = explicitMode
        } else {
            let passiveCheck = passiveAuthorizationProvider
                ?? MediaKeyCaptureMode.defaultPassiveAuthorizationCheck
            resolvedMode = MediaKeyCaptureMode.resolve(
                defaults: defaults,
                environment: environment,
                isPassivelyAuthorized: {
                    let authorized = passiveCheck()
                    splitPassiveAuthorization = authorized
                    return authorized
                })
        }
        self.captureMode = resolvedMode
        self.limitedAccessBackendOverride = limitedAccessBackend
        self.fullAccessBackendOverride = fullAccessBackend
        self.audioOutputMatchesProvider = audioOutputMatchesProvider
        self.hasOtherExternalDisplayProvider = hasOtherExternalDisplayProvider
        self.screenLockStateProvider = screenLockStateProvider
        let statusProvider = permissionStatusProvider ?? { tap.permissionStatus }
        self.permissionStatusProvider = statusProvider
        // Limited Access 不创建 CGEventTap，也不在启动时探测事件监听权限。
        if resolvedMode == .limitedAccess {
            self.mediaKeyPermissionGranted = true
        } else if captureMode == nil, persistedMode == nil,
                  let splitAuthorization = splitPassiveAuthorization {
            // 首次分流刚依据被动授权进入完整权限模式：初始化阶段不调用主动 tapCreate 探针。
            self.mediaKeyPermissionGranted = splitAuthorization
        } else {
            self.mediaKeyPermissionGranted = statusProvider().isGranted
        }
        self.customHotkeys = Self.loadJSON([ShortcutBinding].self, key: AppPreferenceKey.shortcuts, from: defaults) ?? []
        self.mediaBrightnessKeysEnabled = defaults.bool(forKey: AppPreferenceKey.mediaBrightness)
        self.mediaVolumeKeysEnabled = defaults.bool(forKey: AppPreferenceKey.mediaVolume)
        self.mediaBrightnessStep = Self.normalizedStep(
            defaults.integer(forKey: AppPreferenceKey.mediaBrightnessStep))
        self.mediaVolumeStep = Self.normalizedStep(
            defaults.integer(forKey: AppPreferenceKey.mediaVolumeStep))
        self.mediaBrightnessTargetMode = BrightnessKeyTargetMode(
            rawValue: defaults.string(forKey: AppPreferenceKey.mediaBrightnessTargetMode) ?? "")
            ?? .followMouse
        self.limitedAccessBackendAvailable = resolvedMode == .limitedAccess
            ? (limitedAccessBackend?.isAvailable ?? true)
            : true
        // 启动时即读取当前图形会话锁屏状态，避免锁屏状态下启动应用时误接管。
        self.isScreenLocked = screenLockStateProvider()

        wireInputHandlers()
    }

    deinit {
        shortcutRegistrar.stop()
        mediaKeyTap.stop()
        fullAccessBackendOverride?.stop()
        limitedBackend?.stop()
    }

    // MARK: - 权限与注册

    /// 是否至少开启了一项需要 `CGEventTap` 接管的媒体键功能。
    var requiresMediaKeyPermission: Bool {
        captureMode == .fullAccess
            && (mediaBrightnessKeysEnabled || mediaVolumeKeysEnabled)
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

    func refreshMediaKeyPermissionStatus(userInitiated: Bool = false) {
        guard captureMode != .limitedAccess else {
            if !mediaKeyPermissionGranted {
                mediaKeyPermissionGranted = true
            }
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
        let changed = mediaKeyPermissionGranted != granted
        if changed {
            mediaKeyPermissionGranted = granted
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
            limitedAccessBackendAvailable = true
            mediaKeyPermissionGranted = permissionStatusProvider().isGranted
        case .limitedAccess:
            mediaKeyPermissionGranted = true
            limitedAccessBackendAvailable = limitedBackend?.isAvailable ?? true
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

    func addCustomHotkey(_ binding: ShortcutBinding = ShortcutBinding(action: .localDimmingToggle)) throws {
        guard !customHotkeys.contains(where: { $0.id == binding.id }) else { throw ShortcutValidationError("快捷键已存在") }
        try validateBinding(binding)
        customHotkeys.append(binding)
        persistHotkeys()
    }

    func updateCustomHotkey(_ binding: ShortcutBinding) throws {
        guard let index = customHotkeys.firstIndex(where: { $0.id == binding.id }) else { return }
        try validateBinding(binding)
        customHotkeys[index] = binding
        persistHotkeys()
    }

    func recordCustomHotkey(id: UUID, modifier: String, key: String) throws {
        guard var binding = customHotkeys.first(where: { $0.id == id }) else { return }
        binding.modifier = modifier
        binding.key = key
        try updateCustomHotkey(binding)
    }

    func removeCustomHotkey(id: UUID) {
        customHotkeys.removeAll { $0.id == id }
        persistHotkeys()
    }

    private func validateBinding(_ binding: ShortcutBinding) throws {
        if binding.key == "无" { return }
        guard binding.isEnabled else { throw ShortcutValidationError("普通按键需要修饰键，或使用单键 F1–F12") }
        if customHotkeys.contains(where: {
            $0.id != binding.id && KeyCodeCatalog.conflicts($0, binding)
        }) { throw ShortcutValidationError("该组合已被另一条快捷键占用") }
    }

    private func persistHotkeys() {
        if let data = try? JSONEncoder().encode(customHotkeys) { defaults.set(data, forKey: AppPreferenceKey.shortcuts) }
        shortcutRegistrar.sync(customHotkeys)
    }

    func applyHotkeys() {
        shortcutRegistrar.sync(customHotkeys)
        applyMediaKeyTap()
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
        let canIntercept = (canControlProvider?() ?? false)
            && (isTargetAttachedProvider?() ?? false)
        var enabledKeys: Set<MediaKeyKind> = []
        if canIntercept {
            if mediaBrightnessKeysEnabled {
                enabledKeys.insert(.brightnessUp)
                enabledKeys.insert(.brightnessDown)
            }
            if mediaVolumeKeysEnabled {
                enabledKeys.insert(.volumeUp)
                enabledKeys.insert(.volumeDown)
                enabledKeys.insert(.mute)
            }
        }

        if let fullAccessBackendOverride {
            fullAccessBackendOverride.apply(plan: MediaKeyCapturePlan(keys: enabledKeys))
            if !enabledKeys.isEmpty {
                let granted = permissionStatusProvider().isGranted
                mediaKeyPermissionGranted = granted
                if !granted {
                    onLog?(.error, "媒体键 CGEventTap 启动失败，请检查系统权限")
                }
            }
            return
        }

        if !mediaKeyTap.configure(enabledKeys: enabledKeys) {
            mediaKeyPermissionGranted = false
            onLog?(.error, "媒体键 CGEventTap 启动失败，请检查系统权限")
        } else if !enabledKeys.isEmpty {
            mediaKeyPermissionGranted = true
        }
    }

    private func applyLimitedAccessCapture() {
        if mediaKeyTap.isRunning || !mediaKeyTap.enabledKeys.isEmpty {
            mediaKeyTap.configure(enabledKeys: [])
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
        let available = limitedBackend?.isAvailable ?? true
        if limitedAccessBackendAvailable != available {
            limitedAccessBackendAvailable = available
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
                await self?.handleMediaKeyTrigger(kind)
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

    /// 按当前状态生成 Limited Access 事前捕获计划。
    func currentCapturePlan() -> MediaKeyCapturePlan {
        let brightnessEnabled = mediaBrightnessKeysEnabled
        let builtinAvailable = brightnessEnabled
            ? (isBuiltinBrightnessAvailableProvider?() ?? false)
            : false
        let syncActive = brightnessEnabled
            ? (isBrightnessSyncActiveProvider?() ?? false)
            : false
        let audioMatches: Bool
        if mediaVolumeKeysEnabled {
            audioMatches = currentAudioOutputMatchesTargetMonitor()
        } else {
            audioMatches = false
        }
        let hasOtherExternal = hasOtherExternalDisplayProvider?() ?? currentHasOtherExternalDisplay()
        return MediaKeyCapturePlan.resolve(MediaKeyCaptureState(
            canControl: canControlProvider?() ?? false,
            targetAttached: isTargetAttachedProvider?() ?? false,
            brightnessKeysEnabled: brightnessEnabled,
            volumeKeysEnabled: mediaVolumeKeysEnabled,
            brightnessSyncActive: syncActive,
            targetMode: mediaBrightnessTargetMode,
            builtinAvailable: builtinAvailable,
            hasOtherExternalDisplay: hasOtherExternal,
            audioOutputMatches: audioMatches))
    }

    /// 当前是否存在除目标外接屏之外的其它外接屏。
    private func currentHasOtherExternalDisplay() -> Bool {
        let keywords = autoMatchKeywordsProvider?() ?? []
        let targetID = DisplayHDRProbe.targetExternalDisplayID(keywords: keywords)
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

    var isCaptureSuspended: Bool { isScreenLocked || isSystemSleeping }

    private var fullAccessBackend: MediaKeyCaptureBackend {
        fullAccessBackendOverride ?? mediaKeyTap
    }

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
        if let fullAccessBackendOverride {
            fullAccessBackendOverride.stop()
        } else {
            mediaKeyTap.stop()
        }
        limitedBackend?.stop()
    }

    private func wireInputHandlers() {
        shortcutRegistrar.onTrigger = { [weak self] bindingID in
            Task { @MainActor [weak self] in
                guard let self,
                      let binding = self.customHotkeys.first(where: { $0.id == bindingID }) else { return }
                await self.triggerCustomHotkey(binding.action)
            }
        }
        mediaKeyTap.onAvailabilityChanged = { [weak self] in
            Task { @MainActor [weak self] in self?.refreshMediaKeyPermissionStatus() }
        }
        mediaKeyTap.shouldHandle = { [weak self] kind in
            guard let self else { return false }
            return MainActor.assumeIsolated {
                self.shouldInterceptMediaKey(kind)
            }
        }
        mediaKeyTap.onTrigger = { [weak self] kind in
            Task { @MainActor [weak self] in
                await self?.handleMediaKeyTrigger(kind)
            }
        }
    }

    func shouldInterceptMediaKey(_ kind: MediaKeyKind) -> Bool {
        let isBrightness = kind.isBrightness
        return MediaKeyInterception.shouldHandle(
            kind: kind,
            canControl: canControlProvider?() ?? false,
            targetAttached: isTargetAttachedProvider?() ?? true,
            brightnessKeysEnabled: mediaBrightnessKeysEnabled,
            volumeKeysEnabled: mediaVolumeKeysEnabled,
            brightnessSyncActive: isBrightnessSyncActiveProvider?() ?? false,
            targetMode: mediaBrightnessTargetMode,
            currentScreen: isBrightness ? currentBrightnessScreen() : .externalTarget,
            builtinAvailable: isBrightness
                ? (isBuiltinBrightnessAvailableProvider?() ?? false)
                : false,
            audioOutputMatches: currentAudioOutputMatchesTargetMonitor())
    }

    private func currentAudioOutputMatchesTargetMonitor() -> Bool {
        audioOutputMatchesProvider?() ?? isAudioOutputTargetMonitor()
    }

    /// 鼠标所在屏幕相对目标显示器的分类，严格区分内建屏、目标外接屏与其他外接屏。
    private func currentBrightnessScreen() -> BrightnessTargetScreen {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) else {
            return .otherExternal
        }
        let keywords = autoMatchKeywordsProvider?() ?? []
        let screenID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) } ?? 0
        let isBuiltin = screenID != 0 && CGDisplayIsBuiltin(screenID) != 0
        let targetID = DisplayHDRProbe.targetExternalDisplayID(keywords: keywords)
        return Self.brightnessTargetScreen(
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

    /// 当前默认音频输出是不是显示器（含 eqMac 之类带后缀的转发设备）。
    private func isAudioOutputTargetMonitor() -> Bool {
        SystemAudioRoute.defaultOutputMatches(keywords: autoMatchKeywordsProvider?() ?? [])
    }

    // MARK: - 媒体键与快捷键触发分发

    func handleMediaKeyTrigger(_ kind: MediaKeyKind) async {
        guard canControlProvider?() ?? false else {
            onLog?(.warn, "显示器未连接或未接入本机，忽略媒体键")
            return
        }
        let snap = snapshotProvider?() ?? .empty

        switch kind {
        case .brightnessUp:
            handleBrightnessMediaKey(direction: 1, snapshot: snap)
        case .brightnessDown:
            handleBrightnessMediaKey(direction: -1, snapshot: snap)
        case .volumeUp:
            adjustVolumeByMediaKey(direction: 1, current: snap.volume ?? 50)
        case .volumeDown:
            adjustVolumeByMediaKey(direction: -1, current: snap.volume ?? 50)
        case .mute:
            toggleMuteByMediaKey(currentMuted: snap.muted ?? false, currentVolume: snap.volume ?? 50)
        }
    }

    private func handleBrightnessMediaKey(direction: Int, snapshot: MonitorSnapshot) {
        let target = BrightnessKeyRouting.target(
            syncEnabled: isBrightnessSyncActiveProvider?() ?? false,
            focusAllowed: mediaBrightnessKeysEnabled,
            targetMode: mediaBrightnessTargetMode,
            currentScreen: currentBrightnessScreen(),
            builtinAvailable: isBuiltinBrightnessAvailableProvider?() ?? false)
        switch target {
        case .externalTarget:
            adjustBacklightByMediaKey(direction: direction, current: snapshot.backlight ?? 50)
        case .builtin:
            adjustBuiltinBrightnessByMediaKey(direction: direction)
        case .otherExternal, .none:
            break
        }
    }

    func observeConfirmedLightMode(_ mode: Int?) {
        if let mode, (0...3).contains(mode) { lastNonOffLightMode = mode }
    }

    func triggerCustomHotkey(_ action: ShortcutAction) async {
        guard canControlProvider?() ?? false else {
            onLog?(.warn, "显示器未连接或未接入本机，忽略快捷键")
            return
        }
        let snap = snapshotProvider?() ?? .empty
        observeConfirmedLightMode(await pipeline.confirmedLightMode)
        do {
            switch action {
            case .localDimmingToggle, .localDimmingCycle:
                let current = min(max(snap.localDimming ?? 0, 0), 3)
                let next = action == .localDimmingToggle ? (current == 0 ? 3 : 0) : (current + 1) % 4
                try await pipeline.setLocalDimming(next)
                showHUD("square.stack.3d.up", "精密控光", ["关", "低", "中", "高"][next])
            case .ambientLightToggle, .ambientLightCycle:
                let current = snap.lightMode ?? 4
                let next = action == .ambientLightToggle ? (current == 4 ? lastNonOffLightMode : 4) : (current + 1) % 5
                try await pipeline.setLightMode(next)
                if next != 4 { lastNonOffLightMode = next }
                showHUD("lightbulb.fill", "氛围灯", ControlOptionCatalog.AmbientLight.modeLabel(for: next))
            }
        } catch { onLog?(.error, "快捷键写入失败 \(error.localizedDescription)") }
    }

    private func performWrite(_ work: @escaping () async throws -> Void) {
        Task {
            do { try await work() }
            catch { onLog?(.error, "输入写入失败 \(error.localizedDescription)") }
        }
    }

    /// 背光：16 档刻度，最低 1%，不会卡在 0。
    private func adjustBacklightByMediaKey(direction: Int, current: Int) {
        let target = MediaKeyLevels.target(current: current, direction: direction, range: 1...100,
                                           customStep: mediaBrightnessStep)
        showLevelHUD(MediaKeyLevels.backlightSymbol(isBuiltin: false), "背光",
                     MediaKeyLevels.fraction(target), "\(target)%")
        onUserBacklightAdjusted?(target)
        performWrite { [self] in
            try await pipeline.setBacklight(target, rampDurationMs: 220, debounceMs: 40, userInitiated: true)
        }
    }

    /// 内建屏背光：同样按 1...100 步进，写入归一化值且不触发外接背光校准。
    private func adjustBuiltinBrightnessByMediaKey(direction: Int) {
        guard let current = currentBuiltinBrightnessProvider?() else { return }
        let target = MediaKeyLevels.builtinTarget(currentNormalized: current,
                                                  direction: direction,
                                                  customStep: mediaBrightnessStep)
        let normalized = MediaKeyLevels.builtinNormalized(forPercent: target)
        guard setBuiltinBrightnessProvider?(normalized) == true else { return }
        showLevelHUD(MediaKeyLevels.backlightSymbol(isBuiltin: true), "内建屏幕亮度",
                     MediaKeyLevels.fraction(target), "\(target)%")
    }

    /// 音量：16 档刻度，0% 与 100% 各占一格端点。
    private func adjustVolumeByMediaKey(direction: Int, current: Int) {
        let target = MediaKeyLevels.target(current: current, direction: direction, range: 0...100,
                                           customStep: mediaVolumeStep)
        showLevelHUD(MediaKeyLevels.volumeSymbol(value: target, muted: false), "音量",
                     MediaKeyLevels.fraction(target), "\(target)%")
        performWrite { [self] in try await pipeline.setVolume(target, debounceMs: 40) }
    }

    private func toggleMuteByMediaKey(currentMuted: Bool, currentVolume: Int) {
        let next = !currentMuted
        showLevelHUD(MediaKeyLevels.volumeSymbol(value: currentVolume, muted: next), "静音",
                     next ? 0 : MediaKeyLevels.fraction(currentVolume),
                     next ? "静音" : "\(currentVolume)%")
        performWrite { [self] in
            try await pipeline.setMuted(next)
            guard !next else { return }
            // 显示器固件/Android AudioManager 可能在取消静音后才异步恢复音量，
            // 确认后的真实音量与按键瞬间展示值不同时补刷一次 HUD。
            let snapshot = await pipeline.snapshot
            guard snapshot.muted == false, let volume = snapshot.volume,
                  volume != currentVolume else { return }
            showLevelHUD(MediaKeyLevels.volumeSymbol(value: volume, muted: false), "静音",
                         MediaKeyLevels.fraction(volume), "\(volume)%")
        }
    }

    private static func normalizedStep(_ value: Int) -> Int {
        min(max(value, 0), 100)
    }

    private static func loadJSON<T: Decodable>(_ type: T.Type, key: String, from defaults: UserDefaults) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
