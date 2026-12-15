import SwiftUI

/// 设置页的应用更新卡片：展示当前版本、手动检查与忽略/下载入口。
struct UpdateCard: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: AppSpacing.md) {
                CardHeader(title: "应用更新", systemImage: "arrow.triangle.2.circlepath") {
                    StatusPill(text: "v\(state.currentAppVersion)", level: .neutral)
                }

                HStack(spacing: AppSpacing.sm) {
                    Text("通过 GitHub Releases 检查稳定版本更新")
                        .font(AppTypography.helper)
                        .foregroundStyle(AppColors.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: AppSpacing.sm)
                    checkButton
                }

                statusContent
            }
        }
    }

    private var isChecking: Bool {
        state.updateState == .checking
    }

    private var checkButton: some View {
        Button {
            state.checkForUpdates(userInitiated: true)
        } label: {
            HStack(spacing: AppSpacing.xs) {
                if isChecking {
                    ProgressView().controlSize(.small)
                }
                Text(isChecking ? "正在检查…" : "检查更新")
            }
        }
        .appButton(prominent: false)
        .disabled(isChecking)
        .fixedSize()
    }

    @ViewBuilder
    private var statusContent: some View {
        switch state.updateState {
        case .idle, .checking:
            EmptyView()
        case .upToDate:
            StatusBanner(title: "已是最新版本", level: .success)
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
                .frame(maxHeight: 140)
                .padding(AppSpacing.xs)
                .background(
                    AppColors.controlFill,
                    in: RoundedRectangle(cornerRadius: AppSpacing.chipCorner, style: .continuous)
                )
            }

            HStack(spacing: AppSpacing.xs) {
                Button("前往下载") {
                    state.openUpdateDownload()
                }
                .appButton(prominent: true)

                Button("忽略此版本") {
                    state.ignoreAvailableUpdate()
                }
                .appButton()
            }
        }
    }
}
