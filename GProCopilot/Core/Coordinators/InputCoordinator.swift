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

    var onLog: ((LogLevel, String) -> Void)?
    var showHUD: (String, String) -> Void = { TopCapsuleHUD.shared.showStatus(title: $0, value: $1) }
    /// 自动匹配关键字（EDID 产品名 + 已识别机型名 + 注册表产品名）。
    /// 为空表示不做设备过滤，只保留连接/挂载判断。
    var autoMatchKeywordsProvider: (@MainActor () -> [String])?
    private var lastNonOffLightMode = 0
    var snapshotProvider: (@MainActor () -> MonitorSnapshot)?
    var canControlProvider: (@MainActor () -> Bool)?
    /// 目标显示器是否通过线缆挂载到本机；媒体键只在挂载时接管，避免误控其他外接屏。
    var isTargetAttachedProvider: (@MainActor () -> Bool)?
    var isBrightnessSyncActiveProvider: (@MainActor () -> Bool)?
    var onUserBacklightAdjusted: ((Int) -> Void)?
    var cableBrightnessDisplay: (() -> CGDirectDisplayID?)?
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
    private let mediaKeyTap: MediaKeyTap
    private let permissionStatusProvider: () -> MediaKeyPermissionStatus

    init(pipeline: ControlPipeline, defaults: UserDefaults = .standard,
         permissionStatusProvider: (() -> MediaKeyPermissionStatus)? = nil) {
        self.pipeline = pipeline
        self.defaults = defaults
        let registrar = GlobalShortcutRegistrar()
        let tap = MediaKeyTap()
        self.shortcutRegistrar = registrar
        self.mediaKeyTap = tap
        let statusProvider = permissionStatusProvider ?? { tap.permissionStatus }
        self.permissionStatusProvider = statusProvider
        self.mediaKeyPermissionGranted = statusProvider().isGranted
        self.customHotkeys = Self.loadJSON([ShortcutBinding].self, key: AppPreferenceKey.shortcuts, from: defaults) ?? []
        self.cableKeysEnabled = defaults.object(forKey: AppPreferenceKey.cableKeys) as? Bool ?? true
        self.mediaBrightnessKeysEnabled = defaults.bool(forKey: AppPreferenceKey.mediaBrightness)
        self.mediaVolumeKeysEnabled = defaults.bool(forKey: AppPreferenceKey.mediaVolume)

        wireInputHandlers()
    }

    deinit {
        shortcutRegistrar.stop()
        mediaKeyTap.stop()
    }

    // MARK: - 权限与注册

    /// 有线亮度可用时，保留 Agent 的跟随偏好，但不让它占用有线显示器的亮度键。
    private var brightnessFollowOwnsKeys: Bool {
        cableBrightnessDisplay?() == nil && isBrightnessSyncActiveProvider?() == true
    }

    /// 是否至少开启了一项需要 `CGEventTap` 接管的媒体键功能。
    var requiresMediaKeyPermission: Bool {
        (mediaBrightnessKeysEnabled && !brightnessFollowOwnsKeys) || mediaVolumeKeysEnabled
    }

    /// 媒体键接管已开启但缺少权限时展示权限横幅。
    var shouldShowMediaKeyPermissionBanner: Bool {
        requiresMediaKeyPermission && !mediaKeyPermissionGranted
    }

    func refreshMediaKeyPermissionStatus(userInitiated: Bool = false) {
        let status = permissionStatusProvider()
        let granted = status.isGranted
        if userInitiated {
            onLog?(.info, status.diagnostic(bundlePath: Bundle.main.bundlePath))
        }
        let changed = mediaKeyPermissionGranted != granted
        mediaKeyPermissionGranted = granted
        if changed {
            onLog?(granted ? .info : .warn, granted
                   ? "媒体键接管权限已授权，正在重新注册监听"
                   : "媒体键接管权限已撤销，媒体键接管将失效")
        }
        if granted { applyMediaKeyTap() }
    }

    func requestMediaKeyPermission() {
        MediaKeyTap.requestPermission()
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
        applyMediaKeyTap()
    }

    private func applyMediaKeyTap() {
        var enabledKeys: Set<MediaKeyKind> = []
        if mediaBrightnessKeysEnabled && !brightnessFollowOwnsKeys {
            enabledKeys.insert(.brightnessUp)
            enabledKeys.insert(.brightnessDown)
        }
        if mediaVolumeKeysEnabled {
            enabledKeys.insert(.volumeUp)
            enabledKeys.insert(.volumeDown)
            enabledKeys.insert(.mute)
        }

        if !mediaKeyTap.configure(enabledKeys: enabledKeys) {
            mediaKeyPermissionGranted = false
            onLog?(.error, "媒体键 CGEventTap 启动失败，请检查系统权限")
        } else if !enabledKeys.isEmpty {
            mediaKeyPermissionGranted = true
        }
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
        mediaKeyTap.onTapDisabled = { [weak self] in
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

    private func shouldInterceptMediaKey(_ kind: MediaKeyKind) -> Bool {
        if kind.isBrightness, let target = cableBrightnessDisplay?() {
            guard mediaBrightnessKeysEnabled else { return false }
            let mouse = NSEvent.mouseLocation
            return NSScreen.screens.contains { screen in
                let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
                return screen.frame.contains(mouse) && id?.uint32Value == target
            }
        }
        return MediaKeyInterception.shouldHandle(
            kind: kind,
            canControl: canControlProvider?() ?? false,
            targetAttached: isTargetAttachedProvider?() ?? true,
            brightnessKeysEnabled: mediaBrightnessKeysEnabled,
            volumeKeysEnabled: mediaVolumeKeysEnabled,
            brightnessSyncActive: isBrightnessSyncActiveProvider?() ?? false,
            mouseOnTargetMonitor: isMouseOnTargetMonitor(),
            audioOutputMatches: isAudioOutputTargetMonitor())
    }

    /// 鼠标所在屏幕是不是目标外接显示器（严格排除内建屏，避免与系统原生亮度控制冲突）。
    private func isMouseOnTargetMonitor() -> Bool {
        let mouse = NSEvent.mouseLocation
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) else {
            return false
        }
        let keywords = autoMatchKeywordsProvider?() ?? []
        let screenID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
            .map { CGDirectDisplayID($0.uint32Value) } ?? 0
        let isBuiltin = screenID != 0 && CGDisplayIsBuiltin(screenID) != 0
        let targetID = DisplayHDRProbe.targetExternalDisplayID(keywords: keywords)
        return Self.isMouseOnTargetMonitor(
            screenDisplayID: screenID,
            isBuiltin: isBuiltin,
            screenName: screen.localizedName,
            targetDisplayID: targetID,
            keywords: keywords
        )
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

    private func handleMediaKeyTrigger(_ kind: MediaKeyKind) async {
        if kind.isBrightness, cableBrightnessDisplay?() != nil {
            adjustCable?(.brightness, kind == .brightnessUp ? 1 : -1, true)
            return
        }
        guard canControlProvider?() ?? false else {
            onLog?(.warn, "显示器未连接或未接入本机，忽略媒体键")
            return
        }
        let snap = snapshotProvider?() ?? .empty

        switch kind {
        case .brightnessUp:
            adjustBacklightByMediaKey(direction: 1, current: snap.backlight ?? 50)
        case .brightnessDown:
            adjustBacklightByMediaKey(direction: -1, current: snap.backlight ?? 50)
        case .volumeUp:
            adjustVolumeByMediaKey(direction: 1, current: snap.volume ?? 50)
        case .volumeDown:
            adjustVolumeByMediaKey(direction: -1, current: snap.volume ?? 50)
        case .mute:
            toggleMuteByMediaKey(currentMuted: snap.muted ?? false, currentVolume: snap.volume ?? 50)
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
                showHUD("精密控光", ["关", "低", "中", "高"][next])
            case .ambientLightToggle, .ambientLightCycle:
                let current = snap.lightMode ?? 4
                let next = action == .ambientLightToggle ? (current == 4 ? lastNonOffLightMode : 4) : (current + 1) % 5
                try await pipeline.setLightMode(next)
                if next != 4 { lastNonOffLightMode = next }
                showHUD("氛围灯", ControlOptionCatalog.AmbientLight.modeLabel(for: next))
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
        let target = MediaKeyLevels.target(current: current, direction: direction, range: 1...100)
        TopCapsuleHUD.shared.showLevel(symbol: "sun.max.fill", title: "背光",
                                       fraction: MediaKeyLevels.fraction(target),
                                       valueText: "\(target)%")
        onUserBacklightAdjusted?(target)
        performWrite { [self] in
            try await pipeline.setBacklight(target, rampDurationMs: 220, debounceMs: 40, userInitiated: true)
        }
    }

    /// 音量：16 档刻度，0% 与 100% 各占一格端点。
    private func adjustVolumeByMediaKey(direction: Int, current: Int) {
        let target = MediaKeyLevels.target(current: current, direction: direction, range: 0...100)
        TopCapsuleHUD.shared.showLevel(symbol: MediaKeyLevels.volumeSymbol(value: target, muted: false),
                                       title: "音量",
                                       fraction: MediaKeyLevels.fraction(target),
                                       valueText: "\(target)%")
        performWrite { [self] in try await pipeline.setVolume(target, debounceMs: 40) }
    }

    private func toggleMuteByMediaKey(currentMuted: Bool, currentVolume: Int) {
        let next = !currentMuted
        TopCapsuleHUD.shared.showLevel(symbol: MediaKeyLevels.volumeSymbol(value: currentVolume, muted: next),
                                       title: "静音",
                                       fraction: next ? 0 : MediaKeyLevels.fraction(currentVolume),
                                       valueText: next ? "静音" : "\(currentVolume)%")
        performWrite { [self] in try await pipeline.setMuted(next) }
    }

    private static func loadJSON<T: Decodable>(_ type: T.Type, key: String, from defaults: UserDefaults) -> T? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
