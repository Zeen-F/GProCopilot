import AppKit
import SwiftUI

/// 居中悬浮的 Release Notes 卡片：品牌 Header、正文弱容器、日志链接与单行操作栏。
struct ReleaseNotesSheet: View {
    let info: AppReleaseInfo
    @EnvironmentObject private var state: AppState
    @Environment(\.colorScheme) private var colorScheme
    @State private var isHoveringIgnore = false

    private var notes: String {
        info.body.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func versionLabel(_ version: String) -> String {
        let value = version.trimmingCharacters(in: .whitespacesAndNewlines)
        return "v\(value.drop(while: { $0 == "v" || $0 == "V" }))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            notesArea
                .padding(.top, AppSpacing.lg)
            releaseNotesLink
                .padding(.top, 10)
            footer
                .padding(.top, AppSpacing.md)
        }
        .padding(AppSpacing.xl)
        .frame(maxWidth: 560, maxHeight: 440)
        .background(AppColors.elevatedSurface(colorScheme))
        .clipShape(RoundedRectangle(cornerRadius: AppSpacing.cardCorner, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: AppSpacing.cardCorner, style: .continuous)
                .strokeBorder(AppColors.elevatedStroke(colorScheme), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.32 : 0.18), radius: 24, y: 10)
        .onExitCommand { state.dismissReleaseNotes() }
    }

    // MARK: - 顶部

    private var header: some View {
        HStack(alignment: .center, spacing: AppSpacing.md) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 52, height: 52)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 5) {
                Text("GPro Copilot 有新版本")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(AppColors.primaryText)

                HStack(spacing: 8) {
                    Text(versionLabel(state.currentAppVersion))
                        .foregroundStyle(AppColors.secondaryText)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(AppColors.secondaryText)
                    Text(versionLabel(info.version))
                        .fontWeight(.medium)
                        .foregroundStyle(AppColors.accent)
                }
                .font(.system(size: 13))
            }

            Spacer(minLength: AppSpacing.sm)
        }
    }

    // MARK: - 正文

    private var notesArea: some View {
        ScrollView {
            ReleaseNotesMarkdownView(markdown: notes)
                .padding(AppSpacing.md)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(AppColors.releaseNotesContentFill(colorScheme))
        .clipShape(RoundedRectangle(cornerRadius: AppSpacing.controlCorner, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: AppSpacing.controlCorner, style: .continuous)
                .strokeBorder(AppColors.releaseNotesContentStroke(colorScheme), lineWidth: 0.75)
                .allowsHitTesting(false)
        }
    }

    // MARK: - 完整日志入口

    private var releaseNotesLink: some View {
        Button {
            _ = NSWorkspace.shared.open(info.htmlURL)
        } label: {
            HStack(spacing: 4) {
                Text("查看完整更新日志")
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10, weight: .medium))
            }
            .font(.system(size: 12))
            .foregroundStyle(AppColors.accent)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("查看完整更新日志")
        .help("在浏览器中打开 GitHub Release")
    }

    // MARK: - 底部操作栏

    @ViewBuilder
    private var footer: some View {
        switch state.updateState {
        case .downloading(_, let progress):
            HStack(spacing: AppSpacing.md) {
                ProgressView(value: progress).frame(maxWidth: .infinity)
                Text("\(Int(progress * 100))%")
                    .font(AppTypography.helper)
                    .monospacedDigit()
                    .foregroundStyle(AppColors.secondaryText)
                FooterActionButton(title: "取消", kind: .secondary) { state.cancelInstall() }
            }
        case .installing:
            HStack(spacing: AppSpacing.sm) {
                ProgressView().controlSize(.small)
                Text("正在替换并重启…")
                    .font(AppTypography.helper)
                    .foregroundStyle(AppColors.secondaryText)
                Spacer()
            }
            .disabled(true)
        default:
            availableFooter
        }
    }

    private var availableFooter: some View {
        HStack(alignment: .center) {
            Button {
                state.ignoreAvailableUpdate()
            } label: {
                Text("忽略此版本")
                    .font(AppTypography.helper)
                    .foregroundStyle(isHoveringIgnore
                        ? AppColors.primaryText : AppColors.secondaryText)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHoveringIgnore = $0 }
            .accessibilityLabel("忽略此版本")

            Spacer(minLength: AppSpacing.sm)

            HStack(spacing: 10) {
                FooterActionButton(title: "稍后", kind: .secondary) {
                    state.dismissReleaseNotes()
                }
                FooterActionButton(title: state.canInstallInPlace(info) ? "立即更新" : "前往下载", kind: .primary) {
                    state.installUpdate(info)
                }
            }
        }
    }
}

private struct FooterActionButton: View {
    enum Kind {
        case secondary
        case primary
    }

    let title: String
    let kind: Kind
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(foregroundColor)
                .padding(.horizontal, 18)
                .frame(height: 32)
                .background(backgroundColor, in: shape)
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
    }

    private var foregroundColor: Color {
        switch kind {
        case .secondary:
            return AppColors.primaryText
        case .primary:
            return Color.white
        }
    }

    private var backgroundColor: Color {
        switch kind {
        case .secondary:
            return isHovering ? AppColors.controlFillStrong : AppColors.controlFill
        case .primary:
            return AppColors.accent
        }
    }
}
