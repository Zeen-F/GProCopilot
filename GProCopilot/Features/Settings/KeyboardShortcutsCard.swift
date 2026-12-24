import SwiftUI

/// 媒体键接管开关与自定义快捷键列表。
struct KeyboardShortcutsCard: View {
    @EnvironmentObject private var state: AppState
    @State private var error: String?

    var body: some View {
        SettingsSurface {
            VStack(alignment: .leading, spacing: AppSpacing.md) {
                CardHeader(title: "键盘与快捷键", systemImage: "keyboard") {
                    if state.localCable == nil {
                        Button("添加快捷键", systemImage: "plus") {
                            do { try state.addCustomHotkey(); error = nil }
                            catch { self.error = error.localizedDescription }
                        }
                        .appButton()
                    }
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
                                          subtitle: "仅在指针位于所选外接屏时生效。需授予辅助功能权限。",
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
        }
    }

    // MARK: - 媒体键

    private var mediaKeys: some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            ControlToggle(title: "亮度键控制显示器背光",
                          systemImage: "sun.max",
                          isOn: $state.mediaBrightnessKeysEnabled,
                          isEnabled: !state.brightness.isActive)

            if state.brightness.isActive {
                Text("已由内建屏亮度跟随接管")
                    .font(AppTypography.helper)
                    .foregroundStyle(AppColors.tertiaryText)
                    .padding(.leading, 25)
            }

            ControlToggle(title: "音量键控制显示器音量",
                          systemImage: "speaker.wave.2",
                          isOn: $state.mediaVolumeKeysEnabled)

            Text("自动匹配当前显示器与音频输出，使用系统默认 16 档步长。")
                .font(AppTypography.helper)
                .foregroundStyle(AppColors.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 25)
        }
    }

    // MARK: - 自定义快捷键

    @ViewBuilder
    private var customHotkeys: some View {
        if state.customHotkeys.isEmpty {
            Text("未配置自定义快捷键。可按需添加精密控光或氛围灯的快捷切换。")
                .font(AppTypography.helper)
                .foregroundStyle(AppColors.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        ForEach(state.customHotkeys) { binding in
            VStack(alignment: .leading, spacing: AppSpacing.xs) {
                HStack(spacing: AppSpacing.sm) {
                    actionPicker(binding)
                    deleteButton(binding)
                }
                recorder(binding)
            }
        }
        if let error {
            StatusBanner(title: error, level: .warning)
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
        .frame(maxWidth: .infinity)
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
    }

    private func deleteButton(_ binding: ShortcutBinding) -> some View {
        Button(role: .destructive) { state.removeCustomHotkey(id: binding.id) } label: {
            Image(systemName: "trash")
        }
        .appButton()
        .help("删除快捷键")
    }
}
