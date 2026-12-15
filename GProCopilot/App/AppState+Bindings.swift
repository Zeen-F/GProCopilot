import SwiftUI

/// UI 层只读/写入绑定：直接读取强类型 `MonitorSnapshot`，写入统一走 `AppState` → `ControlPipeline`。
extension AppState {
    /// 尚无设备回读值时返回 nil，供 UI 显示占位。
    func uiIntValue(_ key: String) -> Int? {
        switch key {
        case "picture_mode": return snapshot.pictureMode
        case "picture_preset_scenario": return snapshot.presetScenario
        case "picture_backlight", "xiaomi_picture_backlight": return snapshot.backlight
        case "picture_brightness": return snapshot.brightness
        case "picture_contrast": return snapshot.contrast
        case "picture_saturation": return snapshot.saturation
        case "picture_hue": return snapshot.hue
        case "picture_sharpness": return snapshot.sharpness
        case "picture_color_temperature": return snapshot.colorTemp
        case "picture_red_gain": return snapshot.redGain
        case "picture_green_gain": return snapshot.greenGain
        case "picture_blue_gain": return snapshot.blueGain
        case "picture_local_dimming": return snapshot.localDimming
        case "settings_display_hdr_color_tone": return snapshot.hdrToneMapping
        case "picture_dynamic_definition": return snapshot.dynamicDefinition
        case "picture_response_time": return snapshot.responseTime
        case "tv_picture_advanced_video_color_space": return snapshot.colorSpace
        case "tv_picture_light_sensor": return snapshot.lightSensor.map { $0 ? 1 : 0 }
        case "picture_blue_light": return snapshot.lowBlueLight
        case "picture_gamma_mode": return snapshot.gamma
        case "picture_gamma": return snapshot.gammaOffset
        case "current_usb_c_type": return snapshot.usbCType
        case "current_usb_power_supply": return snapshot.usbPowerSupply
        case "sound_mode": return snapshot.soundMode
        case "audio_output_device": return snapshot.audioOutputDevice
        case "dap_surround": return snapshot.dapSurround
        case "dap_dialogue_enhance": return snapshot.dapDialogueEnhance
        case "dap_bass_enhance": return snapshot.dapBassEnhance
        case "eq_120": return snapshot.eqBand120
        case "eq_500": return snapshot.eqBand500
        case "eq_1500": return snapshot.eqBand1500
        case "eq_4500": return snapshot.eqBand4500
        case "eq_10000": return snapshot.eqBand10000
        case "front_sight_index": return snapshot.crosshair
        case "mt_game_dynamic_ft": return snapshot.dynamicCrosshair
        case "mt_game_scope": return snapshot.scope
        case "mt_game_scope_night": return snapshot.scopeNight
        case "monitor_menu_fps_counter": return snapshot.fpsCounter
        case "monitor_menu_stopwatch": return snapshot.stopwatch
        case "monitor_menu_timer": return snapshot.timer
        case "mode_320": return snapshot.mode320Hz.map { $0 ? 1 : 0 }
        case "freesync": return snapshot.freesync.map { $0 ? 1 : 0 }
        case "mitv.tvplayer.hdmi.last.source": return snapshot.inputSource
        case "atmosphere_light_switcher_pm2": return snapshot.lightMode
        case "atmosphere_light_illumination": return snapshot.lightIllumination
        case "atmosphere_light_color_temp": return snapshot.lightColorTemp
        case "atmosphere_light_color_value": return snapshot.lightColorValue
        default: return nil
        }
    }

    /// 纯网络切源：只要 TCP 已连接且 Agent 支持即可，不要求线缆挂载到本机。
    var canSwitchSource: Bool {
        isConnected && agentCapabilities.sourceSwitch
    }

    private func intBinding(_ get: @escaping () -> Int?,
                            fallback: Int = -1,
                            set: @escaping (Int) -> Void) -> Binding<Int> {
        Binding(get: { get() ?? fallback }, set: { value in set(value) })
    }

    var hdrToneMappingBinding: Binding<Int> {
        intBinding({ self.snapshot.hdrToneMapping }) { self.setHdrToneMapping($0) }
    }

    var colorTempBinding: Binding<Int> {
        intBinding({ self.snapshot.colorTemp }) { self.setColorTemp($0) }
    }

    var gamutBinding: Binding<Int> {
        intBinding({ self.snapshot.colorSpace }) { self.setGamut($0) }
    }

