import XCTest
@testable import GProCopilot

final class AudioExpansionTests: XCTestCase {
    private actor FakeSession: MonitorSessionProtocol {
        var state: MonitorSessionState = .disconnected
        var capabilities: MonitorCapabilities = .full
        var deviceState = MonitorDeviceState(volume: 40, muted: false, backlight: 60)
        var settings: [String: String] = [:]
        var systemSettings: [String: String] = [:]
        var desktopActive: Bool?

        var sound = SoundEffectState(
            activeModeId: 0, dapSurround: 0, dapDialogueEnhance: 0,
            dapBassEnhance: 0, eqLevels: [0, 0, 0, 0, 0], outputDevice: 0)

        var soundModeIds: [Int] = []
        var eqBatches: [[Int]] = []
        var dapCalls: [String: Int] = [:]
        var outputCalls: [Int] = []
        var usbCalls: [(Int?, Int?)] = []
        var jniSets: [(String, Int, Int)] = []
        var jniValues: [String: String] = [:]
        var failingJniKeys: Set<String> = []
        var settingSets: [(String, String, String)] = []
        var settingsReads: [[String]] = []
        var settingsNamespaces: [String] = []
        var failJniBatchReads = false
        var failSystemReads = false
        var jniBatchReads: [[String]] = []
        var soundCallCount = 0

        private var continuation: AsyncStream<MonitorSessionEvent>.Continuation?

        func setConnected() {
            let endpoint = try! AgentEndpoint(host: "192.0.2.20", port: 39876)
            state = .connected(endpoint, capabilities)
            continuation?.yield(.stateChanged(state))
        }

        func setCapabilities(_ value: MonitorCapabilities) { capabilities = value }
        func setFailJniBatchReads(_ value: Bool) { failJniBatchReads = value }
        func setFailSystemReads(_ value: Bool) { failSystemReads = value }
        func setSound(_ newValue: SoundEffectState) { sound = newValue }
        func setDesktopActive(_ value: Bool?) { desktopActive = value }
        func setJniValues(_ values: [String: String]) { jniValues = values }
        func setFailingJniKeys(_ keys: Set<String>) { failingJniKeys = keys }

        func subscribe() async -> AsyncStream<MonitorSessionEvent> {
            AsyncStream { continuation in
                self.continuation = continuation
                continuation.yield(.stateChanged(state))
            }
        }

        func connect(to endpoint: AgentEndpoint,
                     credentials: AgentCredentials) async throws -> MonitorCapabilities {
            setConnected()
            return capabilities
        }

        func disconnect() async {
            state = .disconnected
            continuation?.yield(.stateChanged(state))
        }

        func ping() async throws -> TimeInterval { 0.005 }

        func fetchState() async throws -> MonitorDeviceState {
            try await fetchState(includeDesktop: false)
        }

        func fetchState(includeDesktop: Bool) async throws -> MonitorDeviceState {
            var result = deviceState
            if includeDesktop { result.desktopActive = desktopActive }
            return result
        }

        func setVolume(_ value: Int, unmute: Bool) async throws -> MonitorDeviceState {
            deviceState.volume = value
            return deviceState
        }

        func setMuted(_ muted: Bool) async throws -> MonitorDeviceState {
            deviceState.muted = muted
            return deviceState
        }

        func setBacklight(_ value: Int) async throws -> Int { value }

        func rampBacklight(to value: Int, durationMs: Int) async throws {}

        func getSettings(_ keys: [String]) async throws -> [String: String] {
            try await getSettings(keys, namespace: "global")
        }

        func getSettings(_ keys: [String], namespace: String) async throws -> [String: String] {
            settingsReads.append(keys)
            settingsNamespaces.append(namespace)
            if namespace == "system", failSystemReads {
                throw MonitorSessionError.commandFailed("System settings unavailable")
            }
            let source = namespace == "system" ? systemSettings : settings
            return source.filter { keys.contains($0.key) }
        }

        func setSetting(_ key: String, value: String) async throws {
            try await setSetting(key, value: value, namespace: "global")
        }

        func setSetting(_ key: String, value: String, namespace: String) async throws {
            settingSets.append((key, value, namespace))
            if namespace == "system" {
                systemSettings[key] = value
            } else {
                settings[key] = value
            }
        }

        func jniBatchGet(_ keys: [String]) async throws -> [String: String] {
            jniBatchReads.append(keys)
            if failJniBatchReads { throw MonitorSessionError.commandFailed("JNI unavailable") }
            return jniValues.filter { keys.contains($0.key) }
        }

        func jniSet(_ key: String, value: Int, upd: Int) async throws {
            if failingJniKeys.contains(key) {
                throw NSError(domain: "FakeSession", code: 1)
            }
            jniSets.append((key, value, upd))
        }

        func jniColorGains(red: Int, green: Int, blue: Int) async throws {}

        func jniHdrToneMapping(_ value: Int, upd: Int) async throws {}

        func setColorfulLed(mode: String, illumination: Int?,
                            colorTemp: Int?, colorValue: Int?) async throws {}

        func refreshPq() async throws {}

        func switchSource(_ input: Int) async throws {}

        func soundEffectGet() async throws -> SoundEffectState { sound }

        func soundEffectSet(_ params: [String: Any]) async throws -> SoundEffectState {
            soundCallCount += 1
            if let mode = params["modeId"] as? Int {
                soundModeIds.append(mode)
                sound.activeModeId = mode
            }
            if let levels = params["eqLevels"] as? [Int] {
                eqBatches.append(levels)
                if levels.count == SoundEffectState.eqBandCount {
                    sound.eqLevels = levels
                }
                sound.activeModeId = 100
            }
            for key in ["dapSurround", "dapDialogueEnhance", "dapBassEnhance"] {
                guard let value = params[key] as? Int else { continue }
                dapCalls[key] = value
                switch key {
                case "dapSurround": sound.dapSurround = value
                case "dapDialogueEnhance": sound.dapDialogueEnhance = value
                default: sound.dapBassEnhance = value
                }
                sound.activeModeId = 100
            }
            if let output = params["outputDevice"] as? Int {
                outputCalls.append(output)
                sound.outputDevice = output
            }
            if params["resetCustom"] as? Bool == true {
                sound = SoundEffectState(
                    activeModeId: 100, dapSurround: 0, dapDialogueEnhance: 0,
                    dapBassEnhance: 0, eqLevels: [0, 0, 0, 0, 0],
                    outputDevice: sound.outputDevice)
            }
            return sound
        }

        func usbCSet(usbCType: Int?, usbPowerSupply: Int?) async throws {
            usbCalls.append((usbCType, usbPowerSupply))
            if let usbCType { systemSettings["current_usb_c_type"] = String(usbCType) }
            if let usbPowerSupply {
                systemSettings["current_usb_power_supply"] = String(usbPowerSupply)
            }
        }
    }

