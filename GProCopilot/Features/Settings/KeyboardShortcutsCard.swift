import SwiftUI

/// 媒体键接管开关与自定义快捷键列表。
struct KeyboardShortcutsCard: View {
    @EnvironmentObject private var state: AppState
    @State private var isAdvancedSettingsPresented = false
    @State private var error: String?

    var body: some View {
        SettingsSurface {
            VStack(alignment: .leading, spacing: AppSpacing.md) {
                CardHeader(title: "键盘与快捷键", systemImage: "keyboard") {
                    HStack(spacing: AppSpacing.xs) {
                        if state.localCable == nil {
                            Button("+ 快捷键") {
                                do { try state.addCustomHotkey(); error = nil }
                                catch { self.error = error.localizedDescription }
                            }
                            .appButton()
                        }
                        if state.localCable == nil || state.connection.cableValues?.brightness != nil {
                            Button("高级") { isAdvancedSettingsPresented = true }
                                .appButton()
                        }
                    }
                    .fixedSize()
                }

                if state.localCable != nil {
                    if let values = state.connection.cableValues, values.brightness != nil || values.contrast != nil {
                        ControlToggle(title: "有线显示器全局快捷键",
                                      subtitle: "按住 Control + Option + Command，每次调整约 5%。",
                                      systemImage: "command", isOn: $state.cableKeysEnabled)
                        if state.cableKeysEnabled {
                            if values.brightness != nil {
                                SettingsRow(title: "亮度", systemImage: "sun.max") { Text("⌃⌥⌘ ↑ / ↓") }
                            }
                            if values.contrast != nil {
                                SettingsRow(title: "对比度", systemImage: "circle.lefthalf.filled") { Text("⌃⌥⌘ ← / →") }
                            }
                            if !state.input.unavailableCableKeys.isEmpty {
                                Text("未能注册的方向键  " + state.input.unavailableCableKeys.joined(separator: "  "))
                                    .font(AppTypography.cardSubtitle).foregroundStyle(AppColors.warning)
                            }
                        }
                        if values.brightness != nil {
                            CardDivider()
                            ControlToggle(title: "使用 Mac 亮度键",
                                          subtitle: "可在「高级」中选择作用屏幕和调节步长。",
                                          systemImage: "sun.max", isOn: $state.mediaBrightnessKeysEnabled)
                        }
                    } else {
                        Text("读取到亮度或对比度后，可设置对应的快捷键。")
                            .font(AppTypography.cardSubtitle).foregroundStyle(.secondary)
                    }
                } else {
                    mediaKeys
                    CardDivider()
                    customHotkeys
                }
            }
            .clipped()
        }
        .sheet(isPresented: $isAdvancedSettingsPresented) {
            MediaKeyAdvancedSettingsSheet()
                .presentationBackground(Color.clear)
        }
    }

    // MARK: - 媒体键

    private var mediaKeys: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            ControlToggle(title: "接管系统亮度键",
                          systemImage: "sun.max",
                          isOn: Binding(
                              get: { state.mediaBrightnessKeysEnabled },
                              set: { newValue in
                                  withAnimation(AppAnimation.disclosure) {
                                      state.mediaBrightnessKeysEnabled = newValue
                                  }
                              }))

            ControlToggle(title: "接管系统音量键",
                          systemImage: "speaker.wave.2",
                          isOn: Binding(
                              get: { state.mediaVolumeKeysEnabled },
                              set: { newValue in
                                  withAnimation(AppAnimation.disclosure) {
                                      state.mediaVolumeKeysEnabled = newValue
                                  }
                              }))
        }
    }

    // MARK: - 自定义快捷键

    @ViewBuilder
    private var customHotkeys: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            if state.customHotkeys.isEmpty {
                Text("暂无自定义快捷键")
                    .font(AppTypography.helper)
                    .foregroundStyle(AppColors.secondaryText)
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
