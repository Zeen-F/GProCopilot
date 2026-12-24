import SwiftUI

/// Wired pages share one refresh action and one visible transaction status.
struct CablePage<Content: View>: View {
    @EnvironmentObject private var state: AppState
    let title: String
    @ViewBuilder var content: Content

    var body: some View {
        PageScrollView(spacing: 18) {
            HStack(spacing: 16) {
                Text(title)
                    .font(AppTypography.pageTitle)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                CableRefresh()
            }
            CableNotice()
            content
        }
        .onAppear { state.connection.readCableValues() }
    }
}

struct CableRefresh: View {
    @EnvironmentObject private var state: AppState
    var compact = false
    private var connection: ConnectionCoordinator { state.connection }
    private var writing: Bool { connection.cableModeBusy || !connection.cableTargets.isEmpty }

    private var status: String {
        if writing { return "正在核对设置…" }
        if connection.cableBusy { return "正在读取…" }
        if let values = connection.cableValues, values.hasReadings {
            return "上次读取 " + values.measuredAt.formatted(date: .omitted, time: .standard)
        }
        return "暂未获取读数"
    }

    var body: some View {
        HStack(spacing: compact ? 6 : 12) {
            Text(status)
                .font(compact ? AppTypography.helper : AppTypography.cardSubtitle)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if compact { Spacer(minLength: 0) }
            Button {
                connection.readCableValues(force: true)
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
            }
            .appButton()
            .controlSize(compact ? .small : .regular)
            .disabled(connection.cableBusy || writing)
            .fixedSize()
            .help("重新读取显示器设置")
        }
    }
}

struct CableNotice: View {
    @EnvironmentObject private var state: AppState

    private var message: String? {
        if let error = state.connection.cableError { return error }
        if !state.connection.cableBusy, state.connection.cableValues?.hasReadings == false {
            return "无法读取显示器设置。请检查视频线和 DDC/CI 开关，然后刷新。"
        }
        return nil
    }

    var body: some View {
        if let message {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .symbolRenderingMode(.multicolor)
                .fixedSize(horizontal: false, vertical: true)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

struct CablePanel<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.windowLayoutClass) private var layout
    var highlighted = false
    @ViewBuilder var content: Content

    private var base: Color {
        scheme == .dark ? Color(red: 0.16, green: 0.18, blue: 0.22) : .white
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        content
            .padding(layout == .compact ? 18 : 23)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                shape.fill(base.opacity(scheme == .dark ? 0.87 : 0.82))
                    .overlay {
                        if highlighted {
                            shape.fill(LinearGradient(colors: [
                                Color.blue.opacity(scheme == .dark ? 0.17 : 0.095),
                                Color.cyan.opacity(0.035), .clear
                            ], startPoint: .leading, endPoint: .trailing))
                        }
                    }
                    .overlay(shape.strokeBorder(Color.primary.opacity(0.065), lineWidth: 0.8))
                    .shadow(color: .black.opacity(scheme == .dark ? 0.10 : 0.035), radius: 9, y: 3)
            }
    }
}

struct CableHeading<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 12) {
            Text(title).font(AppTypography.cardTitle).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 4)
            trailing
        }
    }
}

struct CableAdjustment: View {
    @EnvironmentObject private var state: AppState
    let key: CableParameter
    var compact = false

    private var tint: Color {
        switch key {
        case .red: return .red
        case .green: return .green
        case .blue: return .blue
        default: return AppColors.accent
        }
    }

    private var iconColor: Color {
        switch key {
        case .brightness: return .orange
        case .contrast: return .indigo
        case .volume: return .blue
        default: return tint
        }
    }

