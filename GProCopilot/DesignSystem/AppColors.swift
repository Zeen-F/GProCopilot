import SwiftUI

enum AppColors {
    static let accent = Color.accentColor

    static let success = Color.green
    static let warning = Color.orange
    static let error = Color.red
    static let info = Color.blue

    static let primaryText = Color.primary
    static let secondaryText = Color.secondary
    static let tertiaryText = Color(nsColor: .tertiaryLabelColor)

    static let cardStroke = Color.primary.opacity(0.06)
    static let subtleStroke = Color.primary.opacity(0.045)
    static let controlFill = Color.primary.opacity(0.045)
    static let controlFillStrong = Color.primary.opacity(0.075)

    static let selectionFill = Color.accentColor.opacity(0.16)
    /// Release Notes 浮层专属冷灰色，随视图的明暗外观切换。
    static func elevatedSurface(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0x28 / 255.0, green: 0x2E / 255.0, blue: 0x38 / 255.0) // #282E38
            : Color(red: 0xF1 / 255.0, green: 0xF4 / 255.0, blue: 0xF8 / 255.0) // #F1F4F8
    }

    static func elevatedStroke(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0x41 / 255.0, green: 0x4A / 255.0, blue: 0x58 / 255.0) // #414A58
            : Color(red: 0xCD / 255.0, green: 0xD5 / 255.0, blue: 0xE0 / 255.0) // #CDD5E0
    }

    static func releaseNotesContentFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0x22 / 255.0, green: 0x28 / 255.0, blue: 0x31 / 255.0) // #222831
            : Color(red: 0xE7 / 255.0, green: 0xED / 255.0, blue: 0xF4 / 255.0) // #E7EDF4
    }

    static func releaseNotesContentStroke(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0x36 / 255.0, green: 0x3F / 255.0, blue: 0x4C / 255.0) // #363F4C
            : Color(red: 0xD5 / 255.0, green: 0xDF / 255.0, blue: 0xE9 / 255.0) // #D5DFE9
    }

    /// 模态浮层背后的全窗口压暗遮罩。
    static func overlayScrim(_ scheme: ColorScheme) -> Color {
        Color.black.opacity(scheme == .dark ? 0.28 : 0.18)
    }
}

enum AppStatusLevel {
    case success
    case warning
    case error
    case info
    case neutral

    var color: Color {
        switch self {
        case .success: return AppColors.success
        case .warning: return AppColors.warning
        case .error: return AppColors.error
        case .info: return AppColors.info
        case .neutral: return AppColors.secondaryText
        }
    }
}
