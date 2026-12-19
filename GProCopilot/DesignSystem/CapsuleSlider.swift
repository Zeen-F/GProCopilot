import SwiftUI

/// 无独立手柄的紧凑滑块。拖动值只保存在本视图，设备写入与全局隔离由调用方接入。
struct CapsuleSlider: View {
    let title: String
    let systemImage: String
    let range: ClosedRange<Double>
    let value: Int?
    var isEnabled = true
    var unknownText = "正在读取…"
    var onIconTap: (() -> Void)? = nil
    var iconAccessibilityLabel: String? = nil
    var onLiveChange: ((Int) -> Void)? = nil
    var liveThrottleInterval: TimeInterval = 0.04
    var onEditingBegan: (() -> Void)? = nil
    var onEditingEnded: (() -> Void)? = nil
    var onDiscreteCommit: ((Int) -> Void)? = nil
    let onCommit: (Int) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var isFocused: Bool
    @State private var isHovering = false
    @State private var editing = CapsuleSliderInteraction()
    @State private var fillValue: Double?
    @State private var valueTextWidth: CGFloat = 0
    @State private var measuredValueText = ""

    private var canEdit: Bool { isEnabled && value != nil }
    private var displayedValue: Double { fillValue ?? Double(value ?? 0) }
    private var valueText: String { value == nil ? "—" : "\(Int(displayedValue.rounded()))%" }
    private var effectiveValueTextWidth: CGFloat {
        measuredValueText == valueText && valueTextWidth > 0
            ? valueTextWidth
            : CGFloat(valueText.count) * 6.0
    }

