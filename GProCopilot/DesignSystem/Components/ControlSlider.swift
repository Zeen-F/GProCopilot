import Foundation
import SwiftUI

struct ControlSlider: View {
    let title: String
    var systemImage: String? = nil
    let range: ClosedRange<Double>
    let value: Int?
    var unit: String = "%"
    /// 自定义数值文案（例如 EQ 的 `+2 dB`）；为 nil 时使用 `unit` 后缀。
    var valueFormatter: ((Int) -> String)? = nil
    var isEnabled: Bool = true
    var unknownText: String = "正在读取设备值…"
    /// 连续拖动过程中的直写回调；为 nil 时沿用松手提交语义。
    var onLiveChange: ((Int) -> Void)? = nil
    /// 连续拖动直写的最小间隔；0 表示每次变化都直写。
    var liveThrottleInterval: TimeInterval = 0
    /// 拖动开始/结束通知；用于在拖动期间隔离全局状态广播。
    var onEditingBegan: (() -> Void)? = nil
    var onEditingEnded: (() -> Void)? = nil
    /// 单次点击滑条轨道产生的离散跳变回调；为 nil 时回退 `onCommit`。
    var onDiscreteCommit: ((Int) -> Void)? = nil
    let onCommit: (Int) -> Void

    @State private var sliderValue: Double
    @State private var isDragging = false
    @State private var dragChangeCount = 0
    @State private var didLiveWrite = false
    @State private var lastLiveSent: Int?
    @State private var lastLiveWriteAt = Date.distantPast
    @State private var didSyncInitialValue = false

    init(
        title: String,
        systemImage: String? = nil,
        range: ClosedRange<Double>,
        value: Int?,
        unit: String = "%",
        valueFormatter: ((Int) -> String)? = nil,
        isEnabled: Bool = true,
        unknownText: String = "正在读取设备值…",
        onLiveChange: ((Int) -> Void)? = nil,
        liveThrottleInterval: TimeInterval = 0,
        onEditingBegan: (() -> Void)? = nil,
        onEditingEnded: (() -> Void)? = nil,
        onDiscreteCommit: ((Int) -> Void)? = nil,
        onCommit: @escaping (Int) -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.range = range
        self.value = value
        self.unit = unit
        self.valueFormatter = valueFormatter
        self.isEnabled = isEnabled
        self.unknownText = unknownText
        self.onLiveChange = onLiveChange
        self.liveThrottleInterval = liveThrottleInterval
        self.onEditingBegan = onEditingBegan
        self.onEditingEnded = onEditingEnded
        self.onDiscreteCommit = onDiscreteCommit
        self.onCommit = onCommit
        self._sliderValue = State(initialValue: value.map(Double.init) ?? range.lowerBound)
    }

    private var displayedText: String {
        guard value != nil else { return "—" }
        let shown = Int((isDragging ? sliderValue : Double(value ?? 0)).rounded())
        if let valueFormatter { return valueFormatter(shown) }
        return "\(shown)\(unit)"
    }

    /// 外部快照变化是否应做平滑过渡：首次落位与用户拖动期间都直接跟手。
    static func shouldAnimateExternalValueChange(isDragging: Bool,
                                                 didSyncInitialValue: Bool) -> Bool {
        !isDragging && didSyncInitialValue
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            HStack(spacing: AppSpacing.xs) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(AppColors.secondaryText)
                        .frame(width: 17)
                }
                Text(title)
                    .font(AppTypography.controlLabel)
                    .foregroundStyle(AppColors.primaryText)
                Spacer(minLength: AppSpacing.xs)
                Text(displayedText)
                    .font(AppTypography.controlValue)
                    .foregroundStyle(AppColors.secondaryText)
                    .frame(minWidth: 48, alignment: .trailing)
            }

            if let value {
                Slider(
                    value: $sliderValue,
                    in: range,
                    onEditingChanged: { editing in
                        if editing {
                            isDragging = true
                            dragChangeCount = 0
                            didLiveWrite = false
                            lastLiveSent = nil
                            lastLiveWriteAt = .distantPast
                            onEditingBegan?()
                        } else {
                            let target = Int(sliderValue.rounded())
                            sliderValue = Double(target)
                            // 先结束拖动态，再提交最终值，确保提交时的全局快照更新不被隔离。
                            onEditingEnded?()
                            let isDiscreteJump = !didLiveWrite && dragChangeCount <= 1
                            if isDiscreteJump, let onDiscreteCommit {
                                onDiscreteCommit(target)
                            } else {
                                onCommit(target)
                            }
                            isDragging = false
                            dragChangeCount = 0
                            didLiveWrite = false
                            lastLiveSent = nil
                        }
                    }
                )
                .controlSize(.regular)
                .tint(AppColors.accent)
                .disabled(!isEnabled)
                .accessibilityLabel(title)
                .onAppear {
                    sliderValue = Double(value)
                    didSyncInitialValue = true
                }
                .onChange(of: sliderValue) { _, newValue in
                    guard isDragging else { return }
                    dragChangeCount += 1
                    guard dragChangeCount >= 2, let onLiveChange else { return }
                    let target = Int(newValue.rounded())
                    guard target != lastLiveSent else { return }
                    if liveThrottleInterval > 0 {
                        let now = Date()
                        guard now.timeIntervalSince(lastLiveWriteAt) >= liveThrottleInterval else {
                            return
                        }
                        lastLiveWriteAt = now
                    }
                    didLiveWrite = true
                    lastLiveSent = target
                    onLiveChange(target)
                }
                .onChange(of: value) { _, newValue in
                    let target = Double(newValue)
                    guard !isDragging else { return }
                    guard sliderValue != target else { return }
                    guard ControlSlider.shouldAnimateExternalValueChange(
                        isDragging: isDragging,
                        didSyncInitialValue: didSyncInitialValue) else {
                        sliderValue = target
                        return
                    }
                    withAnimation(.easeOut(duration: 0.22)) {
                        sliderValue = target
                    }
                }
            } else {
                HStack(spacing: AppSpacing.xs) {
                    if isEnabled {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Text(unknownText)
                        .font(AppTypography.helper)
                        .foregroundStyle(AppColors.tertiaryText)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .opacity(isEnabled || value == nil ? 1 : 0.55)
        .onDisappear {
            // 视图在拖动中消失（如页面切换/面板收起）时收口：有 live 写入或数值已变化则提交最终值，避免丢值或停旧值。
            guard isDragging else { return }
            let target = Int(sliderValue.rounded())
            let shouldCommit = didLiveWrite || target != (value ?? target)
            isDragging = false
            onEditingEnded?()
            if shouldCommit {
                let isDiscreteJump = !didLiveWrite && dragChangeCount <= 1
                if isDiscreteJump, let onDiscreteCommit {
                    onDiscreteCommit(target)
                } else {
                    onCommit(target)
                }
            }
        }
    }
}