    var localDimmingBinding: Binding<Int> {
        intBinding({ self.snapshot.localDimming }) { self.setLocalDimming($0) }
    }

    var gammaBinding: Binding<Int> {
        intBinding({ self.snapshot.gamma }) { self.setGamma($0) }
    }

    var gammaOffsetBinding: Binding<Int> {
        intBinding({ self.snapshot.gammaOffset }) { self.setGammaOffset($0) }
    }

    var soundModeBinding: Binding<Int> {
        intBinding({ self.snapshot.soundMode }) { self.setSoundMode($0) }
    }

    var audioOutputBinding: Binding<Int> {
        intBinding({ self.snapshot.audioOutputDevice }) { self.setAudioOutputDevice($0) }
    }

    var usbCTypeBinding: Binding<Int> {
        intBinding({ self.snapshot.usbCType }) { self.setUsbCType($0) }
    }

    var usbPowerSupplyBinding: Binding<Int> {
        intBinding({ self.snapshot.usbPowerSupply }) { self.setUsbPowerSupply($0) }
    }

    var monitorMutedBinding: Binding<Bool> {
        Binding(
            get: { self.snapshot.muted ?? false },
            set: { self.setMonitorMuted($0) }
        )
    }

    func eqLevel(_ index: Int) -> Int? {
        guard snapshot.eqLevels.indices.contains(index) else { return nil }
        return snapshot.eqLevels[index]
    }

    var dynamicDefinitionBinding: Binding<Int> {
        intBinding({ self.snapshot.dynamicDefinition }) { self.setDynamicDefinition($0) }
    }

    var responseTimeBinding: Binding<Int> {
        intBinding({ self.snapshot.responseTime }) { self.setResponseTime($0) }
    }

    var lightModeBinding: Binding<Int> {
        intBinding({ self.snapshot.lightMode }) { self.setLightMode($0) }
    }

    var lightColorTempBinding: Binding<Int> {
        intBinding({ self.snapshot.lightColorTemp }) { self.setLightColorTemp($0) }
    }

    var lightColorBinding: Binding<Int> {
        intBinding({ self.snapshot.lightColorValue }) { self.setLightColor($0) }
    }

    var lightSensorBinding: Binding<Bool> {
        Binding(
            get: { self.snapshot.lightSensor ?? false },
            set: { self.setLightSensor($0) }
        )
    }

    var systemHDRBinding: Binding<Bool> {
        Binding(
            get: { self.systemHDRState.isEnabled },
            set: { self.setSystemHDREnabled($0) }
        )
    }

    var autoCheckForUpdatesBinding: Binding<Bool> {
        Binding(
            get: { self.autoCheckForUpdates },
            set: { self.autoCheckForUpdates = $0 }
        )
    }

    var crosshairBinding: Binding<Int> {
        intBinding({ self.snapshot.crosshair }) { self.setCrosshair($0) }
    }

    var dynamicCrosshairBinding: Binding<Int> {
        intBinding({ self.snapshot.dynamicCrosshair }) {
            self.setGameFeature(.dynamicCrosshair, value: $0)
        }
    }

    var scopeBinding: Binding<Int> {
        intBinding({ self.snapshot.scope }) {
            self.setGameFeature(.scope, value: $0)
        }
    }

    var scopeNightBinding: Binding<Int> {
        intBinding({ self.snapshot.scopeNight }) {
            self.setGameFeature(.scopeNight, value: $0)
        }
    }

    var fpsCounterBinding: Binding<Int> {
        intBinding({ self.snapshot.fpsCounter }) {
            self.setGameFeature(.fpsCounter, value: $0)
        }
    }

    var stopwatchBinding: Binding<Int> {
        intBinding({ self.snapshot.stopwatch }) {
            self.setGameFeature(.stopwatch, value: $0)
        }
    }

    var timerBinding: Binding<Int> {
        intBinding({ self.snapshot.timer }) {
            self.setGameFeature(.timer, value: $0)
        }
    }

    var mode320Binding: Binding<Bool> {
        Binding(
            get: { self.snapshot.mode320Hz ?? false },
            set: { self.setMode320($0) }
        )
    }

    var freesyncBinding: Binding<Bool> {
        Binding(
            get: { self.snapshot.freesync ?? false },
            set: { self.setFreesync($0) }
        )
    }
}