    var body: some View {
        HStack(spacing: CapsuleSliderMetrics.iconSpacing) {
            iconColumn
                .frame(width: CapsuleSliderMetrics.iconColumnWidth,
                       height: CapsuleSliderMetrics.height)
            GeometryReader { geometry in
                track(width: geometry.size.width)
            }
            .frame(height: CapsuleSliderMetrics.height)
        }
        .frame(height: CapsuleSliderMetrics.height)
        .opacity(isEnabled ? 1 : 0.55)
        .focusable(canEdit)
        .focused($isFocused)
        .focusEffectDisabled()
        .onMoveCommand { direction in
            switch direction {
            case .right, .up: step(by: 1)
            case .left, .down: step(by: -1)
            @unknown default: break
            }
        }
        .onHover { isHovering = $0 }
        .help(value == nil ? "\(title)：\(unknownText)" : "\(title)：\(valueText)")
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
        .accessibilityValue(value == nil ? unknownText : valueText)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: step(by: 1)
            case .decrement: step(by: -1)
            @unknown default: break
            }
        }
        .onAppear { setFill(value.map(Double.init), animated: false) }
        .onChange(of: value) { _, newValue in
            // 拖动中的快照只留给管线，不覆盖本地跟手值。
            guard !editing.isDragging else { return }
            setFill(newValue.map(Double.init), animated: Self.shouldAnimateValueChange(
                isDragging: false, reduceMotion: reduceMotion))
        }
        .onChange(of: canEdit) { _, allowed in
            if !allowed { cancelEditing() }
        }
        .onDisappear { cancelEditing(commitPending: true) }
    }

    // MARK: - 轨道

    private func track(width: CGFloat) -> some View {
        let fillWidth = CapsuleSliderMetrics.fillWidth(
            value: displayedValue, range: range, width: width)
        return ZStack(alignment: .leading) {
            Capsule()
                .fill(CapsuleSliderPalette.track(colorScheme))
            // 0% 与 1...100 的 1% 都如实显示为空轨道，不再人为撑出最小填充。
            if value != nil, fillWidth > 0 {
                Capsule()
                    .fill(CapsuleSliderPalette.fill(colorScheme))
                    .overlay {
                        if colorScheme == .light {
                            Capsule().strokeBorder(
                                CapsuleSliderPalette.fillStroke, lineWidth: 0.5)
                        }
                    }
                    .frame(width: fillWidth)
                    .transaction { transaction in
                        if editing.isDragging {
                            transaction.animation = nil
                            transaction.disablesAnimations = true
                        }
                    }
            }

            // 轨道命中区独立于外部图标，静音点击不会同时改变音量。
            Color.clear
                .contentShape(Capsule())
                .gesture(trackGesture(width: width), isEnabled: canEdit)
                .accessibilityHidden(true)

            if isHovering || editing.isDragging {
                valueLabel(width: width, fillWidth: fillWidth)
            }
        }
        .clipShape(Capsule())
    }

    private func valueLabel(width: CGFloat, fillWidth: CGFloat) -> some View {
        let placement = CapsuleSliderMetrics.valueLabelPlacement(
            fillWidth: fillWidth,
            textWidth: effectiveValueTextWidth,
            trackWidth: width
        )
        return Text(valueText)
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .foregroundStyle(placement.isInsideFill
                ? CapsuleSliderPalette.textOnFill
                : AppColors.primaryText)
            .fixedSize()
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { measured in
                valueTextWidth = measured
                measuredValueText = valueText
            }
            .position(x: placement.centerX, y: CapsuleSliderMetrics.height / 2)
            .allowsHitTesting(false)
    }

    // MARK: - 图标

    @ViewBuilder
    private var iconColumn: some View {
        if let onIconTap {
            Button(action: onIconTap) {
                icon
            }
            .buttonStyle(.plain)
            .disabled(!canEdit)
            .accessibilityLabel(iconAccessibilityLabel ?? title)
        } else {
            icon.allowsHitTesting(false)
        }
    }

    private var icon: some View {
        Image(systemName: systemImage)
            .symbolRenderingMode(.monochrome)
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(AppColors.secondaryText)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
    }

    private func trackGesture(width: CGFloat) -> some Gesture {
        // 互斥识别：点击只在松开时定位，不先以拖动方式瞬移到目标。
        DragGesture(minimumDistance: 3)
            .exclusively(before: SpatialTapGesture())
            .onChanged { event in
                guard canEdit, case .first(let drag) = event else { return }
                if !editing.isDragging {
                    isFocused = true
                    editing.begin(value: displayedValue, isContinuous: true)
                    onEditingBegan?()
                    // 保留初始轨道定位 + 后续移动的 live 写入计数语义。
                    updateEditing(at: drag.startLocation.x, width: width)
                }
                updateEditing(at: drag.location.x, width: width)
            }
            .onEnded { event in
                switch event {
                case .first(let drag):
                    guard editing.isDragging else { return }
                    updateEditing(at: drag.location.x, width: width)
                    finishEditing()
                case .second(let tap):
                    guard canEdit else { return }
                    let target = CapsuleSliderMetrics.value(at: tap.location.x, width: width, range: range)
                    commitDiscreteValue(Int(target.rounded()))
                }
            }
    }

    private func updateEditing(at x: CGFloat, width: CGFloat) {
        let target = CapsuleSliderMetrics.value(at: x, width: width, range: range)
        let live = editing.update(value: target,
                                  timestamp: ProcessInfo.processInfo.systemUptime,
                                  liveChangeEnabled: onLiveChange != nil,
                                  throttleInterval: liveThrottleInterval)
        setFill(target, animated: false)
        if let live { onLiveChange?(live) }
    }

    private func step(by delta: Int) {
        guard canEdit, !editing.isDragging, let value else { return }
        let target = CapsuleSliderMetrics.steppedValue(value: value, delta: delta, range: range)
        guard target != value else { return }
        commitDiscreteValue(target)
    }

    private func commitDiscreteValue(_ target: Int) {
        isFocused = true
        editing.begin(value: Double(target))
        onEditingBegan?()
        finishEditing()
    }

    private func finishEditing() {
        guard let commit = editing.end() else { return }
        setFill(Double(commit.value), animated: Self.shouldAnimateValueChange(
            isDragging: !commit.isDiscrete, reduceMotion: reduceMotion))
        // 与 ControlSlider 相同：先解除全局快照隔离，再发布最终提交。
        onEditingEnded?()
        if commit.isDiscrete, let onDiscreteCommit {
            onDiscreteCommit(commit.value)
        } else {
            onCommit(commit.value)
        }
    }

    private func cancelEditing(commitPending: Bool = false) {
        guard editing.isDragging else { return }
        let commitValue = editing.value.map { Int($0.rounded()) }
        let shouldCommit = commitPending
            && (editing.hasLiveWrite || (commitValue != nil && commitValue != value))
        _ = editing.cancel()
        onEditingEnded?()
        if shouldCommit, let commitValue {
            setFill(Double(commitValue), animated: false)
            onCommit(commitValue)
        } else {
            setFill(value.map(Double.init), animated: false)
        }
    }

    static func shouldAnimateValueChange(isDragging: Bool, reduceMotion: Bool) -> Bool {
        !isDragging && !reduceMotion
    }

    private func setFill(_ newValue: Double?, animated: Bool) {
        guard fillValue != newValue else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.18)) { fillValue = newValue }
        } else {
            // 连续拖动显式切断已有插值，也不继承父视图的动画事务。
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { fillValue = newValue }
        }
    }
}

