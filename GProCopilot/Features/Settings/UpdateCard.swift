import SwiftUI

/// 设置页的应用更新卡片：自动检查开关、手动检查与忽略/下载入口。
struct UpdateCard: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: AppSpacing.md) {
                CardHeader(title: "应用更新", systemImage: "arrow.triangle.2.circlepath") {
                    StatusPill(text: "v\(state.currentAppVersion)", level: .neutral)
                }

                ControlToggle(
                    title: "自动检查更新",
                    subtitle: "启动时每 24 小时静默检查一次稳定版",
                    systemImage: "clock.arrow.circlepath",
                    isOn: state.autoCheckForUpdatesBinding
                )

                CardDivider()

                SettingsRow(
                    title: "手动检查更新",
                    subtitle: manualCheckSubtitle,
                    systemImage: "arrow.triangle.2.circlepath"
                ) {
                    checkButton
                }

                statusContent
            }
        }
    }

    private var isChecking: Bool {
        state.updateState == .checking
    }

    private var manualCheckSubtitle: String {
        switch state.updateState {
        case .idle:
            return "当前版本 v\(state.currentAppVersion)"
        case .checking:
            return "正在检查 GitHub Releases…"
        case .upToDate:
            return "当前已是最新版本"
        case .available(let info):
            return "发现新版本 \(info.tagName)"
        case .failed:
            return "检查失败，请稍后重试"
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
        switch state.updateState {
        case .idle, .checking, .upToDate:
            EmptyView()
        case .available(let info):
            availableContent(info)
        case .failed(let message):
            StatusBanner(title: "检查更新失败", message: message, level: .error)
        }
    }

    private func availableContent(_ info: AppReleaseInfo) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.sm) {
            HStack(spacing: AppSpacing.xs) {
                Text("发现新版本")
                    .font(AppTypography.controlLabel)
                    .foregroundStyle(AppColors.primaryText)
                StatusPill(text: "v\(info.version)", level: .info)
            }

            let notes = info.body.trimmingCharacters(in: .whitespacesAndNewlines)
            if !notes.isEmpty {
                ScrollView {
                    Text(notes)
                        .font(AppTypography.helper)
                        .foregroundStyle(AppColors.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, maxHeight: 140)
                .padding(AppSpacing.xs)
                .background(
                    AppColors.controlFill,
                    in: RoundedRectangle(cornerRadius: AppSpacing.chipCorner, style: .continuous)
                )
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: AppSpacing.xs) {
                    downloadButton
                    ignoreButton
                }
                VStack(alignment: .leading, spacing: AppSpacing.xs) {
                    downloadButton
                    ignoreButton
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var downloadButton: some View {
        Button("前往下载") {
            state.openUpdateDownload()
        }
        .appButton(prominent: true)
    }

    private var ignoreButton: some View {
        Button("忽略此版本") {
            state.ignoreAvailableUpdate()
        }
        .appButton()
    }
}
