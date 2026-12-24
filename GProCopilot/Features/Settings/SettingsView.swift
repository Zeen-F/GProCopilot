import AppKit
import Combine
import SwiftUI

/// 连接、外观启动与快捷键设置，窄窗口采用单列布局。
struct SettingsView: View {
    @EnvironmentObject private var state: AppState
    @AppStorage(AppPreferenceKey.appearance) private var appearanceRaw = AppAppearance.system.rawValue
    @AppStorage(AppPreferenceKey.windowCloseBehavior) private var closeBehaviorRaw = WindowCloseBehavior.closeWindow.rawValue

    var body: some View {
        ScrollViewReader { scroll in
            settingsPage
                .task(id: state.pendingSettingsSection) {
                    guard let section = state.pendingSettingsSection else { return }
                    // The target card is below the fold in the single-column layout.
                    await Task.yield()
                    guard !Task.isCancelled, state.activeNativePage == .settings,
                          state.pendingSettingsSection == section else { return }
                    scroll.scrollTo(section, anchor: section == .keyboard ? .center : .top)
                    state.pendingSettingsSection = nil
                }
        }
    }

    private var settingsPage: some View {
        PageScrollView {
            if state.localCable != nil {
                Text("设置").font(AppTypography.pageTitle).accessibilityAddTraits(.isHeader)
            } else {
                PageHeader(title: "设置", subtitle: "设备连接、外观偏好与键盘快捷键")
            }

            if state.shouldShowMediaKeyPermissionBanner {
                permissionBanner
                    .transition(.opacity.combined(with: .move(edge: .top)))
            } else if state.shouldShowLimitedAccessBackendWarning {
                limitedAccessBackendWarning
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            OverviewPair {
                VStack(spacing: AppSpacing.lg) {
                    MonitorConnectionCard(showsDeviceInformation: true)
                        .id(AppState.SettingsSection.connection)
                    UpdateCard()
                }
            } right: {
                VStack(spacing: AppSpacing.lg) {
                    appearanceCard
                    KeyboardShortcutsCard()
                        .id(AppState.SettingsSection.keyboard)
                    logCard
                }
            }
        }
        .animation(AppAnimation.disclosure, value: state.shouldShowMediaKeyPermissionBanner)
        .animation(AppAnimation.disclosure, value: state.shouldShowLimitedAccessBackendWarning)
        .onAppear { state.refreshAutostartStatus() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            state.refreshAutostartStatus()
        }
        .onDisappear { state.clearLogExportFeedback() }
    }

    // MARK: - 运行日志

    private var logCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: AppSpacing.md) {
                SettingsRow(
                    title: "运行日志",
                    systemImage: "doc.text"
                ) {
                    Button {
                        state.exportLogReport()
                    } label: {
                        HStack(spacing: AppSpacing.xs) {
                            if state.isExportingLogReport {
                                ProgressView().controlSize(.small)
                            }
                            Text(state.isExportingLogReport ? "导出中…" : "导出日志…")
                        }
                    }
                    .appButton(prominent: false)
                    .disabled(state.isExportingLogReport)
                    .fixedSize()
                }

                if let error = state.logExportError {
                    StatusBanner(title: "导出运行日志失败", message: error, level: .error)
                } else if let url = state.lastLogExportURL {
                    StatusBanner(
                        title: "运行日志已导出",
                        message: url.lastPathComponent,
                        level: .success,
                        secondaryActionTitle: "在 Finder 中显示",
                        secondaryAction: {
                            NSWorkspace.shared.activateFileViewerSelecting([url])
                            state.clearLogExportFeedback()
                        })
                }
            }
        }
    }

    // MARK: - 权限引导

    private var permissionBanner: some View {
        let guide = MediaKeyPermissionGuide.current
        return StatusBanner(
            title: guide.title, message: guide.message, level: .warning,
            secondaryActionTitle: "重新检测",
            secondaryAction: {
                withAnimation(AppAnimation.disclosure) {
                    state.refreshMediaKeyPermissionStatus(userInitiated: true)
                }
            },
            actionTitle: "打开系统设置", action: { state.requestMediaKeyPermission() })
    }

    private var limitedAccessBackendWarning: some View {
        StatusBanner(
            title: "免权限模式后端不可用",
            message: "HID 映射组件不可用，媒体键暂无法接管。可切换到完整权限模式重试。",
            level: .warning,
            actionTitle: "切换到完整权限模式",
            action: {
                withAnimation(AppAnimation.disclosure) {
                    state.setMediaKeyCaptureMode(.fullAccess)
                }
            })
    }

    // MARK: - 外观与启动

    private var appearanceCard: some View {
        SettingsSurface {
            VStack(alignment: .leading, spacing: AppSpacing.md) {
                CardHeader(title: "外观与启动", systemImage: "paintbrush")

                ControlPicker(
                    title: "应用主题",
                    systemImage: "circle.lefthalf.filled",
                    options: Self.appearanceOptions,
                    selection: appearanceSelectionBinding
                )

                ControlPicker(
                    title: "关闭主窗口时",
                    systemImage: "xmark.square",
                    options: Self.closeBehaviorOptions,
                    selection: closeBehaviorSelectionBinding
                )

                CardDivider()

                ControlToggle(
                    title: "登录时自动启动",
                    systemImage: "arrow.clockwise.circle",
                    isOn: Binding(get: { state.isAutostartEnabled },
                                  set: { value in state.setAutostart(value) })
                )

                if case .requiresApproval = state.autostartStatus {
                    StatusBanner(
                        title: "需要在系统设置中允许 GPro Copilot 登录时打开",
                        message: "请在“系统设置 → 通用 → 登录项与扩展”中允许 GPro Copilot。",
                        level: .warning,
                        actionTitle: "打开系统设置",
                        action: { state.openLoginItemsSettings() }
                    )
                } else if case .failed(let message) = state.autostartStatus {
                    StatusBanner(
                        title: "登录时自动启动设置失败",
                        message: message,
                        level: .error
                    )
                }

                if state.localCable == nil {
                    ControlToggle(
                        title: "连接时恢复上次亮度与音量",
                        systemImage: "arrow.counterclockwise.circle",
                        isOn: $state.restoreOnConnect
                    )
                }
            }
        }
    }

    private static let appearanceOptions: [LabeledOption<Int>] =
        AppAppearance.allCases.enumerated().map { LabeledOption(label: $1.displayName, value: $0) }

    private static let closeBehaviorOptions: [LabeledOption<Int>] =
        WindowCloseBehavior.allCases.enumerated().map { LabeledOption(label: $1.displayName, value: $0) }

    private var appearanceSelectionBinding: Binding<Int> {
        Binding(
            get: {
                let current = AppAppearance(rawValue: appearanceRaw) ?? .system
                return AppAppearance.allCases.firstIndex(of: current) ?? 0
            },
            set: { index in
                guard AppAppearance.allCases.indices.contains(index) else { return }
                let value = AppAppearance.allCases[index]
                appearanceRaw = value.rawValue
                value.apply()
            }
        )
    }

    private var closeBehaviorSelectionBinding: Binding<Int> {
        Binding(
            get: {
                let current = WindowCloseBehavior(rawValue: closeBehaviorRaw) ?? .closeWindow
                return WindowCloseBehavior.allCases.firstIndex(of: current) ?? 0
            },
            set: { index in
                guard WindowCloseBehavior.allCases.indices.contains(index) else { return }
                closeBehaviorRaw = WindowCloseBehavior.allCases[index].rawValue
            }
        )
    }
}

/// Use the same contrast and insets as the rest of the wired interface.
struct SettingsSurface<Content: View>: View {
    @EnvironmentObject private var state: AppState
    @ViewBuilder var content: Content

    var body: some View {
        if state.localCable == nil {
            GlassCard { content }
        } else {
            CablePanel { content }
        }
    }
}
