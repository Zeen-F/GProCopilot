import SwiftUI

struct CableDisplayPage: View {
    @EnvironmentObject private var state: AppState
    let monitor: CableMonitor
    @State private var change: InputChange?

    private struct InputChange {
        let from: CableInput
        let to: CableInput
        let display: CableMonitor
    }

    private var values: CableValues? { state.connection.cableValues }
    private var busy: Bool {
        state.connection.cableBusy || state.connection.cableModeBusy || !state.connection.cableTargets.isEmpty
    }

    var body: some View {
        CablePage(title: "显示") {
            CablePanel {
                VStack(alignment: .leading, spacing: 17) {
                    CableHeading(title: "画面调节") { hint(monitor.mode) }
                    CableAdjustment(key: .brightness)
                    CableAdjustment(key: .contrast)
                }
            }
            CablePanel {
                VStack(alignment: .leading, spacing: 16) {
                    CableHeading(title: "色温") {
                        if values?.color == .custom { hint("RGB 增益") }
                        else if values?.options.colors.contains(.custom) == true {
                            hint("选择自定义可调节 RGB 增益")
                        }
                    }
                    colorControls
                }
            }
            CablePanel {
                VStack(alignment: .leading, spacing: 16) {
                    CableHeading(title: "输入源") {
                        if let input = values?.input {
                            hint("当前使用 " + input.title)
                        }
                    }
                    inputControls
                }
            }
        }
        .alert("切换到 " + (change?.to.title ?? "其他输入源") + "？", isPresented: Binding(
            get: { change != nil }, set: { if !$0 { change = nil } }
        ), presenting: change) { pending in
            Button("取消", role: .cancel) {}
            Button("切换输入源", role: .destructive) {
                state.connection.switchCableInput(to: pending.to, from: pending.from, on: pending.display)
            }
        } message: { pending in
            Text("切换后，Mac 画面和有线控制可能中断。请确认目标设备已有信号。如需返回，请用显示器按键选择原输入源（" + pending.from.title + "）。")
        }
    }

    @ViewBuilder private var colorControls: some View {
        if let values, let current = values.color, values.options.colors.contains(current) {
            HStack(spacing: 10) {
                ForEach(values.options.colors, id: \.self) { preset in
                    option(preset.title, active: current == preset) {
                        swatch(preset)
                    } action: {
                        state.connection.setCableColor(preset)
                    }
                }
            }
            if current == .custom {
                Divider()
                ForEach([CableParameter.red, .green, .blue], id: \.self) { key in
                    CableAdjustment(key: key)
                }
            }
        } else {
            hint(busy ? "正在读取色温…" : "未读到可用的色温预设，请刷新或检查显示器的图像模式。")
        }
    }

    @ViewBuilder private var inputControls: some View {
        if let values, let current = values.input, values.options.inputs.contains(current) {
            HStack(spacing: 10) {
                ForEach(values.options.inputs, id: \.self) { input in
                    option(input.shortTitle, active: input == current) {
                        HardwarePortIcon(kind: input.port)
                    } action: {
                        change = InputChange(from: current, to: input, display: monitor)
                    }
                    .accessibilityLabel(input.title + (input == current ? "，当前输入源" : ""))
                    .help(input.title + " · 端口编号由显示器上报，切换前需确认")
                }
            }
        } else {
            hint(busy ? "正在读取输入源…" : "未能确认当前端口和可选输入源，请刷新后重试。")
        }
    }

    private func option<Icon: View>(_ name: String, active: Bool, @ViewBuilder icon: () -> Icon,
                                   action: @escaping () -> Void) -> some View {
        Button {
            guard !active, !busy else { return }
            action()
        } label: {
            HStack(spacing: 8) {
                icon().accessibilityHidden(true).frame(width: 19)
                Text(name).font(.system(size: 13, weight: active ? .semibold : .medium))
                    .lineLimit(1).minimumScaleFactor(0.86)
                Spacer(minLength: 1)
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(AppColors.accent)
                    .opacity(active ? 1 : 0)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 13)
            .frame(maxWidth: .infinity, minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(CableOptionStyle(selected: active))
        .accessibilityAddTraits(active ? .isSelected : [])
        .disabled(active || busy)
    }

    private func swatch(_ preset: CableColor) -> some View {
        let shade: Color
        switch preset {
        case .warm: shade = Color(red: 1, green: 0.64, blue: 0.24)
        case .standard: shade = Color(red: 0.77, green: 0.83, blue: 0.90)
        case .cool: shade = Color(red: 0.28, green: 0.61, blue: 1)
        case .custom: shade = .clear
        }
        return ZStack {
            if preset == .custom {
                Circle().fill(AngularGradient(colors: [.red, .orange, .yellow, .green, .cyan, .blue, .purple, .red],
                                              center: .center))
                Circle().fill(.white.opacity(0.87)).padding(5)
            } else {
                Circle().fill(LinearGradient(colors: [.white, shade], startPoint: .topLeading, endPoint: .bottomTrailing))
            }
            Circle().strokeBorder(Color.black.opacity(0.13), lineWidth: 0.75)
        }
        .frame(width: 19, height: 19)
    }

    private func hint(_ text: String) -> some View {
        Text(text).font(AppTypography.cardSubtitle)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct CableOptionStyle: ButtonStyle {
    let selected: Bool
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 11, style: .continuous)
        let fill = hover && enabled ? AppColors.controlFillStrong : AppColors.controlFill
        return configuration.label
            .foregroundStyle(selected ? AppColors.accent : Color.primary)
            .background(selected ? AppColors.accent.opacity(0.105) : fill, in: shape)
            .overlay(shape.strokeBorder(selected ? AppColors.accent.opacity(0.8) : Color.primary.opacity(0.05),
                                        lineWidth: selected ? 1.3 : 0.8))
            .opacity(configuration.isPressed ? 0.62 : (enabled || selected ? 1 : 0.68))
            .onHover { hover = $0 }
    }
}