    private func makePipeline() async -> (ControlPipeline, FakeSession) {
        let session = FakeSession()
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        return (pipeline, session)
    }

    // MARK: - 声音

    func testAudioRefreshLoadsPresetAndOutput() async throws {
        let (pipeline, session) = await makePipeline()
        await session.setSound(SoundEffectState(
            activeModeId: 4, dapSurround: 0, dapDialogueEnhance: 5,
            dapBassEnhance: 0, eqLevels: [-5, -3, 2, 2, -2], outputDevice: 8))
        await pipeline.refresh(.audio)
        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.volume, 40)
        XCTAssertEqual(snapshot.soundMode, 4)
        XCTAssertEqual(snapshot.dapDialogueEnhance, 5)
        XCTAssertEqual(snapshot.eqLevels.compactMap { $0 }, [-5, -3, 2, 2, -2])
        XCTAssertEqual(snapshot.audioOutputDevice, 8)
    }

    func testSoundModeWriteAndReadback() async throws {
        let (pipeline, session) = await makePipeline()
        try await pipeline.setSoundMode(4)
        let modes = await session.soundModeIds
        XCTAssertEqual(modes, [4])
        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.soundMode, 4)
    }

    func testInvalidSoundModeIsRejected() async throws {
        let (pipeline, session) = await makePipeline()
        do {
            try await pipeline.setSoundMode(7)
            XCTFail("mode 7 must be rejected")
        } catch {}
        let modes = await session.soundModeIds
        XCTAssertTrue(modes.isEmpty)
    }

    func testDapClampsAndActivatesCustomPreset() async throws {
        let (pipeline, session) = await makePipeline()
        try await pipeline.setDapParam(.surround, value: 42, debounceMs: 0)
        let calls = await session.dapCalls
        XCTAssertEqual(calls["dapSurround"], 10)
        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.dapSurround, 10)
        XCTAssertEqual(snapshot.soundMode, 100)
    }

    func testEqualizerCoalescesFiveBandsIntoOnePacket() async throws {
        let (pipeline, session) = await makePipeline()
        for index in 0..<SoundEffectState.eqBandCount {
            try await pipeline.setEqualizerBand(index: index, value: index + 1,
                                                debounceMs: 80)
        }
        let deadline = Date().addingTimeInterval(2)
        var batches = await session.eqBatches
        while batches.isEmpty && Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
            batches = await session.eqBatches
        }
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(batches.first, [1, 2, 3, 4, 5])
        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.soundMode, 100)
        XCTAssertEqual(snapshot.eqBand10000, 5)
    }

    func testResetEqualizerSendsZeros() async throws {
        let (pipeline, session) = await makePipeline()
        await session.setSound(SoundEffectState(
            activeModeId: 100, dapSurround: 0, dapDialogueEnhance: 0,
            dapBassEnhance: 0, eqLevels: [4, 3, 2, 1, 0], outputDevice: 0))
        try await pipeline.resetEqualizer()
        let batches = await session.eqBatches
        XCTAssertEqual(batches.last, [0, 0, 0, 0, 0])
    }

    func testAudioOutputEnumeration() async throws {
        let (pipeline, session) = await makePipeline()
        for device in [0, 5, 8] {
            try await pipeline.setAudioOutputDevice(device)
        }
        let outputs = await session.outputCalls
        XCTAssertEqual(outputs, [0, 5, 8])
        do {
            try await pipeline.setAudioOutputDevice(1)
            XCTFail("device 1 must be rejected")
        } catch {}
    }

    // MARK: - USB-C

    func testPictureRefreshReadsUsbCSystemSettings() async throws {
        let (pipeline, session) = await makePipeline()
        try await session.setSetting("current_usb_c_type", value: "3", namespace: "system")
        try await session.setSetting("current_usb_power_supply", value: "6", namespace: "system")

        await pipeline.refresh(.picture)
        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.usbCType, 3)
        XCTAssertEqual(snapshot.usbPowerSupply, 6)
        let namespaces = await session.settingsNamespaces
        XCTAssertTrue(namespaces.contains("system"))

        try await session.setSetting("current_usb_c_type", value: "4", namespace: "system")
        try await session.setSetting("current_usb_power_supply", value: "5", namespace: "system")
        await pipeline.refresh(.picture)
        let updated = await pipeline.snapshot
        XCTAssertEqual(updated.usbCType, 4)
        XCTAssertEqual(updated.usbPowerSupply, 5)
    }

    func testPictureRefreshReadsUsbCEvenWhenJniFails() async throws {
        let (pipeline, session) = await makePipeline()
        try await session.setSetting("current_usb_c_type", value: "3", namespace: "system")
        try await session.setSetting("current_usb_power_supply", value: "6", namespace: "system")
        await session.setFailJniBatchReads(true)
        await pipeline.refresh(.picture)
        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.usbCType, 3)
        XCTAssertEqual(snapshot.usbPowerSupply, 6)
    }

    func testSystemReadFailureDoesNotBlockPictureReadback() async {
        let (pipeline, session) = await makePipeline()
        await session.setFailSystemReads(true)
        await session.setJniValues(["g_video__picture_mode": "7", "g_disp__disp_back_light": "42"])
        await pipeline.refresh(.picture)
        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.pictureMode, 0)
        XCTAssertEqual(snapshot.backlight, 42)
        XCTAssertNil(snapshot.usbCType)
    }

    func testLegacyPictureRefreshSkipsSystemSettings() async throws {
        let session = FakeSession()
        var caps = MonitorCapabilities.full
        caps.systemSettings = false
        await session.setCapabilities(caps)
        await session.setConnected()
        let pipeline = ControlPipeline(session: session)
        await session.setJniValues(["g_video__picture_mode": "7"])
        await pipeline.refresh(.picture)
        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.pictureMode, 0)
        XCTAssertNil(snapshot.usbCType)
        let namespaces = await session.settingsNamespaces
        XCTAssertEqual(namespaces, ["global"])
    }

    func testHiddenPictureModesKeepFullFirmwareDecodingAndNames() {
        // 外接源下 OSD 的「标准 / HDR 标准」对应场景 2（MTK 14）和 22（MTK 18）。
        for (raw, scene, label, isHDR) in [(14, 2, "标准", false), (18, 22, "HDR 标准", true)] {
            let decoded = MonitorCodec.decodeJni(["g_video__picture_mode": String(raw)], source: nil)
            XCTAssertEqual(decoded[.pictureMode], .int(scene))
            XCTAssertEqual(MonitorHardwareSpec.pictureModeToMtk[scene], raw)
            XCTAssertEqual(ControlOptionCatalog.Picture.sceneLabel(for: scene), label)
            XCTAssertTrue(ControlOptionCatalog.Picture.displayModes(isHDR: isHDR).contains { $0.value == scene })
        }

        // 不在三选项列表中的模式仍保留完整解码与名称。
        for (raw, scene, label, isHDR) in [(7, 0, "标准", false), (3, 5, "艳丽", false),
                                           (15, 7, "HDR 标准", true), (19, 16, "HDR 艳丽", true)] {
            let decoded = MonitorCodec.decodeJni(["g_video__picture_mode": String(raw)], source: nil)
            XCTAssertEqual(decoded[.pictureMode], .int(scene))
            XCTAssertEqual(MonitorHardwareSpec.pictureModeToMtk[scene], raw)
            XCTAssertEqual(ControlOptionCatalog.Picture.sceneLabel(for: scene), label)
            XCTAssertFalse(ControlOptionCatalog.Picture.displayModes(isHDR: isHDR).contains { $0.value == scene })
        }
    }

    func testUsbCWritesAndRefreshesSystemSettings() async throws {
        let (pipeline, session) = await makePipeline()
        try await pipeline.setUsbCType(4)
        try await pipeline.setUsbPowerSupply(5)
        let calls = await session.usbCalls
        XCTAssertEqual(calls.count, 2)
        XCTAssertEqual(calls[0].0, 4)
        XCTAssertNil(calls[0].1)
        XCTAssertNil(calls[1].0)
        XCTAssertEqual(calls[1].1, 5)
        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.usbCType, 4)
        XCTAssertEqual(snapshot.usbPowerSupply, 5)
    }

    func testInvalidUsbCValuesAreRejected() async throws {
        let (pipeline, _) = await makePipeline()
        do {
            try await pipeline.setUsbCType(5)
            XCTFail("type 5 must be rejected")
        } catch {}
        do {
            try await pipeline.setUsbPowerSupply(4)
            XCTFail("power 4 must be rejected")
        } catch {}
    }

    func testSourceRefreshReadsDesktopState() async throws {
        let (pipeline, session) = await makePipeline()
        await session.setDesktopActive(true)
        await pipeline.refresh(.source)
        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.isDesktopSource, true)
        XCTAssertEqual(snapshot.activeSourceName, "桌面")
    }

    // MARK: - 画质扩展

    func testPictureExtensionWritesMirrorSettings() async throws {
        let (pipeline, session) = await makePipeline()
        try await pipeline.setLowBlueLight(55)
        try await pipeline.setGamma(1)
        try await pipeline.setGammaOffset(3)
        try await pipeline.setBlackStretch(2)
        try await pipeline.setHdmiRgbRange(1)

        let jni = await session.jniSets
        XCTAssertTrue(jni.contains { $0.0 == "g_video__vid_blue_light" && $0.1 == 55 })
        XCTAssertTrue(jni.contains { $0.0 == "g_video__vid_gamma_mode" && $0.1 == 1 })
        XCTAssertTrue(jni.contains { $0.0 == "g_disp__disp_gamma" && $0.1 == 8 })
        XCTAssertTrue(jni.contains { $0.0 == "g_video__vid_black_stretch" && $0.1 == 2 })
        XCTAssertTrue(jni.contains { $0.0 == "g_fusion_picture__hdmi_rgb_range" && $0.1 == 1 })

        let mirrors = await session.settingSets
        XCTAssertTrue(mirrors.contains { $0.0 == "picture_blue_light" && $0.1 == "55" })
        XCTAssertTrue(mirrors.contains { $0.0 == "picture_gamma_mode" && $0.1 == "1" })
        XCTAssertTrue(mirrors.contains { $0.0 == "picture_gamma" && $0.1 == "8" })
        XCTAssertTrue(mirrors.contains { $0.0 == "picture_black_stretch" && $0.1 == "2" })
        XCTAssertTrue(mirrors.contains { $0.0 == "tv_picture_video_hdmi_rgb_range" && $0.1 == "1" })

        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.gamma, 1)
        XCTAssertEqual(snapshot.gammaOffset, 3)
    }

    func testGammaModeClampsToFirmwareEnum() async throws {
        let (pipeline, session) = await makePipeline()
        try await pipeline.setGamma(5)
        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.gamma, 1)
        let jni = await session.jniSets.filter { $0.0 == "g_video__vid_gamma_mode" }
        XCTAssertEqual(jni.map(\.1), [1])
        let mirrors = await session.settingSets.filter { $0.0 == "picture_gamma_mode" }
        XCTAssertEqual(mirrors.map(\.1), ["1"])
    }

    func testGammaOffsetMapsEveryUIValueToFirmwareRaw() async throws {
        let (pipeline, session) = await makePipeline()
        let expected: [(Int, Int)] = [
            (-4, 4), (-3, 5), (-2, 3), (-1, 6), (0, 2),
            (1, 7), (2, 1), (3, 8), (4, 9),
        ]
        for (ui, _) in expected {
            try await pipeline.setGammaOffset(ui)
        }
        let jni = await session.jniSets.filter { $0.0 == "g_disp__disp_gamma" }
        XCTAssertEqual(jni.map(\.1), expected.map(\.1))
        let mirrors = await session.settingSets.filter { $0.0 == "picture_gamma" }
        XCTAssertEqual(mirrors.map(\.1), expected.map { String($0.1) })
        let snapshot = await pipeline.snapshot
        XCTAssertEqual(snapshot.gammaOffset, 4)
    }

    func testGammaOffsetCodecIgnoresUnknownFirmwareValues() {
        let jni = MonitorCodec.decodeJni([
            "g_disp__disp_gamma": "0",
        ], source: nil)
        XCTAssertNil(jni[.gammaOffset])
        let settings = MonitorCodec.decodeSettings(["picture_gamma": "10"])
        XCTAssertNil(settings[.gammaOffset])
    }

    func testGammaOffsetRollsBackOnWriteFailure() async throws {
        let (pipeline, session) = await makePipeline()
        await session.setJniValues(["g_disp__disp_gamma": "6"])
        await pipeline.refresh(.picture)
        let before = await pipeline.snapshot.gammaOffset
        XCTAssertEqual(before, -1)
        await session.setFailingJniKeys(["g_disp__disp_gamma"])
        do {
            try await pipeline.setGammaOffset(4)
            XCTFail("写入失败必须抛出")
        } catch {}
        let after = await pipeline.snapshot.gammaOffset
        XCTAssertEqual(after, before)
    }

    func testPictureModeSchedulesDelayedRefresh() async throws {
        let (pipeline, session) = await makePipeline()
        await pipeline.configurePictureRefreshDelay(20_000_000)
        try await pipeline.setPictureMode(9)
        let deadline = Date().addingTimeInterval(2)
        var reads = await session.settingsReads
        while !reads.contains(where: { $0.contains("picture_mode") }), Date() < deadline {
            try await Task.sleep(for: .milliseconds(5))
            reads = await session.settingsReads
        }
        XCTAssertFalse(reads.isEmpty)
        XCTAssertTrue(reads.contains { $0.contains("picture_mode") })
    }

    // MARK: - 编解码 / 能力位 / 方案兼容

    func testCodecDecodesExpansionKeys() {
        let settings = MonitorCodec.decodeSettings([
            "picture_blue_light": "12",
            "picture_gamma_mode": "1",
            "picture_gamma": "8",
            "picture_black_stretch": "3",
            "tv_picture_video_hdmi_rgb_range": "1",
        ])
        XCTAssertEqual(settings[.lowBlueLight]?.intValue, 12)
        XCTAssertEqual(settings[.gamma]?.intValue, 1)
        XCTAssertEqual(settings[.gammaOffset]?.intValue, 3)
        XCTAssertEqual(settings[.blackStretch]?.intValue, 3)
        XCTAssertEqual(settings[.hdmiRgbRange]?.intValue, 1)

        let jni = MonitorCodec.decodeJni([
            "g_video__vid_gamma_mode": "1",
            "g_video__vid_blue_light": "20",
            "g_disp__disp_gamma": "0",
            "g_video__vid_black_stretch": "2",
            "g_fusion_picture__hdmi_rgb_range": "0",
        ], source: 30)
        XCTAssertEqual(jni[.gamma]?.intValue, 1)
        XCTAssertEqual(jni[.lowBlueLight]?.intValue, 20)
        XCTAssertNil(jni[.gammaOffset])
        XCTAssertEqual(jni[.blackStretch]?.intValue, 2)
        XCTAssertEqual(jni[.hdmiRgbRange]?.intValue, 0)

        let system = MonitorCodec.decodeSystemSettings([
            "current_usb_c_type": "4",
            "current_usb_power_supply": "5",
        ])
        XCTAssertEqual(system[.usbCType]?.intValue, 4)
        XCTAssertEqual(system[.usbPowerSupply]?.intValue, 5)
    }

    func testCapabilitiesTreatNewBitsAsOptIn() {
        let legacy = MonitorCapabilities.parse(from: [
            "versionCode": 8,
            "versionName": "1.6",
            "jniExec": 1,
            "jniWrite": 1,
        ])
        XCTAssertFalse(legacy.soundEffect)
        XCTAssertFalse(legacy.usbCControl)
        XCTAssertFalse(legacy.systemSettings)

        let current = MonitorCapabilities.parse(from: [
            "versionCode": 9,
            "soundEffect": 1,
            "usbCControl": 1,
            "systemSettings": 1,
        ])
        XCTAssertTrue(current.soundEffect)
        XCTAssertTrue(current.usbCControl)
        XCTAssertTrue(current.systemSettings)
    }

    func testLegacyProfileJSONDecodesWithoutExpansionFields() throws {
        let json = """
        {"pictureMode":14,"lightSensor":true,"backlight":50,"brightness":50,
         "contrast":50,"saturation":50,"hue":50,"sharpness":0,"colorTemp":1,
         "localDimming":0,"dynamicDefinition":0,"responseTime":1,"colorSpace":0}
        """
        let settings = try JSONDecoder().decode(
            DisplayProfileSettings.self, from: Data(json.utf8))
        XCTAssertNil(settings.lowBlueLight)
        XCTAssertNil(settings.gamma)
        XCTAssertNil(settings.gammaOffset)
        XCTAssertNil(settings.blackStretch)
        XCTAssertNil(settings.hdmiRgbRange)
    }

    func testExpansionProfileFieldsRoundTrip() throws {
        let settings = DisplayProfileSettings(
            pictureMode: 14, lightSensor: false, backlight: 50, brightness: 50,
            contrast: 50, saturation: 50, hue: 50, sharpness: 0, colorTemp: 1,
            rgbGains: nil, localDimming: 0, dynamicDefinition: 0, responseTime: 1,
            colorSpace: 0, hdrToneMapping: nil, freesync: nil,
            lowBlueLight: 30, gamma: 1, gammaOffset: 3, blackStretch: 2,
            hdmiRgbRange: 1)
        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(DisplayProfileSettings.self, from: data)
        XCTAssertEqual(decoded, settings)
    }
}
