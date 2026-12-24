/// 全应用 UserDefaults 持久化键的单一真源（统一 `gpro.*` 命名空间）。
enum AppPreferenceKey {
    // MARK: - 显示器连接
    static let savedMonitor = "gpro.monitor.saved"
    static let restoreOnConnect = "gpro.monitor.restoreOnConnect"
    static let lastConfirmedStates = "gpro.monitor.lastConfirmedStates"
    static let pendingAdbRestore = "gpro.monitor.pendingAdbRestore"

    // MARK: - 画质方案与定时调度
    static let profilesConfig = "gpro.profiles.config"

    // MARK: - 快捷键与媒体键
    static let shortcuts = "gpro.input.shortcuts"
    static let cableKeys = "gpro.input.xmi3007Keys"
    static let mediaBrightness = "gpro.input.mediaBrightness"
    static let mediaVolume = "gpro.input.mediaVolume"
    static let mediaBrightnessStep = "gpro.input.mediaBrightnessStep"
    static let mediaVolumeStep = "gpro.input.mediaVolumeStep"
    static let mediaBrightnessTargetMode = "gpro.input.mediaBrightnessTargetMode"
    static let mediaKeyCaptureMode = "gpro.input.mediaKeyCaptureMode"
    /// 仅记录本应用写入 HID `UserKeyMapping` 的条目，用于精准卸载与崩溃自愈。
    static let mediaKeyHIDOwnedMappings = "gpro.input.mediaKeyHIDOwnedMappings"

    // MARK: - 显式控件绑定（不继承已废弃的 gpro.rules.* 隐式记忆）
    static let synchronizeVRRSwitches = "gpro.binding.synchronizeVRRSwitches"
    static let hdrDimmingBindingEnabled = "gpro.binding.hdrDimmingEnabled"
    static let hdrDimmingHDRLevel = "gpro.binding.hdrDimmingHDRLevel"
    static let hdrDimmingSDRLevel = "gpro.binding.hdrDimmingSDRLevel"

    // MARK: - 亮度跟随
    static let brightnessSyncEnabled = "gpro.sync.enabled"
    static let brightnessSyncCurves = "gpro.sync.curves"

    // MARK: - 界面与窗口
    static let appearance = "gpro.ui.appearance"
    static let windowFrame = "gpro.ui.windowFrame"
    static let windowCloseBehavior = "gpro.ui.closeBehavior"

    // MARK: - 登录自启
    static let autostartDesired = "gpro.autostart.desired"

    // MARK: - 应用更新
    static let updateAutoCheckEnabled = "gpro.update.autoCheckEnabled"
    static let updateLastCheckedAt = "gpro.update.lastCheckedAt"
    static let updateIgnoredVersion = "gpro.update.ignoredVersion"
    static let updateCachedRelease = "gpro.update.cachedRelease"
    static let updateRateLimitUntil = "gpro.update.rateLimitUntil"
}
