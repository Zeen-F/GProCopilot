import SwiftUI

extension View {
    /// 紧凑输入框样式：使用应用内描边表达聚焦态，避免与系统焦点环叠加。
    func appCompactField(isFocused: Bool) -> some View {
        self
            .textFieldStyle(.plain)
            .focusEffectDisabled()
            .font(AppTypography.controlValue)
            .padding(.horizontal, AppSpacing.xs)
            .frame(height: 26)
            .background {
                RoundedRectangle(cornerRadius: AppSpacing.chipCorner, style: .continuous)
                    .fill(isFocused ? AppColors.controlFillStrong : AppColors.controlFill)
            }
            .overlay {
                RoundedRectangle(cornerRadius: AppSpacing.chipCorner, style: .continuous)
                    .strokeBorder(isFocused ? AppColors.accent : AppColors.subtleStroke, lineWidth: 1)
            }
            .contentShape(RoundedRectangle(cornerRadius: AppSpacing.chipCorner, style: .continuous))
    }
}
