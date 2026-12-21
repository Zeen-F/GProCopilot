import AppKit
import SwiftUI

private let mediaKeyRowIndent: CGFloat = 25
private let mediaKeyTargetRowHeight: CGFloat = 36
private let mediaKeyStepRowHeight: CGFloat = 34

/// 媒体键接管开关与自定义快捷键列表。
struct KeyboardShortcutsCard: View {
    @EnvironmentObject private var state: AppState
    @State private var error: String?

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: AppSpacing.md) {
                CardHeader(title: "键盘与快捷键", systemImage: "keyboard") {
                    Button("添加快捷键", systemImage: "plus") {
                        do { try state.addCustomHotkey(); error = nil }
                        catch { self.error = error.localizedDescription }
                    }
                    .appButton()
                }

                mediaKeys

                CardDivider()

                customHotkeys
            }
            .clipped()
        }
    }

    // MARK: - 媒体键

    private var mediaKeys: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            VStack(alignment: .leading, spacing: 0) {
                ControlToggle(title: "亮度键控制显示器背光",
                              systemImage: "sun.max",
                              isOn: Binding(
                                  get: { state.mediaBrightnessKeysEnabled },
                                  set: { newValue in
                                      withAnimation(AppAnimation.disclosure) {
                                          state.mediaBrightnessKeysEnabled = newValue
                                      }
                                  }))

                stepContainer(isExpanded: state.mediaBrightnessKeysEnabled,
                              height: mediaKeyTargetRowHeight + mediaKeyStepRowHeight) {
                    VStack(alignment: .leading, spacing: 0) {
                        MediaKeyTargetRow(mode: $state.mediaBrightnessTargetMode,
                                          isEnabled: !state.brightness.isActive)
                        MediaKeyStepRow(subject: "背光",
                                        step: $state.mediaBrightnessStep,
                                        isExpanded: state.mediaBrightnessKeysEnabled)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                ControlToggle(title: "音量键控制显示器音量",
                              systemImage: "speaker.wave.2",
                              isOn: Binding(
                                  get: { state.mediaVolumeKeysEnabled },
                                  set: { newValue in
                                      withAnimation(AppAnimation.disclosure) {
                                          state.mediaVolumeKeysEnabled = newValue
                                      }
                                  }))

                stepContainer(isExpanded: state.mediaVolumeKeysEnabled, height: mediaKeyStepRowHeight) {
                    MediaKeyStepRow(subject: "音量",
                                    step: $state.mediaVolumeStep,
                                    isExpanded: state.mediaVolumeKeysEnabled)
                }
            }
        }
    }

    private func stepContainer<Content: View>(isExpanded: Bool,
                                              height: CGFloat,
                                              @ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(height: height, alignment: .top)
            .frame(height: isExpanded ? height : 0, alignment: .top)
            .clipped()
            .opacity(isExpanded ? 1 : 0)
            .disabled(!isExpanded)
            .allowsHitTesting(isExpanded)
            .accessibilityHidden(!isExpanded)
    }

    // MARK: - 自定义快捷键

    @ViewBuilder
    private var customHotkeys: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            if state.customHotkeys.isEmpty {
                Text("未配置自定义快捷键。可按需添加精密控光或氛围灯的快捷切换。")
                    .font(AppTypography.helper)
                    .foregroundStyle(AppColors.secondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(state.customHotkeys) { binding in
                hotkeyRow(binding)
            }
            if let error {
                StatusBanner(title: error, level: .warning)
            }
        }
    }

    private func hotkeyRow(_ binding: ShortcutBinding) -> some View {
        HStack(spacing: AppSpacing.sm) {
            actionPicker(binding)
            recorder(binding)
            deleteButton(binding)
        }
        .padding(.horizontal, AppSpacing.sm)
        .padding(.vertical, AppSpacing.xs)
        .background {
            RoundedRectangle(cornerRadius: AppSpacing.controlCorner, style: .continuous)
                .fill(AppColors.controlFill)
        }
        .overlay {
            RoundedRectangle(cornerRadius: AppSpacing.controlCorner, style: .continuous)
                .strokeBorder(AppColors.subtleStroke, lineWidth: 1)
        }
    }

    private func actionPicker(_ binding: ShortcutBinding) -> some View {
        Picker("动作", selection: Binding(get: { binding.action }, set: { action in
            var updated = binding
            updated.action = action
            do { try state.updateCustomHotkey(updated); error = nil }
            catch { self.error = error.localizedDescription }
        })) {
            ForEach(ShortcutAction.allCases) { Text($0.label).tag($0) }
        }
        .labelsHidden()
        .lineLimit(1)
        .truncationMode(.tail)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func recorder(_ binding: ShortcutBinding) -> some View {
        ShortcutCaptureButton(modifier: binding.modifier, key: binding.key) { modifier, key in
            do {
                try state.recordCustomHotkey(id: binding.id, modifier: modifier, key: key)
                error = nil
                return nil
            } catch {
                return error.localizedDescription
            }
        }
        .frame(maxWidth: 180, alignment: .trailing)
    }

    private func deleteButton(_ binding: ShortcutBinding) -> some View {
        Button(role: .destructive) { state.removeCustomHotkey(id: binding.id) } label: {
            Image(systemName: "trash")
                .foregroundStyle(AppColors.secondaryText)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .help("删除快捷键")
    }
}

private struct MediaKeyTargetRow: View {
    @Binding var mode: BrightnessKeyTargetMode
    let isEnabled: Bool

    var body: some View {
        HStack(spacing: AppSpacing.xs) {
            Text("作用屏幕")
                .font(AppTypography.helper)
                .foregroundStyle(AppColors.secondaryText)
            Spacer(minLength: AppSpacing.xs)
            ControlMenuPicker(options: BrightnessKeyTargetMode.allCases.map {
                LabeledOption(label: $0.label, value: $0)
            },
                              selection: $mode,
                              isEnabled: isEnabled,
                              accessibilityLabel: "作用屏幕",
                              accessibilityValue: mode.label)
        }
        .padding(.leading, mediaKeyRowIndent)
        .padding(.top, AppSpacing.xs)
        .frame(height: mediaKeyTargetRowHeight, alignment: .bottom)
        .opacity(isEnabled ? 1 : 0.55)
        .help(isEnabled ? "选择亮度键作用的屏幕"
                        : "亮度跟随开启时由内建屏幕统一控制并同步外接屏")
    }
}

private struct MediaKeyStepRow: View {
    let subject: String
    @Binding var step: Int
    let isExpanded: Bool
    @State private var draft: String
    @State private var mouseMonitor: Any?
    @State private var fieldAnchor = FieldBoundsAnchor()
    @FocusState private var isFocused: Bool

    init(subject: String, step: Binding<Int>, isExpanded: Bool) {
        self.subject = subject
        self._step = step
        self.isExpanded = isExpanded
        self._draft = State(initialValue: step.wrappedValue == 0 ? "" : "\(step.wrappedValue)")
    }

    var body: some View {
        HStack(spacing: AppSpacing.xs) {
            Text("调节步长")
                .font(AppTypography.helper)
                .foregroundStyle(AppColors.secondaryText)
            Spacer(minLength: AppSpacing.xs)
            ZStack(alignment: .trailing) {
                TextField("", text: $draft)
                    .appCompactField(isFocused: isFocused)
                    .frame(width: AppControlWidth.value)
                    .multilineTextAlignment(.trailing)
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
                    .accessibilityValue(step == 0 ? "系统默认 16 档（约 6%）" : "\(step)%")
                if draft.isEmpty {
                    Text("6")
                        .font(AppTypography.controlValue)
                        .foregroundStyle(AppColors.tertiaryText)
                        .padding(.trailing, AppSpacing.xs)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
        }
        .padding(.leading, mediaKeyRowIndent)
        .padding(.top, AppSpacing.xs)
        .frame(height: mediaKeyStepRowHeight, alignment: .bottom)
        .help("按一下增减该数值（1–100）；留空或输入 0 恢复默认")
        .accessibilityElement(children: .contain)
        .onChange(of: isExpanded) { _, expanded in
            guard !expanded else { return }
            isFocused = false
            stopMouseMonitor()
        }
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
        _ = NSApp.keyWindow?.makeFirstResponder(nil)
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