/// 纯值类型编辑会话；仅由 CapsuleSlider 的局部 @State 持有，不广播全局变化。
struct CapsuleSliderInteraction {
    struct Commit: Equatable {
        let value: Int
        let isDiscrete: Bool
    }

    private(set) var value: Double?
    private(set) var isDragging = false
    var hasLiveWrite: Bool { didLiveWrite }
    private var isContinuous = false
    private var changeCount = 0
    private var didLiveWrite = false
    private var lastLiveSent: Int?
    private var lastLiveWriteAt = -TimeInterval.infinity

    mutating func begin(value: Double, isContinuous: Bool = false) {
        self = Self()
        self.value = value
        self.isContinuous = isContinuous
        isDragging = true
    }

    mutating func update(value: Double, timestamp: TimeInterval,
                         liveChangeEnabled: Bool, throttleInterval: TimeInterval = 0.04) -> Int? {
        guard isDragging, self.value != value else { return nil }
        self.value = value
        changeCount += 1
        guard changeCount >= 2, liveChangeEnabled else { return nil }
        let target = Int(value.rounded())
        guard target != lastLiveSent,
              timestamp - lastLiveWriteAt >= throttleInterval else { return nil }
        didLiveWrite = true
        lastLiveSent = target
        lastLiveWriteAt = timestamp
        return target
    }

    mutating func end() -> Commit? {
        guard isDragging, let value else { return nil }
        let commit = Commit(value: Int(value.rounded()),
                            isDiscrete: !isContinuous && !didLiveWrite && changeCount <= 1)
        self = Self()
        return commit
    }

    mutating func cancel() -> Bool {
        let wasDragging = isDragging
        self = Self()
        return wasDragging
    }
}

enum CapsuleSliderMetrics {
    static let height: CGFloat = 20
    static let iconColumnWidth: CGFloat = 22
    static let iconSpacing: CGFloat = 8
    static let labelPadding: CGFloat = 8

    struct ValueLabelPlacement: Equatable {
        let centerX: CGFloat
        let isInsideFill: Bool
    }

    static func value(at x: CGFloat, width: CGFloat, range: ClosedRange<Double>) -> Double {
        guard width > 0 else { return range.lowerBound }
        let fraction = min(max(Double(x / width), 0), 1)
        return range.lowerBound + fraction * (range.upperBound - range.lowerBound)
    }

    /// 直接映射到 0...width；空轨道就是 0，不保留最小填充宽度。
    static func fillWidth(value: Double, range: ClosedRange<Double>, width: CGFloat) -> CGFloat {
        guard width > 0 else { return 0 }
        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return 0 }
        let fraction = min(max((value - range.lowerBound) / span, 0), 1)
        return width * CGFloat(fraction)
    }

    /// 百分比优先放在填充内部靠右；空间不足时紧邻填充末端，并夹紧在轨道内边距中。
    static func valueLabelPlacement(
        fillWidth: CGFloat,
        textWidth: CGFloat,
        trackWidth: CGFloat,
        padding: CGFloat = labelPadding
    ) -> ValueLabelPlacement {
        guard trackWidth > 0 else {
            return ValueLabelPlacement(centerX: 0, isInsideFill: false)
        }
        let fill = min(max(fillWidth, 0), trackWidth)
        if fill >= textWidth + padding * 2 {
            return ValueLabelPlacement(
                centerX: fill - padding - textWidth / 2,
                isInsideFill: true
            )
        }
        return ValueLabelPlacement(
            centerX: min(fill + padding + textWidth / 2,
                         trackWidth - padding - textWidth / 2),
            isInsideFill: false
        )
    }

    static func steppedValue(value: Int, delta: Int, range: ClosedRange<Double>) -> Int {
        Int(min(max(Double(value) + Double(delta), range.lowerBound), range.upperBound).rounded())
    }
}

/// 菜单栏局部色板：不修改全局 AppColors，用半透明叠加建立轨道与填充层次。
private enum CapsuleSliderPalette {
    static func track(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.black.opacity(0.32) : Color.black.opacity(0.09)
    }

    static func fill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.95) : Color.white
    }

    static let fillStroke = Color.black.opacity(0.10)
    static let textOnFill = Color.black.opacity(0.78)
}
