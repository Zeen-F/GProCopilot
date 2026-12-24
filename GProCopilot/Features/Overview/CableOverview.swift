import SwiftUI

struct CableOverview: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.windowLayoutClass) private var layout
    let monitor: CableMonitor
    @State private var showKeys = false
    @State private var output: String?

    private var compact: Bool { layout == .compact }
    private var values: CableValues? { state.connection.cableValues }

    var body: some View {
        CablePage(title: "概览") {
            CablePanel(highlighted: true) {
                HStack(spacing: compact ? 15 : 24) {
                    CableMonitorArt(width: compact ? 100 : (layout == .expanded ? 168 : 142))
                    VStack(alignment: .leading, spacing: 7) {
                        Text(monitor.name)
                            .font(.system(size: compact ? 18 : 22, weight: .semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                        Text(monitor.identifier + "  ·  DDC/CI")
                            .font(.system(size: compact ? 11 : 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                    Spacer(minLength: 0)
                    HStack(spacing: compact ? 13 : 26) {
                        metric("分辨率", monitor.resolution ?? "—")
                        Divider().frame(height: 30)
                        metric("刷新率", monitor.refreshRate ?? "—")
                        if let input = values?.input {
                            Divider().frame(height: 30)
                            metric("输入源", input.shortTitle)
                        }
                    }
                }
            }
            if let values, !values.quick.isEmpty {
                CablePanel {
                    VStack(alignment: .leading, spacing: compact ? 13 : 19) {
                        CableHeading(title: "快速调节") {
                            if values.brightness != nil || values.contrast != nil {
                                Button { showKeys.toggle() } label: {
                                    Label("快捷键", systemImage: "keyboard")
                                }
                                .appButton()
                                .popover(isPresented: $showKeys, arrowEdge: .bottom) { shortcuts }
                            }
                        }
                        ForEach(values.quick, id: \.self) { key in
                            CableAdjustment(key: key)
                        }
                    }
                }
            }
            HStack(spacing: compact ? 12 : 18) {
                if values?.hasDisplayControls == true || state.connection.cableHDR.isSupported {
                    destination(.picture, title: "显示设置",
                                value: displaySummary,
                                icon: "display", tint: .blue)
                }
                destination(.audio, title: "Mac 声音输出", value: output ?? "查看声音设置",
                            icon: "speaker.wave.2.fill", tint: .teal)
            }
        }
        .trackCableOutput($output)
    }

    private var displaySummary: String {
        let hdr = state.connection.cableHDR
        var items = [String]()
        if let preset = values?.color { items.append(preset.title + "色温") }
        if hdr.isSupported { items.append(hdr.isEnabled ? "HDR 已开启" : "HDR 已关闭") }
        return items.isEmpty ? monitor.mode : items.joined(separator: " · ")
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.system(size: compact ? 11 : 12)).foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: compact ? 14 : 17, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.78)
        }
        .accessibilityElement(children: .combine)
    }

    private func destination(_ page: NativePage, title: String, value: String,
                             icon: String, tint: Color) -> some View {
        Button {
            state.navigate(to: page)
        } label: {
            CablePanel {
                HStack(spacing: 13) {
                    Image(systemName: icon)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(tint)
                        .frame(width: 40, height: 40)
                        .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 6) {
                        Text(title).font(.system(size: 15, weight: .semibold))
                        Text(value).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(CableLinkStyle())
        .help("打开“" + page.title + "”")
    }

    private var shortcuts: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("全局快捷键").font(.headline)
            if !state.cableKeysEnabled {
                Text("快捷键已关闭，可在设置中开启。")
            } else {
                if values?.brightness != nil { shortcut("亮度", ["↑", "↓"]) }
                if values?.contrast != nil { shortcut("对比度", ["←", "→"]) }
                if state.input.unavailableCableKeys.isEmpty {
                    Text("每次调节约 5%。").foregroundStyle(.secondary)
                } else {
                    Text("部分按键已被占用，请在设置中查看。").foregroundStyle(.orange)
                }
            }
            Divider()
            Button("快捷键设置…") {
                showKeys = false
                state.showSettingsSection(.keyboard)
            }
            .appButton()
        }
        .padding(18)
        .frame(width: 310)
    }

    private func shortcut(_ title: String, _ directions: [String]) -> some View {
        HStack(spacing: 5) {
            Text(title)
            Spacer()
            ForEach(["⌃", "⌥", "⌘"] + directions, id: \.self) { key in
                if key == directions.last { Text("或").font(.caption).foregroundStyle(.secondary) }
                Text(key)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: 23, height: 23)
                    .background(AppColors.controlFillStrong, in: RoundedRectangle(cornerRadius: 5))
            }
        }
    }
}

private struct CableLinkStyle: ButtonStyle {
    @State private var hover = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(AppColors.accent.opacity(hover ? 0.48 : 0), lineWidth: 1))
            .opacity(configuration.isPressed ? 0.75 : 1)
            .onHover { hover = $0 }
    }
}
