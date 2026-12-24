import SwiftUI

struct CableDisplayPage: View {
    @EnvironmentObject private var state: AppState
    let monitor: CableMonitor
    @State private var change: InputChange?
    private var hdr: SystemHDRState { state.connection.cableHDR }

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
            if let values {
                if values.brightness != nil || values.contrast != nil {
                    CablePanel {
                        VStack(alignment: .leading, spacing: 17) {
                            CableHeading(title: "画面调节") { hint(monitor.mode) }
                            if values.brightness != nil { CableAdjustment(key: .brightness) }
                            if values.contrast != nil { CableAdjustment(key: .contrast) }
                        }
                    }
                }
                if let color = values.color {
                    CablePanel {
                        VStack(alignment: .leading, spacing: 16) {
                            CableHeading(title: "色温") {
                                if values.colorChoices.count < 2 { hint(color.title) }
                                else if !values.gains.isEmpty { hint("RGB 增益") }
                                else if !color.isCustom, values.colorChoices.contains(where: \.isCustom),
                                        values.options.hasGains {
                                    hint("选择自定义可调节 RGB 增益")
                                }
                            }
                            colorControls(values, current: color)
                        }
                    }
                }
                if let input = values.input {
                    CablePanel {
                        VStack(alignment: .leading, spacing: 16) {
                            CableHeading(title: "输入源") { hint("当前使用 " + input.title) }
                            if values.inputChoices.count > 1 { inputControls(values, current: input) }
                        }
                    }
                }
                if !hdr.isSupported && !values.hasDisplayControls && values.hasReadings {
                    hint("当前仅有声音读数，请前往“声音”调节。")
                }
            }
            if hdr.isSupported || values?.pictureMode != nil {
                CablePanel {
                    VStack(alignment: .leading, spacing: 12) {
                        if hdr.isSupported { hdrControl }
                        if let values, let mode = values.pictureMode {
                            if hdr.isSupported { Divider() }
                            CableHeading(title: "画面模式") { hint(String(format: "0x%02X · 只读", mode)) }
                            hint(values.options.pictureModes.contains(mode)
                                ? "请用显示器按键切换画面模式。"
                                : "当前模式码不在显示器上报的选项中，请用显示器按键切换。")
                        }
                    }
                }
            }
            if !hdr.isSupported || state.connection.cableError != nil {
                Button("打开系统显示器设置…") { SystemSettingsLinks.openDisplaySettings() }
                    .appButton()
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

    private var hdrControl: some View {
        CableHeading(title: "系统 HDR") {
            if state.connection.cableHDRTarget != nil {
                ProgressView().controlSize(.small)
                hint("正在确认…")
            } else {
                hint(hdr.isEnabled ? "已开启" : "已关闭")
            }
            Toggle("系统 HDR", isOn: Binding(
                get: { state.connection.cableHDRTarget ?? hdr.isEnabled },
                set: { state.connection.setCableHDR($0, on: monitor) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .disabled(busy)
            .accessibilityLabel("系统 HDR")
            .help("切换所选显示器的 macOS HDR 输出，屏幕可能短暂变黑")
        }
    }

    private func columns(_ count: Int) -> [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 10), count: min(4, count))
    }

    @ViewBuilder private func colorControls(_ values: CableValues, current: CableColor) -> some View {
        if values.colorChoices.count > 1 {
            LazyVGrid(columns: columns(values.colorChoices.count), spacing: 10) {
                ForEach(values.colorChoices, id: \.self) { preset in
                    let title = preset == .custom && values.colorChoices.contains(.custom2) ? "自定义 1" : preset.title
                    option(title, active: current == preset) {
                        swatch(preset)
                    } action: {
                        state.connection.setCableColor(preset)
                    }
                }
            }
        }
        if current.isCustom && !values.gains.isEmpty {
            Divider()
            ForEach(values.gains, id: \.self) { key in
                CableAdjustment(key: key)
            }
        }
    }

    private func inputControls(_ values: CableValues, current: CableInput) -> some View {
        LazyVGrid(columns: columns(values.inputChoices.count), spacing: 10) {
            ForEach(values.inputChoices, id: \.self) { input in
                option(input.shortTitle, active: input == current) {
                    if let port = input.port { HardwarePortIcon(kind: port) }
                    else { Image(systemName: "cable.connector") }
                } action: {
                    change = InputChange(from: current, to: input, display: monitor)
                }
                .accessibilityLabel(input.title + (input == current ? "，当前输入源" : ""))
                .help(input.title + " · 端口编号由显示器上报，切换前需确认")
            }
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
        case .k4000, .warm: shade = Color(red: 1, green: 0.64, blue: 0.24)
        case .standard, .srgb, .native: shade = Color(red: 0.77, green: 0.83, blue: 0.90)
        case .cool, .k7500, .k8200, .k10000, .k11500: shade = Color(red: 0.28, green: 0.61, blue: 1)
        case .custom, .custom2: shade = .clear
        }
        return ZStack {
            if preset.isCustom {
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
