import SwiftUI

struct AppSidebar: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.windowLayoutClass) private var layoutClass
    @Binding var selection: NativePage?

    @State private var footerHovering = false

    var body: some View {
        ZStack {
            AppSidebarBackground()

            VStack(alignment: .leading, spacing: 0) {
                deviceHeader
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 14)

                CableDisplayPicker()
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        if state.localCable != nil {
                            ForEach([NativePage.overview, .picture, .audio]) { page in
                                row(page)
                            }
                            Divider().padding(.horizontal, 9).padding(.vertical, 10)
                            if selection == .automation || !state.presetConfiguration.profiles.isEmpty
                                || !state.presetConfiguration.rules.isEmpty {
                                row(.automation)
                            }
                            row(.settings)
                        } else {
                            ForEach(NativePageSection.allCases) { section in
                                if section != .control {
                                    Text(section.title)
                                        .font(AppTypography.sectionLabel)
                                        .foregroundStyle(AppColors.tertiaryText)
                                        .padding(.leading, 10)
                                        .padding(.top, 18)
                                        .padding(.bottom, 6)
                                }
                                ForEach(section.pages) { page in row(page) }
                            }
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 12)
                }
                .scrollIndicators(.hidden)
                .frame(maxHeight: .infinity)

                connectionFooter
                    .padding(.horizontal, 10)
                    .padding(.vertical, 12)
            }
        }
        .navigationSplitViewColumnWidth(
            min: sidebarWidths.min,
            ideal: sidebarWidths.ideal,
            max: sidebarWidths.max
        )
    }

    private func row(_ page: NativePage) -> some View {
        SidebarRow(
            page: page,
            selected: selection == page,
            enabled: state.canOpenPage(page),
            showsUpdateDot: page == .settings && state.hasUnignoredUpdate
        ) {
            selection = page
        }
        .help(state.canOpenPage(page) ? page.title : "请先连接显示器。")
        .padding(.vertical, state.localCable == nil ? 0 : 2)
    }

    private var sidebarWidths: (min: CGFloat, ideal: CGFloat, max: CGFloat) {
        switch layoutClass {
        case .compact:
            return (AppSpacing.sidebarCompactMinWidth,
                    AppSpacing.sidebarCompactIdealWidth,
                    AppSpacing.sidebarCompactMaxWidth)
        case .regular, .expanded:
            return (AppSpacing.sidebarMinWidth,
                    AppSpacing.sidebarIdealWidth,
                    AppSpacing.sidebarMaxWidth)
        }
    }

    private var deviceHeader: some View {
        HStack(spacing: AppSpacing.sm) {
            if state.localCable != nil {
                CableMonitorArt(width: 39).frame(height: 39)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    AppColors.accent.opacity(0.18),
                                    AppColors.accent.opacity(0.07)
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Image(systemName: "display")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(AppColors.accent)
                }
                .frame(width: 36, height: 36)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(state.displayName)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(AppColors.primaryText)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Text(state.monitorModelSubtitle)
                    .font(AppTypography.helper)
                    .foregroundStyle(AppColors.secondaryText)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var connectionFooter: some View {
        Button {
            state.showSettingsSection(.connection)
        } label: {
            HStack(spacing: AppSpacing.xs) {
                DeviceStatusIndicator(level: connectionLevel, text: connectionText)
                Spacer(minLength: AppSpacing.xs)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(AppColors.tertiaryText)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(footerHovering ? AppColors.controlFill : Color.clear)
            }
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .onHover { footerHovering = $0 }
        .help("打开设备与连接")
        .animation(.easeOut(duration: 0.12), value: footerHovering)
    }

    private var connectionLevel: AppStatusLevel {
        if state.isConnected {
            return state.isMonitorAttachedToMac ? .success : .warning
        }
        switch state.connectionStatus {
        case .connecting: return .warning
        case .connected: return .success
        case .disconnected:
            if state.localCable == nil { return .neutral }
            return state.connection.cableValues?.hasReadings == false ? .warning : .success
        }
    }

    private var connectionText: String {
        if state.isConnected {
            return state.isMonitorAttachedToMac ? "显示器已连接" : "显示器未挂到本机"
        }
        switch state.connectionStatus {
        case .disconnected:
            if state.localCable == nil { return "未连接" }
            if state.connection.cableValues?.hasReadings == false { return "已连接 · 无读数" }
            return "有线连接 · DDC/CI"
        case .connecting: return "连接中"
        case .connected: return "已连接"
        }
    }
}

private struct SidebarRow: View {
    let page: NativePage
    let selected: Bool
    let enabled: Bool
    let showsUpdateDot: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button {
            if enabled { action() }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: page.icon)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 18)
                Text(page.title)
                    .font(.system(size: 13, weight: selected ? .medium : .regular))
                Spacer(minLength: 0)
                if showsUpdateDot {
                    Circle()
                        .fill(selected ? Color.white.opacity(0.9) : AppColors.accent)
                        .frame(width: 6, height: 6)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .foregroundStyle(
                selected
                    ? AppColors.accent
                    : (enabled ? AppColors.secondaryText : AppColors.tertiaryText.opacity(0.55))
            )
            .background {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(
                        selected
                            ? AppColors.selectionFill
                            : (hovering && enabled ? AppColors.controlFill : Color.clear)
                    )
            }
            .contentShape(RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: selected)
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}