    var body: some View {
        let reading = state.connection.cableValue(key)
        let value = Binding<Double>(
            get: { Double(state.connection.cableValue(key) ?? 0) },
            set: { state.connection.setCable(key, target: Int($0.rounded())) })
        return HStack(spacing: compact ? 7 : 18) {
            HStack(spacing: compact ? 6 : 11) {
                Image(systemName: key.icon)
                    .font(.system(size: compact ? 12 : 15, weight: .medium))
                    .foregroundStyle(iconColor)
                    .frame(width: compact ? 16 : 31, height: compact ? 20 : 31)
                    .background(iconColor.opacity(compact ? 0 : 0.12), in: RoundedRectangle(cornerRadius: 9))
                    .accessibilityHidden(true)
                Text(key.title)
                    .font(.system(size: compact ? 12 : 14, weight: .medium))
            }
            .frame(width: compact ? 61 : 96, alignment: .leading)
            if let reading {
                // Quantise the binding instead of drawing a tick for every percentage point.
                Slider(value: value, in: 0...100)
                    .accessibilityLabel(key.title)
                    .accessibilityValue("\(reading)%")
                    .controlSize(compact ? .small : .regular)
                    .tint(tint)
                    .disabled(state.connection.cableModeBusy)
                HStack(spacing: 4) {
                    if !compact { step(-1, current: reading) }
                    Text("\(reading)%")
                        .font(.system(size: compact ? 13 : 15, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .frame(width: compact ? 41 : 54, alignment: compact ? .trailing : .center)
                    if !compact { step(1, current: reading) }
                }
                .disabled(state.connection.cableModeBusy)
            } else {
                Spacer()
                Text(state.connection.cableBusy ? "读取中…" : "暂无读数")
                    .font(AppTypography.cardSubtitle)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: compact ? 22 : 34)
    }

    private func step(_ delta: Int, current: Int) -> some View {
        let precise = (state.connection.cableValues?.readings[key]?.maximum ?? 100) >= 100
        let label = key.title + (delta > 0 ? "增加 " : "降低 ") + (precise ? "1%" : "一档")
        return Button {
            guard let v = state.connection.cableValue(key),
                  let scale = state.connection.cableValues?.readings[key] else { return }
            let target = precise ? v + delta : scale.step(from: v, direction: delta)
            state.connection.setCable(key, target: target)
        } label: {
            Image(systemName: delta > 0 ? "plus" : "minus")
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 26, height: 26)
                .contentShape(Circle())
        }
        .buttonStyle(CableStepStyle())
        .accessibilityLabel(label)
        .help(label)
        .disabled(!(0...100).contains(current + delta))
    }
}

private struct CableStepStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @State private var hover = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(hover && enabled ? AppColors.accent : Color.primary)
            .background(Color.primary.opacity(configuration.isPressed ? 0.14 : (hover ? 0.09 : 0.05)), in: Circle())
            .opacity(enabled ? 1 : 0.4)
            .onHover { hover = $0 }
    }
}

struct CableMenuControls: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CableDisplayPicker()
            CableNotice()
            if let values = state.connection.cableValues, !values.quick.isEmpty {
                ForEach(values.quick, id: \.self) { key in
                    CableAdjustment(key: key, compact: true)
                }
                Divider()
            }
            CableRefresh(compact: true)
        }
        .onAppear { state.connection.readCableValues() }
    }
}

extension CableInput {
    var shortTitle: String { title.replacingOccurrences(of: "DisplayPort", with: "DP") }
    var port: HardwarePortShape.Kind? {
        switch self {
        case .dp1, .dp2: return .displayPort
        case .hdmi1, .hdmi2: return .hdmi
        default: return nil
        }
    }
}

struct CableDisplayPicker: View {
    @EnvironmentObject private var state: AppState
    var body: some View {
        let connection = state.connection
        if let display = state.localCable, connection.cableDisplays.count > 1 {
            Menu {
                ForEach(connection.cableDisplays, id: \.displayID) { candidate in
                    Button {
                        connection.selectCableDisplay(candidate)
                    } label: {
                        Label(candidate.name + " · " + candidate.identifier,
                              systemImage: candidate == display ? "checkmark" : "display")
                    }
                }
            } label: {
                Label("切换显示器", systemImage: "rectangle.on.rectangle")
            }
            .disabled(connection.cableModeBusy || !connection.cableTargets.isEmpty)
            .help("选择要控制的显示器，快捷键将作用于选中的设备")
        }
    }
}
