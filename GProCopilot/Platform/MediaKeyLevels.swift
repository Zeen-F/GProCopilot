import Foundation

/// 亮度媒体键的作用屏幕路由模式。
enum BrightnessKeyTargetMode: String, CaseIterable, Identifiable {
    case followMouse
    case externalOnly

    var id: String { rawValue }

    var label: String {
        switch self {
        case .followMouse: return "跟随鼠标"
        case .externalOnly: return "仅外接显示器"
        }
    }
}

/// 鼠标当前所在屏幕相对目标显示器的分类。
enum BrightnessTargetScreen: Equatable {
    case builtin
    case externalTarget
    case otherExternal
}

/// 媒体键步长：对齐 macOS 原生 16 档刻度。
///
/// 系统音量条就是 16 格，每按一次走一格。直接用固定百分比步长会走不完
/// 或卡在边界，所以先把当前值映射到最近档位，移动一格后再换算回百分比。
enum MediaKeyLevels {
    static let notchCount = 16
    /// `step == 0`（系统默认 16 档）在步进交互中近似对应的百分比刻度。
    static let defaultStepPercent = 6

    /// 解析自定义步长输入：留空或 `<= 0` 恢复系统默认 16 档，`1...100` 返回原值，
    /// 超过 100 夹紧为 100；非法文本回退到上一次有效值。
    static func parseCustomStep(_ raw: String, fallback: Int) -> Int {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return 0 }
        guard let value = Int(trimmed) else { return fallback }
        if value <= 0 { return 0 }
        return min(value, 100)
    }

    /// 紧凑步进控件的加减结果：保留 `0 = 系统默认` 的输入约定，
    /// 步进时以默认约 6% 为基准，结果夹紧在 `1...100`。
    static func adjustedCustomStep(_ current: Int, delta: Int) -> Int {
        let clamped = min(max(current, 0), 100)
        guard delta != 0 else { return clamped }
        let base = clamped == 0 ? defaultStepPercent : clamped
        let next = base + (delta > 0 ? abs(delta) : -abs(delta))
        return min(max(next, 1), 100)
    }

    /// 按一格后应写入的目标值。
    ///
    /// - Parameters:
    ///   - current: 设备当前值（可能来自预设或滑块，不一定是档位值）。
    ///   - direction: 正数调高、负数调低。
    ///   - range: 音量 `0...100`、背光 `1...100`。
    ///   - customStep: 自定义步长；`0` 表示系统默认 16 档，`1...100` 按百分比步长增减。
    static func target(current: Int, direction: Int, range: ClosedRange<Int>, customStep: Int = 0) -> Int {
        let clamped = min(max(current, range.lowerBound), range.upperBound)
        let step = min(max(customStep, 0), 100)
        if step > 0 {
            let value = clamped + direction * step
            return min(max(value, range.lowerBound), range.upperBound)
        }
        let notch = Int((Double(clamped) / 100.0 * Double(notchCount)).rounded())
        let next = min(max(notch + (direction >= 0 ? 1 : -1), 0), notchCount)
        let value = Int((Double(next) / Double(notchCount) * 100.0).rounded())
        return min(max(value, range.lowerBound), range.upperBound)
    }

    /// 背光 HUD 图标：内建屏与外接屏使用不同符号。
    static func backlightSymbol(isBuiltin: Bool) -> String {
        isBuiltin ? "laptopcomputer" : "display"
    }

    /// 内建屏 0...1 亮度换算为 1...100 的整数百分比（最低 1%）。
    static func builtinPercent(from normalized: Double) -> Int {
        let clamped = min(max(normalized, 0), 1)
        return min(max(Int((clamped * 100.0).rounded()), 1), 100)
    }

    /// 内建屏按步长后的目标百分比，范围夹紧到 1...100。
    static func builtinTarget(currentNormalized: Double,
                              direction: Int,
                              customStep: Int = 0) -> Int {
        let current = builtinPercent(from: currentNormalized)
        return target(current: current, direction: direction, range: 1...100, customStep: customStep)
    }

    /// 内建屏百分比换算为 DisplayServices 使用的归一化值，最低 0.01 防止熄灭。
    static func builtinNormalized(forPercent percent: Int) -> Double {
        Double(min(max(percent, 1), 100)) / 100.0
    }

    /// 音量 HUD 与静音切换共用四级符号。
    static func volumeSymbol(value: Int, muted: Bool) -> String {
        if muted || value <= 0 { return "speaker.slash.fill" }
        if value <= 33 { return "speaker.wave.1.fill" }
        if value <= 66 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }

    /// 进度条比例（0...1）。静音时由调用方直接传 0。
    static func fraction(_ value: Int) -> Double {
        min(max(Double(value) / 100.0, 0), 1)
    }
}
