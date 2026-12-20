import AppKit
import SwiftUI

/// 菜单栏快捷控制；设备操作继续统一经过 AppState → ControlPipeline。
struct AppMenuBarPanel: View {
    static let width: CGFloat = 340
    static let cornerRadius: CGFloat = 16

    @EnvironmentObject private var state: AppState
    @Environment(\.colorScheme) private var colorScheme
    /// 非激活 NSPanel 不在场景树中，由 StatusBarController 注入窗口操作。
    let onOpenMainWindow: () -> Void
    var onOpenSettings: (() -> Void)? = nil
    var onOpenAvailableUpdate: (() -> Void)? = nil
    /// 切源完成前不把目标源标成已选。
    @State private var selectedSourceValue: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            header
            if state.isConnected {
                brightnessSection
                volumeSection
                sourceSection
            } else if state.localCable != nil {
                CableMenuControls()
                    .modifier(MenuBarControlCard())
            } else {
                disconnectedPrompt
            }
            footer
        }
        .padding(11)
        .frame(width: Self.width)
        .onAppear {
            state.menuBarPanelVisible = true
            syncSelectedSource()
            refreshControls()
        }
        .onDisappear { state.menuBarPanelVisible = false }
        .onChange(of: state.isConnected) {
            syncSelectedSource()
            refreshControls()
        }
        .onChange(of: state.isSwitchingSource) { syncSelectedSource() }
        .onChange(of: state.snapshot.inputSource) { syncSelectedSource() }
        .onChange(of: state.snapshot.isDesktopSource) { syncSelectedSource() }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: AppSpacing.xs) {
            displayIcon(highlighted: state.isConnected || state.localCable != nil)
            VStack(alignment: .leading, spacing: 3) {
                Text(state.isConnected || state.localCable != nil ? state.displayName : "GPro Copilot")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(AppColors.primaryText)
                    .lineLimit(1)
                    .help(state.isConnected || state.localCable != nil ? state.displayName : "GPro Copilot")
                if let local = state.localCable {
                    Text((state.connection.cableValues?.source ?? local.identifier) + "  ·  DDC/CI")
                        .font(AppTypography.helper)
                        .foregroundStyle(AppColors.secondaryText)
                }
                if state.isConnected {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(AppColors.success)
                            .frame(width: 5.5, height: 5.5)
                            .accessibilityHidden(true)
                        Text(state.activeSource == "未知" ? "已连接" : "已连接 · \(state.activeSource)")
                            .font(AppTypography.helper)
                            .foregroundStyle(AppColors.secondaryText)
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
            Menu {
                if let updateVersion = availableUpdateVersion {
                    Button("发现新版本 v\(updateVersion)…", systemImage: "arrow.down.circle") {
                        openUpdateSettings()
                    }
                    Divider()
                }
                if state.isConnected {
                    Button("重新连接", systemImage: "arrow.clockwise") { state.restoreSavedMonitor() }
                        .disabled(state.savedMonitor == nil || isConnecting)
                }
                Button("打开设备设置", systemImage: "gearshape") { openDeviceSettings() }
                Button("检查更新…", systemImage: "arrow.triangle.2.circlepath") {
                    state.checkForUpdates(userInitiated: true)
                }
                .disabled(state.updateState == .checking)
                Divider()
                Button("退出 GPro Copilot", systemImage: "power") { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(AppColors.secondaryText)
                    .frame(width: 28, height: 28)
                    .contentShape(Circle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .frame(width: 28, height: 28, alignment: .center)
            .overlay(alignment: .topTrailing) {
                if state.hasUnignoredUpdate {
                    Circle()
                        .fill(AppColors.accent)
                        .frame(width: 6, height: 6)
                        .offset(x: -4, y: 4)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityLabel("更多操作")
            .help("更多操作")
        }
        .frame(minHeight: 32)
    }

    // MARK: - Brightness

    private var brightnessSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                sectionLabel("亮度")
                Spacer(minLength: AppSpacing.xs)
                brightnessSyncToggle
            }
            CapsuleSlider(
                title: "外接显示器亮度",
                systemImage: "display",
                range: 1...100,
                value: state.monitorBrightnessValue,
                isEnabled: state.monitorControlAllowed,
                onLiveChange: { value in
                    setBacklight(value, rampDurationMs: 0, live: true)
                },
                liveThrottleInterval: 0.04,
                onEditingBegan: { state.beginMonitorBacklightDrag() },
                onEditingEnded: { state.endMonitorBacklightDrag() },
                onDiscreteCommit: { value in
                    setBacklight(value, rampDurationMs: 240)
                }
            ) { value in
                setBacklight(value, rampDurationMs: 0)
            }
            if state.builtinBrightnessAvailable {
                CapsuleSlider(
                    title: "内建屏亮度",
                    systemImage: "laptopcomputer",
                    range: 0...100,
                    value: state.builtinBrightness.map { Int(($0 * 100).rounded()) },
                    onLiveChange: { value in
                        state.setBuiltinBrightness(Double(value) / 100, animated: false, live: true)
                    },
                    liveThrottleInterval: 0.04,
                    onEditingBegan: { state.beginBuiltinBrightnessDrag() },
                    onEditingEnded: { state.endBuiltinBrightnessDrag() },
                    onDiscreteCommit: { value in
                        state.setBuiltinBrightness(Double(value) / 100, animated: true)
                    }
                ) { value in
                    state.setBuiltinBrightness(Double(value) / 100, animated: false)
                }
            }
        }
        .modifier(MenuBarControlCard())
    }

    private var brightnessSyncToggle: some View {
        HStack(spacing: 2) {
            syncOption("跟随", enabled: true)
            syncOption("独立", enabled: false)
        }
        .padding(2)
        .background(MenuBarPalette.recessedControl(colorScheme), in: Capsule())
        .disabled(state.brightnessSync == nil || !state.monitorControlAllowed)
    }

    private func syncOption(_ title: String, enabled: Bool) -> some View {
        let selected = state.brightnessSyncEnabled == enabled
        return Button { state.brightnessSyncEnabled = enabled } label: {
            Text(title)
                .font(AppTypography.helper)
                .foregroundStyle(selected ? AppColors.primaryText : AppColors.secondaryText)
                .frame(width: 40, height: 20)
                .background(selected ? MenuBarPalette.selectedSegment(colorScheme) : .clear,
                            in: Capsule())
                .shadow(color: selected && colorScheme == .light
                            ? Color.black.opacity(0.08) : .clear,
                        radius: selected && colorScheme == .light ? 1 : 0,
                        y: selected && colorScheme == .light ? 0.5 : 0)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("亮度\(title)")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func setBacklight(_ value: Int, rampDurationMs: Int, live: Bool = false) {
        state.setPictureSlider(
            title: "背光", value: value, jniKey: "g_disp__disp_back_light",
            settingsKeys: ["picture_backlight", "xiaomi_picture_backlight"],
            rampDurationMs: rampDurationMs, debounceMs: 0, live: live)
    }

    // MARK: - Volume

    private var volumeSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            sectionLabel("音量")
            CapsuleSlider(
                title: "显示器音量",
                systemImage: state.monitorMuted == true ? "speaker.slash.fill" : "speaker.wave.2.fill",
                range: 0...100,
                value: state.monitorVolume,
                isEnabled: state.monitorControlAllowed,
                onIconTap: { state.setMonitorMuted(!(state.monitorMuted ?? false)) },
                iconAccessibilityLabel: state.monitorMuted == true ? "取消静音" : "静音",
                onLiveChange: { value in
                    state.setMonitorVolume(value, live: true)
                },
                liveThrottleInterval: 0.06,
                onEditingBegan: { state.beginMonitorVolumeDrag() },
                onEditingEnded: { state.endMonitorVolumeDrag() }
            ) { value in
                state.setMonitorVolume(value)
            }
        }
        .modifier(MenuBarControlCard())
    }

    // MARK: - Source

    private var sourceSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: AppSpacing.xs) {
                sectionLabel("信号源")
                if state.isDesktopSource {
                    Text("桌面")
                        .font(AppTypography.helper)
                        .foregroundStyle(AppColors.secondaryText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(AppColors.controlFillStrong, in: Capsule())
                }
                Spacer(minLength: 0)
                if state.isSwitchingSource { ProgressView().controlSize(.small) }
            }
            HStack(spacing: 6) {
                ForEach(menuBarSources) { option in
                    let selected = !state.isDesktopSource && option.value == selectedSourceValue
                    Button { selectSource(option) } label: {
                        HStack(spacing: 4) {
                            HardwarePortIcon(kind: portKind(for: option.value))
                            Text(option.label)
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(selected ? Color.white : AppColors.secondaryText)
                        .frame(maxWidth: .infinity)
                        .frame(height: 26)
                        .background(selected ? AppColors.accent : MenuBarPalette.neutralSurface(colorScheme),
                                    in: RoundedRectangle(cornerRadius: AppSpacing.chipCorner, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: AppSpacing.chipCorner))
                    }
                    .buttonStyle(.plain)
                    .disabled(state.isSwitchingSource || !state.canSwitchSource)
                    .accessibilityLabel("切换到 \(option.label)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .opacity(state.canSwitchSource ? 1 : 0.55)
            if let error = state.sourceSwitchError {
                Text(error)
                    .font(AppTypography.helper)
                    .foregroundStyle(AppColors.error)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .modifier(MenuBarControlCard())
    }

    private func portKind(for value: Int) -> HardwarePortShape.Kind {
        switch value {
        case 29: return .displayPort
        case 30: return .usbC
        default: return .hdmi
        }
    }

    private var menuBarSources: [LabeledOption<Int>] {
        [23, 24, 29, 30].compactMap { value in
            ControlOptionCatalog.Source.all.first { $0.value == value }
        }
    }

    private func selectSource(_ option: LabeledOption<Int>) {
        guard option.value != selectedSourceValue || state.isDesktopSource,
              !state.isSwitchingSource, state.canSwitchSource else { return }
        state.setSource(option.value)
    }

    private func syncSelectedSource() {
        guard !state.isSwitchingSource else { return }
        selectedSourceValue = state.isDesktopSource ? nil : state.snapshot.inputSource
    }

    // MARK: - Disconnected

    private var isConnecting: Bool {
        state.isMonitorSetupInProgress || state.connectionStatus == .connecting
    }

    private var disconnectedPrompt: some View {
        VStack(spacing: AppSpacing.sm) {
            VStack(spacing: AppSpacing.xs) {
                Text("显示器未连接")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(AppColors.primaryText)
                Text(disconnectedSubtitle)
                    .font(AppTypography.helper)
                    .foregroundStyle(!isConnecting && state.monitorSetupError != nil
                                     ? AppColors.error : AppColors.secondaryText)
                    .lineLimit(2)
                    .help(disconnectedSubtitle)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button {
                if state.savedMonitor != nil { state.restoreSavedMonitor() }
                else { openDeviceSettings() }
            } label: {
                HStack(spacing: AppSpacing.xs) {
                    if isConnecting { ProgressView().controlSize(.small).tint(.white) }
                    Text(connectionActionTitle)
                        .font(AppTypography.controlLabel)
                }
                .padding(.horizontal, 18)
                .frame(minWidth: 120, minHeight: 32)
                .foregroundStyle(Color.white)
                .background(AppColors.accent, in: RoundedRectangle(cornerRadius: AppSpacing.chipCorner))
                .contentShape(RoundedRectangle(cornerRadius: AppSpacing.chipCorner))
            }
            .buttonStyle(MenuBarPrimaryButtonStyle())
            .accessibilityLabel(connectionActionTitle)
            .disabled(isConnecting)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, AppSpacing.xs)
        .modifier(MenuBarControlCard())
    }

    private var connectionActionTitle: String {
        if isConnecting { return "正在连接…" }
        return state.savedMonitor != nil ? "重新连接" : "打开设备设置"
    }

    private var disconnectedSubtitle: String {
        Self.disconnectedSubtitle(savedMonitor: state.savedMonitor, error: state.monitorSetupError,
                                  isConnecting: isConnecting)
    }

    static func disconnectedSubtitle(savedMonitor: SavedMonitor?, error: String?, isConnecting: Bool) -> String {
        if !isConnecting, let error { return error }
        guard let saved = savedMonitor else { return "连接显示器后，即可使用快捷控制功能" }
        let name = saved.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        return "上次连接：\(name.flatMap { $0.isEmpty ? nil : $0 } ?? saved.host)"
    }

    // MARK: - Footer / helpers

    private var footer: some View {
        Button(action: onOpenMainWindow) {
            HStack(spacing: 6) {
                Image(systemName: "switch.2")
                    .font(.system(size: 12))
                    .foregroundStyle(AppColors.secondaryText)
                    .accessibilityHidden(true)
                Text("打开主窗口")
                    .font(AppTypography.helper)
            }
            .foregroundStyle(AppColors.secondaryText)
            .frame(maxWidth: .infinity)
            .frame(height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("打开主窗口")
        .help("打开主窗口")
    }

    private func displayIcon(highlighted: Bool = false) -> some View {
        Image(systemName: "display")
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(highlighted ? AppColors.accent : AppColors.secondaryText)
            .frame(width: 32, height: 32)
            .background(highlighted
                            ? AppColors.accent.opacity(0.14)
                            : MenuBarPalette.neutralSurface(colorScheme),
                        in: RoundedRectangle(cornerRadius: AppSpacing.controlCorner, style: .continuous))
            .accessibilityHidden(true)
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(AppTypography.controlLabel)
            .foregroundStyle(AppColors.primaryText)
    }

    private func openDeviceSettings() {
        if let onOpenSettings {
            onOpenSettings()
        } else {
            state.navigate(to: .settings)
            onOpenMainWindow()
        }
    }

    private var availableUpdateVersion: String? {
        guard state.hasUnignoredUpdate,
              case .available(let info) = state.updateState else {
            return nil
        }
        return info.version
    }

    private func openUpdateSettings() {
        if let onOpenAvailableUpdate {
            onOpenAvailableUpdate()
        } else {
            state.navigate(to: .settings)
            onOpenMainWindow()
            state.presentReleaseNotes()
        }
    }

    private func refreshControls() {
        guard state.isConnected else { return }
        state.refreshPage("overview")
        state.refreshMonitorVolume()
    }
}

/// 禁用重连时保留蓝底与白字对比，进度反馈不随原生 plain 样式一起褪色。
private struct MenuBarPrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(configuration.isPressed ? 0.8 : 1)
    }
}

private struct MenuBarControlCard: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .padding(9)
            .background(MenuBarPalette.module(colorScheme),
                        in: RoundedRectangle(cornerRadius: AppSpacing.controlCorner, style: .continuous))
    }
}

/// 菜单栏局部色板；只服务本面板，不修改全局 AppColors / AppTypography / AppSpacing。
private enum MenuBarPalette {
    /// 半透明底随 `.popover` 毛玻璃透光，深色下明显亮于外层窗口。
    static func module(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.08) : Color.white.opacity(0.78)
    }

    /// 下沉的分段控件轨道，与滑块凹槽同层。
    static func recessedControl(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.black.opacity(0.28) : Color.black.opacity(0.09)
    }

    /// 中性选中态，避免与信号源的强调色竞争。
    static func selectedSegment(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.22) : Color.white
    }

    /// 未选中按钮与中性图标底板。
    static func neutralSurface(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.06)
    }
}
