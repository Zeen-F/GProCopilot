import AppKit
import Combine
import Foundation

/// 负责全局快捷键、硬件媒体亮度/音量键拦截与 HUD/OSD 反馈。
/// 不包含画质/VRR 自动记忆规则。
/// 媒体键捕获生命周期委托给 `MediaKeyCaptureCoordinator`，本类作为 `AppState` 的单一门面。
@MainActor
final class InputCoordinator: ObservableObject {
    // MARK: - 快捷键与媒体键配置

    @Published private(set) var customHotkeys: [ShortcutBinding]
    @Published var mediaBrightnessKeysEnabled: Bool {
        didSet {
            defaults.set(mediaBrightnessKeysEnabled, forKey: AppPreferenceKey.mediaBrightness)
            mediaKeyCapture.applyMediaKeyTap()
        }
    }

    @Published var mediaVolumeKeysEnabled: Bool {
        didSet {
            defaults.set(mediaVolumeKeysEnabled, forKey: AppPreferenceKey.mediaVolume)
            mediaKeyCapture.applyMediaKeyTap()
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
            mediaKeyCapture.applyMediaKeyTap()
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
    var autoMatchKeywordsProvider: (@MainActor () -> [String])? {
        get { mediaKeyCapture.autoMatchKeywordsProvider }
        set { mediaKeyCapture.autoMatchKeywordsProvider = newValue }
    }
    private var lastNonOffLightMode = 0
    var snapshotProvider: (@MainActor () -> MonitorSnapshot)?
    var canControlProvider: (@MainActor () -> Bool)? {
        get { mediaKeyCapture.canControlProvider }
        set { mediaKeyCapture.canControlProvider = newValue }
    }
    /// 目标显示器是否通过线缆挂载到本机；媒体键只在挂载时接管，避免误控其他外接屏。
    var isTargetAttachedProvider: (@MainActor () -> Bool)? {
        get { mediaKeyCapture.isTargetAttachedProvider }
        set { mediaKeyCapture.isTargetAttachedProvider = newValue }
    }
    var isBrightnessSyncActiveProvider: (@MainActor () -> Bool)? {
        get { mediaKeyCapture.isBrightnessSyncActiveProvider }
        set { mediaKeyCapture.isBrightnessSyncActiveProvider = newValue }
    }
    var isBuiltinBrightnessAvailableProvider: (@MainActor () -> Bool)? {
        get { mediaKeyCapture.isBuiltinBrightnessAvailableProvider }
        set { mediaKeyCapture.isBuiltinBrightnessAvailableProvider = newValue }
    }
    var currentBuiltinBrightnessProvider: (@MainActor () -> Double?)?
    var setBuiltinBrightnessProvider: (@MainActor (Double) -> Bool)?
    var onUserBacklightAdjusted: ((Int) -> Void)?
    /// 当前系统默认音频输出是否匹配目标显示器；未注入时实时查询 CoreAudio。
    var audioOutputMatchesProvider: (@MainActor () -> Bool)? {
        get { mediaKeyCapture.audioOutputMatchesProvider }
        set { mediaKeyCapture.audioOutputMatchesProvider = newValue }
    }
    /// 除目标外接屏外是否还有其它外接屏；未注入时按当前 NSScreen 实时计算。
    var hasOtherExternalDisplayProvider: (@MainActor () -> Bool)? {
        get { mediaKeyCapture.hasOtherExternalDisplayProvider }
        set { mediaKeyCapture.hasOtherExternalDisplayProvider = newValue }
    }

    var cableBrightnessDisplay: (@MainActor () -> CGDirectDisplayID?)? {
        get { mediaKeyCapture.cableBrightnessDisplay }
        set { mediaKeyCapture.cableBrightnessDisplay = newValue }
    }
    var adjustCable: ((CableParameter, Int, Bool) -> Void)?
    @Published private(set) var unavailableCableKeys: [String] = []
    @Published var cableKeysEnabled: Bool {
        didSet {
            defaults.set(cableKeysEnabled, forKey: AppPreferenceKey.cableKeys)
            syncShortcuts()
        }
    }
    private var activeCableParameters = Set<CableParameter>()

    func setCableParameters(_ keys: Set<CableParameter>) {
        guard activeCableParameters != keys else { return }
        let brightnessChanged = activeCableParameters.contains(.brightness) != keys.contains(.brightness)
        activeCableParameters = keys
        syncShortcuts()
        if brightnessChanged && mediaBrightnessKeysEnabled { applyMediaKeyTap() }
    }

    private func syncShortcuts() {
        let keys = CableKey.all.filter { cableKeysEnabled && activeCableParameters.contains($0.parameter) }
        unavailableCableKeys = shortcutRegistrar.sync(customHotkeys, cable: keys)
    }

    private let pipeline: ControlPipeline
    private let defaults: UserDefaults
    private let shortcutRegistrar: GlobalShortcutRegistrar
    let mediaKeyCapture: MediaKeyCaptureCoordinator
    private var cancellables = Set<AnyCancellable>()

    // MARK: - 媒体键捕获门面转发

    var mediaKeyTap: MediaKeyTap { mediaKeyCapture.mediaKeyTap }
    var captureMode: MediaKeyCaptureMode { mediaKeyCapture.captureMode }
    var mediaKeyPermissionGranted: Bool { mediaKeyCapture.mediaKeyPermissionGranted }
    var isCaptureSuspended: Bool { mediaKeyCapture.isCaptureSuspended }

    init(pipeline: ControlPipeline,
         defaults: UserDefaults = .standard,
         captureDependencies: MediaKeyCaptureDependencies = .live) {
        self.pipeline = pipeline
        self.defaults = defaults
        self.shortcutRegistrar = GlobalShortcutRegistrar()
        self.mediaKeyCapture = MediaKeyCaptureCoordinator(
            defaults: defaults,
            dependencies: captureDependencies)
        self.customHotkeys = Self.loadJSON(
            [ShortcutBinding].self, key: AppPreferenceKey.shortcuts, from: defaults) ?? []
        self.cableKeysEnabled = defaults.object(forKey: AppPreferenceKey.cableKeys) as? Bool ?? true
        self.mediaBrightnessKeysEnabled = defaults.bool(forKey: AppPreferenceKey.mediaBrightness)
        self.mediaVolumeKeysEnabled = defaults.bool(forKey: AppPreferenceKey.mediaVolume)
        self.mediaBrightnessStep = Self.normalizedStep(
            defaults.integer(forKey: AppPreferenceKey.mediaBrightnessStep))
        self.mediaVolumeStep = Self.normalizedStep(
            defaults.integer(forKey: AppPreferenceKey.mediaVolumeStep))
        self.mediaBrightnessTargetMode = BrightnessKeyTargetMode(
            rawValue: defaults.string(forKey: AppPreferenceKey.mediaBrightnessTargetMode) ?? "")
            ?? .followMouse

        mediaKeyCapture.preferencesProvider = { [weak self] in
            guard let self else {
                return MediaKeyCapturePreferences(
                    brightnessKeysEnabled: false,
                    volumeKeysEnabled: false,
                    brightnessTargetMode: .followMouse)
            }
            return MediaKeyCapturePreferences(
                brightnessKeysEnabled: mediaBrightnessKeysEnabled,
                volumeKeysEnabled: mediaVolumeKeysEnabled,
                brightnessTargetMode: mediaBrightnessTargetMode)
        }
        mediaKeyCapture.onLog = { [weak self] level, message in
            self?.onLog?(level, message)
        }
        mediaKeyCapture.onTrigger = { [weak self] kind in
            await self?.handleMediaKeyTrigger(kind)
        }
        mediaKeyCapture.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        .store(in: &cancellables)
        wireInputHandlers()
    }

    deinit {
        cancellables.removeAll()
        shortcutRegistrar.stop()
    }

    // MARK: - 权限与注册

    /// 是否至少开启了一项需要 `CGEventTap` 接管的媒体键功能。
    var requiresMediaKeyPermission: Bool { mediaKeyCapture.requiresMediaKeyPermission }

    /// 仅完整权限模式且已开启媒体键接管但缺少权限时展示权限横幅。
    var shouldShowMediaKeyPermissionBanner: Bool {
        mediaKeyCapture.shouldShowMediaKeyPermissionBanner
    }

    /// 免权限后端底层不可用时引导用户切回完整权限模式。
    var shouldShowLimitedAccessBackendWarning: Bool {
        mediaKeyCapture.shouldShowLimitedAccessBackendWarning
    }

    /// 供诊断日志记录的当前激活后端状态；只读，不触发权限探测。
    var mediaKeyBackendDiagnosticStatus: String {
        mediaKeyCapture.mediaKeyBackendDiagnosticStatus
    }

    /// 只读完整权限快照，供环境诊断采集；不会触发系统授权弹窗。
    var mediaKeyPermissionStatus: MediaKeyPermissionStatus {
        mediaKeyCapture.mediaKeyPermissionStatus
    }

    func refreshMediaKeyPermissionStatus(userInitiated: Bool = false) {
        mediaKeyCapture.refreshMediaKeyPermissionStatus(userInitiated: userInitiated)
    }

    func requestMediaKeyPermission() {
        mediaKeyCapture.requestMediaKeyPermission()
    }

    /// 运行时切换接管模式：立即落盘，先彻底停止旧后端，再激活新后端。
    func setMediaKeyCaptureMode(_ mode: MediaKeyCaptureMode) {
        mediaKeyCapture.setMediaKeyCaptureMode(mode)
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
        syncShortcuts()
    }

    func applyHotkeys() {
        syncShortcuts()
        mediaKeyCapture.applyMediaKeyTap()
    }

    func applyMediaKeyTap() {
        mediaKeyCapture.applyMediaKeyTap()
    }

    /// 按当前状态生成 Limited Access 事前捕获计划。
    func currentCapturePlan() -> MediaKeyCapturePlan {
        mediaKeyCapture.currentCapturePlan()
    }

    /// 监听 CoreAudio 默认输出设备变化并重算捕获计划。
    func startAudioRouteMonitoring() {
        mediaKeyCapture.startAudioRouteMonitoring()
    }

    // MARK: - 系统锁定 / 休眠暂停与恢复

    func suspendMediaKeyCaptureForScreenLock() {
        mediaKeyCapture.suspendMediaKeyCaptureForScreenLock()
    }

    func suspendMediaKeyCaptureForSystemSleep() {
        mediaKeyCapture.suspendMediaKeyCaptureForSystemSleep()
    }

    func resumeMediaKeyCaptureAfterScreenUnlock() {
        mediaKeyCapture.resumeMediaKeyCaptureAfterScreenUnlock()
    }

    func resumeMediaKeyCaptureAfterSystemWake() {
        mediaKeyCapture.resumeMediaKeyCaptureAfterSystemWake()
    }

    /// 应用激活时以系统会话锁屏状态对账，兜底偶发丢失的解锁通知。
    func reconcileScreenLockState() {
        mediaKeyCapture.reconcileScreenLockState()
    }

    func shutdownCaptureBackends() {
        mediaKeyCapture.shutdownCaptureBackends()
    }

    private func wireInputHandlers() {
        shortcutRegistrar.onTrigger = { [weak self] bindingID in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let key = CableKey.all.first(where: { $0.id == bindingID }) {
                    guard self.cableKeysEnabled, self.activeCableParameters.contains(key.parameter) else { return }
                    self.adjustCable?(key.parameter, key.direction, false)
                    return
                }
                guard let binding = self.customHotkeys.first(where: { $0.id == bindingID }) else { return }
                await self.triggerCustomHotkey(binding.action)
            }
        }
    }

    func shouldInterceptMediaKey(_ kind: MediaKeyKind) -> Bool {
        mediaKeyCapture.shouldInterceptMediaKey(kind)
    }

    static func brightnessTargetScreen(screenDisplayID: CGDirectDisplayID,
                                       isBuiltin: Bool,
                                       screenName: String?,
                                       targetDisplayID: CGDirectDisplayID?,
                                       keywords: [String]) -> BrightnessTargetScreen {
        MediaKeyScreenRouting.brightnessTargetScreen(
            screenDisplayID: screenDisplayID,
            isBuiltin: isBuiltin,
            screenName: screenName,
            targetDisplayID: targetDisplayID,
            keywords: keywords)
    }

    static func isMouseOnTargetMonitor(screenDisplayID: CGDirectDisplayID,
                                       isBuiltin: Bool,
                                       screenName: String?,
                                       targetDisplayID: CGDirectDisplayID?,
                                       keywords: [String]) -> Bool {
        MediaKeyScreenRouting.isMouseOnTargetMonitor(
            screenDisplayID: screenDisplayID,
            isBuiltin: isBuiltin,
            screenName: screenName,
            targetDisplayID: targetDisplayID,
            keywords: keywords)
    }

    // MARK: - 媒体键与快捷键触发分发

    func handleMediaKeyTrigger(_ kind: MediaKeyKind) async {
        if cableBrightnessDisplay?() != nil {
            guard kind.isBrightness else { return }
            handleBrightnessMediaKey(direction: kind == .brightnessUp ? 1 : -1, snapshot: .empty)
            return
        }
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
            syncEnabled: mediaKeyCapture.brightnessSyncActive,
            focusAllowed: mediaBrightnessKeysEnabled,
            targetMode: mediaBrightnessTargetMode,
            currentScreen: mediaKeyCapture.currentBrightnessScreen(),
            builtinAvailable: isBuiltinBrightnessAvailableProvider?() ?? false)
        switch target {
        case .externalTarget:
            if cableBrightnessDisplay?() != nil {
                adjustCable?(.brightness, direction, true)
            } else {
                adjustBacklightByMediaKey(direction: direction, current: snapshot.backlight ?? 50)
            }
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
        if !next && currentVolume == 0 {
            // 当前音量为 0 时取消静音：Agent 会短轮询恢复真实音量后再返回首包，
            // 不在按键瞬间弹 0%，确认快照到达后只弹出一次最终音量。
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.pipeline.setMuted(false)
                } catch {
                    self.onLog?(.error, "输入写入失败 \(error.localizedDescription)")
                    return
                }
                let snapshot = await self.pipeline.snapshot
                guard snapshot.muted == false else { return }
                let volume = snapshot.volume ?? 0
                self.showLevelHUD(MediaKeyLevels.volumeSymbol(value: volume, muted: false), "静音",
                                  MediaKeyLevels.fraction(volume), "\(volume)%")
            }
            return
        }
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
