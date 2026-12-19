import SwiftUI

/// 独立「声音」页：基础音频、DAP 增强与 5 段水平均衡器。
struct AudioView: View {
    @EnvironmentObject private var state: AppState

    private var deviceUnknownText: String {
        state.isConnected ? "正在读取设备值…" : "设备未连接"
    }

    private var soundControlsEnabled: Bool {
        state.monitorControlAllowed && state.supportsSoundEffect
    }

    var body: some View {
        PageScrollView {
            PageHeader(
                title: "声音",
                subtitle: "音效模式、声场细节与 5 段均衡器"
            )

            if !state.monitorControlAllowed {
                StatusBanner(
                    title: "显示器控制已暂停",
                    message: "请先在设置页面连接显示器。",
                    level: .warning,
                    actionTitle: "打开设备设置"
                ) {
                    state.navigate(to: .settings)
                }
            }

            if state.isConnected && !state.supportsSoundEffect {
                StatusBanner(
                    title: "设备端 Agent 版本过低",
                    message: "升级 Agent 后才能控制音效模式与均衡器。",
                    level: .info
                )
            }

            OverviewPair {
                VStack(spacing: AppSpacing.lg) {
                    basicCard
                    enhancementCard
                }
            } right: {
                equalizerCard
            }
        }
    }

    private var basicCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: AppSpacing.md) {
                CardHeader(title: "基础音频", systemImage: "speaker.wave.2.fill")

                ControlSlider(
                    title: "音量",
                    systemImage: "speaker.wave.2.fill",
                    range: 0...100,
                    value: state.monitorVolume,
                    unit: "",
                    isEnabled: state.monitorControlAllowed,
                    unknownText: deviceUnknownText,
                    onLiveChange: { value in
                        state.setMonitorVolume(value, live: true)
                    },
                    liveThrottleInterval: 0.06,
                    onEditingBegan: { state.beginMonitorVolumeDrag() },
                    onEditingEnded: { state.endMonitorVolumeDrag() }
                ) { value in
                    state.setMonitorVolume(value)
                }

                ControlToggle(
                    title: "静音",
                    systemImage: "speaker.slash.fill",
                    isOn: state.monitorMutedBinding,
                    isEnabled: state.monitorControlAllowed
                )

                ControlPicker(
                    title: "音频输出",
                    systemImage: "hifispeaker",
                    options: ControlOptionCatalog.Sound.output,
                    selection: state.audioOutputBinding,
                    isEnabled: soundControlsEnabled
                )
                .help("切换扬声器、耳机或 HDMI (eARC) 输出")

                ControlPicker(
                    title: "音效模式",
                    systemImage: "waveform",
                    options: ControlOptionCatalog.Sound.mode,
                    selection: state.soundModeBinding,
                    isEnabled: soundControlsEnabled
                )
            }
        }
    }

    private var enhancementCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: AppSpacing.md) {
                CardHeader(title: "音效增强", systemImage: "wand.and.stars")

                dapSlider(title: "声场展宽", kind: .surround,
                          value: state.snapshot.dapSurround)
                dapSlider(title: "人声增强", kind: .dialogue,
                          value: state.snapshot.dapDialogueEnhance)
                dapSlider(title: "低音增强", kind: .bass,
                          value: state.snapshot.dapBassEnhance)
            }
        }
    }

    private var equalizerCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: AppSpacing.md) {
                CardHeader(
                    title: "均衡器",
                    subtitle: "120 Hz – 10 KHz",
                    systemImage: "slider.horizontal.3"
                ) {
                    Button("重置均衡器") {
                        state.resetEqualizer()
                    }
                    .controlSize(.small)
                    .disabled(!soundControlsEnabled)
                }

                ForEach(0..<SoundEffectState.eqBandCount, id: \.self) { index in
                    ControlSlider(
                        title: ControlOptionCatalog.Sound.frequencies[index],
                        range: -10...10,
                        value: state.eqLevel(index),
                        valueFormatter: Self.dbText,
                        isEnabled: soundControlsEnabled,
                        unknownText: deviceUnknownText,
                        onLiveChange: { value in
                            state.setEqualizerBand(index: index, value: value,
                                                   debounceMs: 150)
                        },
                        onCommit: { value in
                            state.setEqualizerBand(index: index, value: value,
                                                   debounceMs: 0)
                        }
                    )
                }
            }
        }
    }

    private func dapSlider(title: String, kind: SoundDapKind, value: Int?) -> some View {
        ControlSlider(
            title: title,
            range: 0...10,
            value: value,
            unit: "",
            isEnabled: soundControlsEnabled,
            unknownText: deviceUnknownText
        ) { newValue in
            state.setDap(kind, value: newValue)
        }
    }

    private static func dbText(_ value: Int) -> String {
        if value > 0 { return "+\(value) dB" }
        if value < 0 { return "\(value) dB" }
        return "0 dB"
    }
}
