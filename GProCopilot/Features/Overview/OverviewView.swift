import SwiftUI

struct OverviewView: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        if let monitor = state.localCable {
            CableOverview(monitor: monitor)
        } else {
            standardOverview
        }
    }

    private var standardOverview: some View {
        PageScrollView(spacing: AppSpacing.lg) {
            PageHeader(
                title: "概览",
                subtitle: "快速查看并调整您的显示器设置"
            )

            if !state.isConnected {
                MonitorConnectionCard()
            }

            if let error = state.pictureModeErrorMessage {
                StatusBanner(
                    title: "画面模式未生效",
                    message: error,
                    level: .warning,
                    actionTitle: "关闭",
                    action: state.dismissPictureModeError
                )
            }

            BrightnessVolumeCard()

            DisplayModeCard()

            OverviewPair {
                ColorSettingsCard()
            } right: {
                ImageEnhancementCard()
            }

            OverviewPair {
                InputSourceCard()
            } right: {
                AutomationCard()
            }

            bottomInfo
        }
    }

    private var bottomInfo: some View {
        HStack(spacing: AppSpacing.sm) {
            Spacer(minLength: AppSpacing.md)

            Text("GPro Copilot \(appVersion)")
                .font(AppTypography.helper)
                .foregroundStyle(AppColors.tertiaryText)
        }
        .padding(.top, AppSpacing.xxs)
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
    }
}
