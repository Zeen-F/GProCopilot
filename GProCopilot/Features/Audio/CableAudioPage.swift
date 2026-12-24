import SwiftUI

struct CableAudioPage: View {
    @EnvironmentObject private var state: AppState
    let monitor: CableMonitor
    @State private var route: String?
    @State private var settingsUnavailable = false

    private var volumeSymbol: String {
        guard let volume = state.connection.cableValue(.volume) else { return "speaker.slash" }
        switch volume {
        case 0: return "speaker.fill"
        case 1...33: return "speaker.wave.1.fill"
        case 34...66: return "speaker.wave.2.fill"
        default: return "speaker.wave.3.fill"
        }
    }

    private func explanation(_ value: String) -> some View {
        Text(value).font(AppTypography.cardSubtitle).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        CablePage(title: "声音") {
            CablePanel(highlighted: true) {
                VStack(alignment: .leading, spacing: 21) {
                    HStack(spacing: 16) {
                        Image(systemName: volumeSymbol)
                            .font(.system(size: 26, weight: .medium))
                            .foregroundStyle(AppColors.accent)
                            .frame(width: 58, height: 58)
                            .background(AppColors.accent.opacity(0.11), in: Circle())
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("显示器音量").font(AppTypography.cardTitle)
                            Text([monitor.name, state.connection.cableValues?.source].compactMap { $0 }.joined(separator: "  ·  "))
                                .font(.system(size: 13)).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                    if let values = state.connection.cableValues {
                        if values.volume != nil {
                            CableAdjustment(key: .volume)
                            explanation("只调节显示器的音量。使用显示器耳机接口前，建议先调低音量。")
                        } else if !values.options.features.isEmpty && !values.options.allowsProbe(.volume) {
                            explanation("这台显示器未提供 DDC/CI 音量控制。请在 Mac 或音响上调节音量。")
                        } else {
                            explanation("暂未读到显示器音量，可刷新重试或在 Mac 上调节。")
                        }
                    }
                }
            }
            CablePanel {
                VStack(alignment: .leading, spacing: 17) {
                    CableHeading(title: "Mac 声音输出") {
                        Button {
                            guard let url = URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension") else { return }
                            settingsUnavailable = !NSWorkspace.shared.open(url)
                        } label: {
                            Label("声音设置", systemImage: "arrow.up.right")
                        }
                        .appButton()
                        .help("打开系统设置中的“声音”")
                    }
                    HStack(spacing: 13) {
                        Image(systemName: "hifispeaker.fill").font(.system(size: 17))
                            .frame(width: 34, height: 34)
                            .foregroundStyle(.teal)
                            .background(.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                        VStack(alignment: .leading, spacing: 4) {
                            Text(route ?? "暂未获取输出设备").font(.system(size: 14, weight: .medium))
                            Text("当前输出设备").font(AppTypography.cardSubtitle).foregroundStyle(.secondary)
                        }
                    }
                    Text(settingsUnavailable ? "请手动打开“系统设置 → 声音 → 输出”。"
                         : "如需通过显示器播放，请在系统声音设置的“输出”中选择对应显示器。")
                        .font(AppTypography.cardSubtitle).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .trackCableOutput($route)
    }
}

private struct CableOutputObserver: ViewModifier {
    @EnvironmentObject private var state: AppState
    @Binding var name: String?

    func body(content: Content) -> some View {
        content
            .onAppear { update() }
            .onChange(of: state.connection.cableValues?.measuredAt) { update() }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in update() }
    }

    private func update() { name = SystemAudioRoute.defaultOutputName() }
}

extension View {
    func trackCableOutput(_ name: Binding<String?>) -> some View {
        modifier(CableOutputObserver(name: name))
    }
}
