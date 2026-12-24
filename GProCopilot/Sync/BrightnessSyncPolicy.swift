import Foundation

public enum BrightnessSyncState: Equatable {
    case disabled
    case disconnected
    case presetBusy
    case displayOff
    case manual
    case active
}

public struct BrightnessSyncInputs {
    public var isEnabled: Bool
    public var isConnected: Bool
    public var isPresetBusy: Bool
    public var isDisplayAwake: Bool
    public var manualUntil: Date?
    public var now: Date

    public init(isEnabled: Bool, isConnected: Bool, isPresetBusy: Bool,
                isDisplayAwake: Bool, manualUntil: Date?, now: Date) {
        self.isEnabled = isEnabled
        self.isConnected = isConnected
        self.isPresetBusy = isPresetBusy
        self.isDisplayAwake = isDisplayAwake
        self.manualUntil = manualUntil
        self.now = now
    }
}

public enum BrightnessSyncPolicy {
    /// 断连与休眠状态优先于亮度读数。
    public static func nextState(_ inputs: BrightnessSyncInputs) -> BrightnessSyncState {
        if !inputs.isEnabled { return .disabled }
        if !inputs.isConnected { return .disconnected }
        if inputs.isPresetBusy { return .presetBusy }
        if !inputs.isDisplayAwake { return .displayOff }
        if let until = inputs.manualUntil, until > inputs.now { return .manual }
        return .active
    }
}

public enum BrightnessKeyRouting {
    /// 跟随模式下亮度键可由应用接管并写内建屏，前提是内建屏可用；
    /// 关闭跟随时按常规焦点/目标规则拦截。
    public static func shouldHandle(syncEnabled: Bool,
                                    focusAllowed: Bool,
                                    builtinAvailable: Bool = false) -> Bool {
        guard focusAllowed else { return false }
        if syncEnabled { return builtinAvailable }
        return true
    }

    /// 解析亮度键最终应作用的屏幕。
    static func target(syncEnabled: Bool,
                              focusAllowed: Bool,
                              targetMode: BrightnessKeyTargetMode,
                              currentScreen: BrightnessTargetScreen,
                              builtinAvailable: Bool) -> BrightnessTargetScreen? {
        guard focusAllowed else { return nil }
        if syncEnabled {
            return builtinAvailable ? .builtin : nil
        }
        switch targetMode {
        case .externalOnly:
            return .externalTarget
        case .followMouse:
            switch currentScreen {
            case .externalTarget:
                return .externalTarget
            case .builtin:
                return builtinAvailable ? .builtin : nil
            case .otherExternal:
                return nil
            }
        }
    }
}
