import Foundation
import SwiftUI

/// `ControlSlider` 的纯值拖动状态，便于隔离生命周期清理并单测。
struct ControlSliderDragState: Equatable {
    private(set) var isDragging = false
    private(set) var dragChangeCount = 0
    private(set) var didLiveWrite = false
    private(set) var lastLiveSent: Int?
    private(set) var lastLiveWriteAt = Date.distantPast

    mutating func begin() {
        isDragging = true
        dragChangeCount = 0
        didLiveWrite = false
        lastLiveSent = nil
        lastLiveWriteAt = .distantPast
    }

    mutating func recordChange(target: Int,
                               now: Date,
                               throttleInterval: TimeInterval,
                               hasLiveChange: Bool) -> Int? {
        guard isDragging else { return nil }
        dragChangeCount += 1
        guard dragChangeCount >= 2, hasLiveChange else { return nil }
        guard target != lastLiveSent else { return nil }
        if throttleInterval > 0 {
            guard now.timeIntervalSince(lastLiveWriteAt) >= throttleInterval else { return nil }
            lastLiveWriteAt = now
        }
        didLiveWrite = true
        lastLiveSent = target
        return target
    }

    enum FinishOutcome: Equatable {
        case none
        case commit(Int, isDiscrete: Bool)
    }

    mutating func finish(target: Int,
                         externalValue: Int?,
                         commitOnFinish: Bool,
                         forceCommit: Bool = false) -> FinishOutcome {
        guard isDragging else { return .none }
        let shouldCommit = commitOnFinish
            && (forceCommit || didLiveWrite || target != (externalValue ?? target))
        let isDiscrete = !didLiveWrite && dragChangeCount <= 1
        reset()
        return shouldCommit ? .commit(target, isDiscrete: isDiscrete) : .none
    }

    mutating func cancel() -> Bool {
        guard isDragging else { return false }
        reset()
        return true
    }

    private mutating func reset() {
        isDragging = false
        dragChangeCount = 0
        didLiveWrite = false
        lastLiveSent = nil
        lastLiveWriteAt = .distantPast
    }
}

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
    @State private var dragState = ControlSliderDragState()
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
        let shown = Int((dragState.isDragging ? sliderValue : Double(value ?? 0)).rounded())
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
                            dragState.begin()
                            onEditingBegan?()
                        } else {
                            let target = Int(sliderValue.rounded())
                            sliderValue = Double(target)
                            // 先结束拖动态，再提交最终值，确保提交时的全局快照更新不被隔离。
                            onEditingEnded?()
                            let outcome = dragState.finish(
                                target: target,
                                externalValue: value,
                                commitOnFinish: true,
                                forceCommit: true)
                            if case .commit(let target, let isDiscrete) = outcome {
                                if isDiscrete, let onDiscreteCommit {
                                    onDiscreteCommit(target)
                                } else {
                                    onCommit(target)
                                }
                            }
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
                    let target = Int(newValue.rounded())
                    guard let live = dragState.recordChange(
                        target: target,
                        now: Date(),
                        throttleInterval: liveThrottleInterval,
                        hasLiveChange: onLiveChange != nil) else { return }
                    onLiveChange?(live)
                }
                .onChange(of: value) { _, newValue in
                    let target = Double(newValue)
                    guard !dragState.isDragging else { return }
                    guard sliderValue != target else { return }
                    guard ControlSlider.shouldAnimateExternalValueChange(
                        isDragging: dragState.isDragging,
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
        .onChange(of: value) { _, newValue in
            guard newValue == nil else { return }
            cancelDrag()
        }
        .onChange(of: isEnabled) { _, enabled in
            guard !enabled else { return }
            cancelDrag()
        }
        .onDisappear {
            // 视图在拖动中消失（如页面切换/面板收起）时收口：有 live 写入或数值已变化则提交最终值，避免丢值或停旧值。
            guard dragState.isDragging else { return }
            let target = Int(sliderValue.rounded())
            let outcome = dragState.finish(
                target: target,
                externalValue: value,
                commitOnFinish: true)
            onEditingEnded?()
            switch outcome {
            case .none:
                if let value { sliderValue = Double(value) }
            case .commit(let target, let isDiscrete):
                if isDiscrete, let onDiscreteCommit {
                    onDiscreteCommit(target)
                } else {
                    onCommit(target)
                }
            }
        }
    }

    private func cancelDrag() {
        guard dragState.cancel() else { return }
        if let value { sliderValue = Double(value) }
        onEditingEnded?()
    }
}
