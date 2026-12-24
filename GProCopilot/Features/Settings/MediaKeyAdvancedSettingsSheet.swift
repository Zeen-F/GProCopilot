import AppKit
import SwiftUI

/// 媒体键高级设置：接管方式、亮度键与音量键的集中配置。
/// 所有修改即时生效并落盘，仅保留单一「完成」动作。
struct MediaKeyAdvancedSettingsSheet: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var sheetWindowAnchor = FieldBoundsAnchor()

    private static let sheetSize = CGSize(width: 540, height: 472)
    private static let selectableModes: [MediaKeyCaptureMode] = [.limitedAccess, .fullAccess]

    var body: some View {
        card
            .background(FieldBoundsAnchorView(anchor: sheetWindowAnchor))
            .onAppear {
                // 模态框首次出现时清除系统自动赋予首个输入框的焦点，避免步长输入框默认聚焦。
                DispatchQueue.main.async {
                    let hostingWindow = sheetWindowAnchor.view?.window
                        ?? NSApp.keyWindow?.attachedSheet
                        ?? (NSApp.keyWindow?.sheetParent != nil ? NSApp.keyWindow : nil)
                    hostingWindow?.makeFirstResponder(nil)
                }
            }
            .onExitCommand { dismiss() }
    }

    private var showsPermissionPrompt: Bool {
        state.mediaKeyCaptureMode == .fullAccess && !state.mediaKeyPermissionGranted
    }

    private var showsBackendWarning: Bool {
        state.shouldShowLimitedAccessBackendWarning
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
                .padding(.horizontal, AppSpacing.xl)
                .padding(.top, AppSpacing.xl)
                .padding(.bottom, AppSpacing.lg)

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: AppSpacing.md) {
                    modeCard
                    brightnessCard
                    if state.localCable == nil { volumeCard }
                }
                .padding(.horizontal, AppSpacing.xl)
                .padding(.bottom, AppSpacing.xl)
                .frame(maxWidth: .infinity, alignment: .leading)
                .clipped()
                .animation(AppAnimation.disclosure, value: state.mediaKeyCaptureMode)
                .animation(AppAnimation.disclosure, value: state.mediaKeyPermissionGranted)
                .animation(AppAnimation.disclosure,
                           value: state.shouldShowLimitedAccessBackendWarning)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .scrollBounceBehavior(.basedOnSize)
            .clipped()
        }
        .frame(width: Self.sheetSize.width, height: Self.sheetSize.height)
        .background(AppColors.elevatedSurface(colorScheme))
    }

    // MARK: - 顶部

    private var header: some View {
        HStack(alignment: .center, spacing: AppSpacing.md) {
            CardTitle(title: "媒体键高级设置", systemImage: "slider.horizontal.3")

            Spacer(minLength: AppSpacing.sm)

            Button("完成") { dismiss() }
                .appButton(prominent: true)
                .keyboardShortcut(.defaultAction)
        }
    }

    // MARK: - 接管方式

    private var modeCard: some View {
        GlassCard(padding: AppSpacing.md,
                  cornerRadius: AppSpacing.innerCardCorner,
                  prominence: .subtle) {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: AppSpacing.sm) {
                    SettingsRow(title: "接管方式", systemImage: "switch.2") {
                        ControlMenuPicker(
                            options: Self.selectableModes.map {
                                LabeledOption(label: $0.displayName, value: $0)
                            },
                            selection: Binding(get: { state.mediaKeyCaptureMode },
                                               set: { selectMode($0) }),
                            accessibilityLabel: "接管方式",
                            accessibilityValue: state.mediaKeyCaptureMode.displayName
                        )
                    }

                    Text(state.mediaKeyCaptureMode.detail)
                        .font(AppTypography.helper)
                        .foregroundStyle(AppColors.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .zIndex(1)

                VStack(spacing: 0) {
                    if showsPermissionPrompt {
                        permissionPrompt
                    } else if showsBackendWarning {
                        limitedBackendUnavailablePrompt
                    }
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .clipped()
                .zIndex(0)
            }
        }
    }

    private func selectMode(_ mode: MediaKeyCaptureMode) {
        guard mode != state.mediaKeyCaptureMode else { return }
        withAnimation(AppAnimation.disclosure) {
            state.setMediaKeyCaptureMode(mode)
        }
    }

    private var permissionPrompt: some View {
        let guide = MediaKeyPermissionGuide.current
        return StatusBanner(
            title: guide.title,
            message: guide.message,
            level: .warning,
            secondaryActionTitle: "重新检测",
            secondaryAction: {
                withAnimation(AppAnimation.disclosure) {
                    state.refreshMediaKeyPermissionStatus(userInitiated: true)
                }
            },
            actionTitle: "打开系统设置",
            action: { state.requestMediaKeyPermission() }
        )
        .padding(.top, AppSpacing.sm)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private var limitedBackendUnavailablePrompt: some View {
        StatusBanner(
            title: "免权限模式后端不可用",
            message: "HID 映射组件不可用，媒体键暂无法接管。可切换到完整权限模式重试。",
            level: .warning,
            actionTitle: "切换到完整权限模式",
            action: {
                withAnimation(AppAnimation.disclosure) {
                    state.setMediaKeyCaptureMode(.fullAccess)
                }
            }
        )
        .padding(.top, AppSpacing.sm)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    // MARK: - 亮度键

    private var brightnessCard: some View {
        GlassCard(padding: AppSpacing.md,
                  cornerRadius: AppSpacing.innerCardCorner,
                  prominence: .subtle) {
            VStack(alignment: .leading, spacing: AppSpacing.sm) {
                subcardHeader("亮度键", systemImage: "sun.max")

                brightnessTargetRow

                CardDivider()

                stepRow(subject: "亮度",
                        step: Binding(get: { state.mediaBrightnessStep },
                                      set: { state.mediaBrightnessStep = $0 }))
            }
        }
    }

    private var brightnessTargetRow: some View {
        let isEnabled = state.localCable != nil || !state.brightness.isActive
        return SettingsRow(
            title: "作用屏幕",
            icon: { BrightnessTargetIcon(mode: state.mediaBrightnessTargetMode) }
        ) {
            ControlMenuPicker(
                options: BrightnessKeyTargetMode.allCases.map {
                    LabeledOption(label: $0.label, value: $0)
                },
                selection: Binding(get: { state.mediaBrightnessTargetMode },
                                   set: { state.mediaBrightnessTargetMode = $0 }),
                isEnabled: isEnabled,
                accessibilityLabel: "作用屏幕",
                accessibilityValue: state.mediaBrightnessTargetMode.label
            )
        }
        .opacity(isEnabled ? 1 : 0.55)
        .help(isEnabled ? "选择亮度键作用的屏幕"
                        : "亮度跟随开启时由内建屏幕统一控制并同步外接屏")
    }

    // MARK: - 音量键

    private var volumeCard: some View {
        GlassCard(padding: AppSpacing.md,
                  cornerRadius: AppSpacing.innerCardCorner,
                  prominence: .subtle) {
            VStack(alignment: .leading, spacing: AppSpacing.sm) {
                subcardHeader("音量键", systemImage: "speaker.wave.2")

                stepRow(subject: "音量",
                        step: Binding(get: { state.mediaVolumeStep },
                                      set: { state.mediaVolumeStep = $0 }))
            }
        }
    }

    private func stepRow(subject: String, step: Binding<Int>) -> some View {
        SettingsRow(title: "调节步长", systemImage: "plusminus") {
            MediaKeyStepStepper(subject: subject, step: step)
        }
    }

    private func subcardHeader(_ title: String, systemImage: String) -> some View {
        HStack(spacing: AppSpacing.xs) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(AppColors.secondaryText)
                .frame(width: 18)
            Text(title)
                .font(AppTypography.controlLabel)
                .foregroundStyle(AppColors.primaryText)
        }
    }
}

// MARK: - 作用屏幕动态图标

private struct BrightnessTargetIcon: View {
    let mode: BrightnessKeyTargetMode

    var body: some View {
        Group {
            switch mode {
            case .externalOnly:
                Image(systemName: "display")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(AppColors.secondaryText)
            case .followMouse:
                stackedIcon
            }
        }
        .frame(width: 18, height: 18)
    }

    /// 后层偏右上为外接显示器，前层偏左下为内建笔记本；
    /// 通过合成组内的 `destinationOut` 在重叠处透明镂空，确保与任意卡片材质背景零色差。
    private var stackedIcon: some View {
        let font = Font.system(size: 10.5, weight: .semibold)
        return ZStack {
            Image(systemName: "display")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(AppColors.secondaryText)
                .offset(x: 2.2, y: -2)

            ZStack {
                ForEach(Self.outlineOffsets.indices, id: \.self) { index in
                    Image(systemName: "laptopcomputer")
                        .font(font)
                        .foregroundStyle(Color.black)
                        .offset(x: Self.outlineOffsets[index].x,
                                y: Self.outlineOffsets[index].y)
                }
            }
            .blendMode(.destinationOut)
            .offset(x: -2.2, y: 2)

            Image(systemName: "laptopcomputer")
                .font(font)
                .foregroundStyle(AppColors.secondaryText)
                .offset(x: -2.2, y: 2)
        }
        .compositingGroup()
    }

    private static let outlineOffsets: [(x: CGFloat, y: CGFloat)] = [
        (-0.8, 0), (0.8, 0), (0, -0.8), (0, 0.8),
        (-0.55, -0.55), (0.55, -0.55), (-0.55, 0.55), (0.55, 0.55),
    ]
}

// MARK: - 紧凑步进控件

private struct MediaKeyStepStepper: View {
    let subject: String
    @Binding var step: Int

    @State private var draft: String
    @State private var mouseMonitor: Any?
    @State private var fieldAnchor = FieldBoundsAnchor()
    @FocusState private var isFocused: Bool

    init(subject: String, step: Binding<Int>) {
        self.subject = subject
        self._step = step
        self._draft = State(initialValue: step.wrappedValue == 0 ? "" : "\(step.wrappedValue)")
    }

    var body: some View {
        HStack(spacing: 0) {
            MediaKeyStepButton(
                systemName: "minus",
                accessibilityLabel: "减小\(subject)调节步长",
                isDisabled: step == 1
            ) {
                adjust(by: -1)
            }

            Divider()
                .frame(height: 16)
                .opacity(0.5)

            ZStack(alignment: .center) {
                TextField("", text: $draft)
                    .textFieldStyle(.plain)
                    .focusEffectDisabled()
                    .font(AppTypography.controlValue)
                    .multilineTextAlignment(.center)
                    .frame(width: 38, height: 26)
                    .focused($isFocused)
                    .background(FieldBoundsAnchorView(anchor: fieldAnchor))
                    .onSubmit { commitDraft() }
                    .onExitCommand {
                        draft = step == 0 ? "" : "\(step)"
                        isFocused = false
                    }
                    .onChange(of: isFocused) { _, focused in
                        if focused {
                            startMouseMonitor()
                        } else {
                            stopMouseMonitor()
                            commitDraft()
                        }
                    }
                    .onChange(of: step) { _, newValue in
                        let expected = newValue == 0 ? "" : "\(newValue)"
                        if draft != expected { draft = expected }
                    }
                    .accessibilityLabel("\(subject)调节步长")
                    .accessibilityValue(step == 0
                        ? "系统默认 16 档（约 6%）" : "\(step)%")

                if draft.isEmpty && !isFocused {
                    Text("6")
                        .font(AppTypography.controlValue)
                        .foregroundStyle(AppColors.tertiaryText)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }

            Divider()
                .frame(height: 16)
                .opacity(0.5)

            MediaKeyStepButton(
                systemName: "plus",
                accessibilityLabel: "增大\(subject)调节步长",
                isDisabled: step >= 100
            ) {
                adjust(by: 1)
            }
        }
        .frame(height: 28)
        .background {
            RoundedRectangle(cornerRadius: AppSpacing.chipCorner, style: .continuous)
                .fill(AppColors.controlFill)
        }
        .overlay {
            RoundedRectangle(cornerRadius: AppSpacing.chipCorner, style: .continuous)
                .strokeBorder(isFocused ? AppColors.accent : AppColors.subtleStroke, lineWidth: 1)
        }
        .help("按 +/- 调整步长（1–100）；留空或输入 0 恢复系统默认 16 档（约 6%）")
        .accessibilityElement(children: .contain)
        .onDisappear {
            commitDraft()
            stopMouseMonitor()
        }
    }

    private func commitDraft() {
        let parsed = MediaKeyLevels.parseCustomStep(draft, fallback: step)
        if step != parsed { step = parsed }
        let normalized = parsed == 0 ? "" : "\(parsed)"
        if draft != normalized { draft = normalized }
    }

    private func adjust(by delta: Int) {
        commitDraft()
        let updated = MediaKeyLevels.adjustedCustomStep(step, delta: delta)
        if step != updated { step = updated }
        let normalized = updated == 0 ? "" : "\(updated)"
        if draft != normalized { draft = normalized }
    }

    private func startMouseMonitor() {
        guard mouseMonitor == nil else { return }
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            handleLocalMouseDown(event)
            return event
        }
    }

    private func stopMouseMonitor() {
        guard let monitor = mouseMonitor else { return }
        NSEvent.removeMonitor(monitor)
        mouseMonitor = nil
    }

    private func handleLocalMouseDown(_ event: NSEvent) {
        guard isFocused, !isClickInsideField(event) else { return }
        commitDraft()
        isFocused = false
        _ = fieldAnchor.view?.window?.makeFirstResponder(nil)
        stopMouseMonitor()
    }

    private func isClickInsideField(_ event: NSEvent) -> Bool {
        guard let view = fieldAnchor.view,
              let window = view.window,
              event.window === window else {
            return false
        }
        if view.bounds.contains(view.convert(event.locationInWindow, from: nil)) {
            return true
        }
        if let fieldEditor = window.firstResponder as? NSTextView {
            let editorFrame = fieldEditor.convert(fieldEditor.bounds, to: nil)
            if editorFrame.contains(event.locationInWindow) { return true }
        }
        return false
    }
}

private struct MediaKeyStepButton: View {
    let systemName: String
    let accessibilityLabel: String
    let isDisabled: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isDisabled ? AppColors.tertiaryText : AppColors.primaryText)
                .frame(width: 30, height: 28)
                .background {
                    RoundedRectangle(cornerRadius: AppSpacing.chipCorner, style: .continuous)
                        .fill(hovering && !isDisabled ? AppColors.controlFillStrong : Color.clear)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { hovering = $0 }
        .accessibilityLabel(accessibilityLabel)
    }
}

private final class FieldBoundsAnchor {
    weak var view: NSView?
}

private struct FieldBoundsAnchorView: NSViewRepresentable {
    let anchor: FieldBoundsAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        anchor.view = nsView
    }
}
