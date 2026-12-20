import SwiftUI

/// 设置页的应用更新卡片：自动检查开关、手动检查与更新详情入口。
struct UpdateCard: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        SettingsSurface {
            VStack(alignment: .leading, spacing: AppSpacing.md) {
                CardHeader(title: "应用更新", systemImage: "arrow.triangle.2.circlepath") {
                    StatusPill(text: "v\(state.currentAppVersion)", level: .neutral)
                }

                ControlToggle(
                    title: "自动检查更新",
                    systemImage: "clock.arrow.circlepath",
                    isOn: state.autoCheckForUpdatesBinding
                )

                CardDivider()

                SettingsRow(
                    title: "手动检查更新",
                    subtitle: manualCheckSubtitle,
                    systemImage: "arrow.triangle.2.circlepath"
                ) {
                    actionControl
                }

                statusContent
            }
        }
    }

    private var isChecking: Bool {
        state.updateState == .checking
    }

    private var manualCheckSubtitle: String? {
        switch state.updateState {
        case .idle:
            return nil
        case .checking:
            return "正在检查"
        case .upToDate:
            return "当前已是最新版本"
        case .available(let info):
            return "发现新版本 \(info.tagName)"
        case .downloading(_, let progress):
            return "正在下载更新 \(Int(progress * 100))%"
        case .installing:
            return "正在安装更新"
        case .failed:
            return "更新失败"
        }
    }

    @ViewBuilder
    private var actionControl: some View {
        switch state.updateState {
        case .available, .downloading:
            Button(state.updateState.isBusy ? "查看进度" : "查看更新") {
                state.presentReleaseNotes()
            }
            .appButton(prominent: false)
            .fixedSize()
        case .installing:
            HStack(spacing: AppSpacing.xs) {
                ProgressView().controlSize(.small)
                Text("正在安装更新").font(AppTypography.helper)
            }
        default:
            checkButton
        }
    }

    private var checkButton: some View {
        Button {
            state.checkForUpdates(userInitiated: true)
        } label: {
            HStack(spacing: AppSpacing.xs) {
                if isChecking {
                    ProgressView().controlSize(.small)
                }
                Text("检查更新")
            }
        }
        .appButton(prominent: false)
        .disabled(isChecking)
        .fixedSize()
    }

    @ViewBuilder
    private var statusContent: some View {
        if case .failed(let message) = state.updateState {
            StatusBanner(title: "应用更新失败", message: message, level: .error,
                         actionTitle: "前往 GitHub", action: { state.openReleasesPage() })
        }
    }
}
