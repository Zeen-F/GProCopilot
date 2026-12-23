import SwiftUI

struct SettingsRow<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    var systemImage: String? = nil
    private var customIcon: AnyView? = nil
    var vertical: Bool = false
    var content: Content

    init(title: String,
         subtitle: String? = nil,
         systemImage: String? = nil,
         vertical: Bool = false,
         @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.customIcon = nil
        self.vertical = vertical
        self.content = content()
    }

    /// 自定义图标重载：用于需要在设置行左侧展示组合图标或随状态变化图标的场景。
    init<Icon: View>(title: String,
                     subtitle: String? = nil,
                     vertical: Bool = false,
                     @ViewBuilder icon: () -> Icon,
                     @ViewBuilder content: () -> Content) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = nil
        self.customIcon = AnyView(icon())
        self.vertical = vertical
        self.content = content()
    }

    var body: some View {
        if vertical {
            VStack(alignment: .leading, spacing: AppSpacing.xs) {
                label
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            HStack(alignment: .center, spacing: AppSpacing.md) {
                label
                Spacer(minLength: AppSpacing.md)
                content
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var label: some View {
        HStack(spacing: AppSpacing.xs) {
            if let customIcon {
                customIcon
                    .frame(width: 18, height: 18)
            } else if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(AppColors.secondaryText)
                    .frame(width: 17)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(AppTypography.controlLabel)
                    .foregroundStyle(AppColors.primaryText)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(AppTypography.helper)
                        .foregroundStyle(AppColors.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
