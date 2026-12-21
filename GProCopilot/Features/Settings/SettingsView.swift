import AppKit
import Combine
import SwiftUI

/// 连接、外观启动与快捷键设置，窄窗口采用单列布局。
struct SettingsView: View {
    @EnvironmentObject private var state: AppState
    @AppStorage(AppPreferenceKey.appearance) private var appearanceRaw = AppAppearance.system.rawValue
    @AppStorage(AppPreferenceKey.windowCloseBehavior) private var closeBehaviorRaw = WindowCloseBehavior.closeWindow.rawValue

    var body: some View {
        PageScrollView {
            PageHeader(title: "设置", subtitle: "设备连接、外观偏好与键盘快捷键")

            if state.shouldShowMediaKeyPermissionBanner {
                permissionBanner
                    .transition(.opacity)
            }

            OverviewPair {
                VStack(spacing: AppSpacing.lg) {
                    MonitorConnectionCard(showsDeviceInformation: true)
                    UpdateCard()
                }
            } right: {
                VStack(spacing: AppSpacing.lg) {
                    appearanceCard
                    KeyboardShortcutsCard()
                    logCard
                }
            }
        }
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

    // MARK: - 外观与启动

    private var appearanceCard: some View {
        GlassCard {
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
                    subtitle: "仅关闭窗口时应用会在菜单栏后台运行",
                    systemImage: "xmark.square",
                    options: Self.closeBehaviorOptions,
                    selection: closeBehaviorSelectionBinding
                )

                CardDivider()

                ControlToggle(
                    title: "登录时自动启动",
                    subtitle: "登录后自动启动 GPro Copilot",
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

                ControlToggle(
                    title: "连接时恢复上次亮度与音量",
                    subtitle: "仅在显示器接入本机时生效，开启亮度跟随时背光由曲线接管",
                    systemImage: "arrow.counterclockwise.circle",
                    isOn: $state.restoreOnConnect
                )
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
