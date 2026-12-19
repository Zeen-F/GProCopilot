import SwiftUI

struct BrightnessVolumeCard: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.windowLayoutClass) private var layoutClass

    private var deviceUnknownText: String {
        state.isConnected ? "正在读取设备值…" : "设备未连接"
    }

    var body: some View {
        GlassCard(
            padding: AppSpacing.xl,
            cornerRadius: AppSpacing.heroCorner,
            prominence: .hero
        ) {
            VStack(alignment: .leading, spacing: AppSpacing.lg) {
                CardTitle(title: "亮度与音量", systemImage: "sun.max.fill")

                if layoutClass == .compact {
                    VStack(alignment: .leading, spacing: AppSpacing.lg) {
                        primaryColumn
                        CardDivider()
                        secondaryColumn
                    }
                } else {
                    HStack(alignment: .top, spacing: AppSpacing.xl) {
                        primaryColumn
                            .frame(maxWidth: .infinity)
                        Rectangle()
                            .fill(AppColors.subtleStroke)
                            .frame(width: 1)
                            .padding(.vertical, 4)
                        secondaryColumn
                            .frame(minWidth: 240, maxWidth: 310)
                    }
                }
            }
        }
    }

    private var primaryColumn: some View {
        VStack(alignment: .leading, spacing: AppSpacing.md) {
            ControlSlider(
                title: "外接显示器",
                systemImage: "sun.max.fill",
                range: 1...100,
                value: state.monitorBrightnessValue,
                isEnabled: state.monitorControlAllowed,
                unknownText: deviceUnknownText,
                onLiveChange: { value in
                    state.setPictureSlider(
                        title: "背光",
                        value: value,
                        jniKey: "g_disp__disp_back_light",
                        settingsKeys: ["picture_backlight", "xiaomi_picture_backlight"],
                        rampDurationMs: 0,
                        debounceMs: 0,
                        live: true
                    )
                },
                liveThrottleInterval: 0.04,
                onEditingBegan: { state.beginMonitorBacklightDrag() },
                onEditingEnded: { state.endMonitorBacklightDrag() },
                onDiscreteCommit: { value in
                    state.setPictureSlider(
                        title: "背光",
                        value: value,
                        jniKey: "g_disp__disp_back_light",
                        settingsKeys: ["picture_backlight", "xiaomi_picture_backlight"],
                        rampDurationMs: 240,
                        debounceMs: 0
                    )
                }
            ) { value in
                state.setPictureSlider(
                    title: "背光",
                    value: value,
                    jniKey: "g_disp__disp_back_light",
                    settingsKeys: ["picture_backlight", "xiaomi_picture_backlight"],
                    rampDurationMs: 0,
                    debounceMs: 0
                )
            }

            if state.builtinBrightnessAvailable {
                ControlSlider(
                    title: "内建屏",
                    systemImage: "laptopcomputer",
                    range: 0...100,
                    value: state.builtinBrightness.map { Int(($0 * 100).rounded()) },
                    onLiveChange: { value in
                        state.setBuiltinBrightness(Double(value) / 100, animated: false, live: true)
                    },
                    liveThrottleInterval: 0.04,
                    onEditingBegan: { state.beginBuiltinBrightnessDrag() },
                    onEditingEnded: { state.endBuiltinBrightnessDrag() },
                    onDiscreteCommit: { value in
                        state.setBuiltinBrightness(Double(value) / 100, animated: true)
                    }
                ) { value in
                    state.setBuiltinBrightness(Double(value) / 100, animated: false)
                }
            }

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
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var secondaryColumn: some View {
        VStack(alignment: .leading, spacing: AppSpacing.md) {
            ControlSlider(
                title: "对比度",
                systemImage: "circle.lefthalf.filled",
                range: 0...100,
                value: state.uiIntValue("picture_contrast"),
                isEnabled: state.monitorControlAllowed,
                unknownText: deviceUnknownText
            ) { value in
                state.setPictureSlider(
                    title: "对比度",
                    value: value,
                    jniKey: nil,
                    settingsKeys: ["picture_contrast"]
                )
            }

            if let sync = state.brightnessSync {
                brightnessModeControl(sync: sync)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func brightnessModeControl(sync: BrightnessSyncController) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.xs) {
            HStack(spacing: AppSpacing.xs) {
                Text("亮度模式")
                    .font(AppTypography.controlLabel)
                    .foregroundStyle(AppColors.primaryText)
                Spacer(minLength: AppSpacing.xs)
                if state.brightnessSyncEnabled && !sync.isDefaultCurve {
                    Button {
                        state.brightness.resetCurrentCurve()
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(AppColors.secondaryText)
                    }
                    .buttonStyle(.plain)
                    .help("恢复默认曲线")
                }
            }

            Picker("", selection: $state.brightnessSyncEnabled) {
                Text("跟随内建屏").tag(true)
                Text("独立调节").tag(false)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(!state.monitorControlAllowed)
            .help(sync.statusText)
        }
    }
}
