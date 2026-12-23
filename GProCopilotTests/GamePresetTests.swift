import XCTest
@testable import GProCopilot

final class GamePresetTests: XCTestCase {
    func testSDRPresetRawValuesMatchPhysicalSampling() {
        XCTAssertEqual(GamePreset.individual.rawMTK(isHDR: false), 10)
        XCTAssertEqual(GamePreset.fps.rawMTK(isHDR: false), 64)
        XCTAssertEqual(GamePreset.rpg.rawMTK(isHDR: false), 65)
        XCTAssertEqual(GamePreset.rts.rawMTK(isHDR: false), 66)
        XCTAssertEqual(GamePreset.moba.rawMTK(isHDR: false), 67)
        XCTAssertEqual(GamePreset.spt.rawMTK(isHDR: false), 68)
    }

    func testHDRPresetRawValuesMatchPhysicalSampling() {
        XCTAssertEqual(GamePreset.individual.rawMTK(isHDR: true), 16)
        XCTAssertEqual(GamePreset.fps.rawMTK(isHDR: true), 25)
        XCTAssertEqual(GamePreset.rpg.rawMTK(isHDR: true), 26)
        XCTAssertEqual(GamePreset.rts.rawMTK(isHDR: true), 27)
        XCTAssertEqual(GamePreset.moba.rawMTK(isHDR: true), 28)
        XCTAssertEqual(GamePreset.spt.rawMTK(isHDR: true), 29)
    }

    func testRawValueDecodingCoversBothSignalDomains() {
        for preset in GamePreset.allCases {
            XCTAssertEqual(GamePreset(rawMTK: preset.rawMTK(isHDR: false)), preset)
            XCTAssertEqual(GamePreset(rawMTK: preset.rawMTK(isHDR: true)), preset)
        }
    }

    /// preset 24 与 scene 24（杜比视界 FILMMAKER MODE）必须保持互不干扰。
    func testPresetDomainDoesNotContaminateScene24() {
        XCTAssertNil(GamePreset(rawMTK: 24))
        XCTAssertEqual(ControlOptionCatalog.Picture.sceneLabels[24], "杜比视界 FILMMAKER MODE")
        XCTAssertNil(ControlOptionCatalog.Picture.sceneLabels[GamePreset.fps.rawMTK(isHDR: false)])
        XCTAssertEqual(ControlOptionCatalog.Picture.sceneLabel(for: 2), "标准")
        XCTAssertEqual(ControlOptionCatalog.Picture.sceneLabel(for: 22), "HDR 标准")
        XCTAssertEqual(ControlOptionCatalog.Picture.sceneLabel(for: 15), "HDR 游戏")
        XCTAssertEqual(ControlOptionCatalog.Picture.sceneLabel(for: 17), "HDR 电影")
        XCTAssertEqual(ControlOptionCatalog.Picture.sceneLabel(for: 0), "标准")
        XCTAssertEqual(ControlOptionCatalog.Picture.sceneLabel(for: 7), "HDR 标准")
        XCTAssertFalse(ControlOptionCatalog.Picture.sceneLabels.values.contains { $0.contains("Dolby Vision") })
    }

    /// 概览页仍然只有三个主模式；六种 SDR/HDR 子场景统一归入游戏 / HDR 游戏。
    func testOverviewGroupsEveryPresetIntoThreeChoiceGameMode() {
        XCTAssertEqual(ControlOptionCatalog.Picture.displayModes(isHDR: false).count, 3)
        XCTAssertEqual(ControlOptionCatalog.Picture.displayModes(isHDR: true).count, 3)
        XCTAssertEqual(ControlOptionCatalog.Picture.displayModes(isHDR: false).map(\.value), [2, 3, 4])
        XCTAssertEqual(ControlOptionCatalog.Picture.displayModes(isHDR: true).map(\.value), [22, 17, 15])
        for preset in GamePreset.allCases {
            XCTAssertEqual(MonitorHardwareSpec.uiPictureMode(
                fromMtk: preset.rawMTK(isHDR: false)), 4)
            XCTAssertEqual(MonitorHardwareSpec.uiPictureMode(
                fromMtk: preset.rawMTK(isHDR: true)), 15)
        }
        XCTAssertTrue(MonitorHardwareSpec.isHDRPictureMode(22))
        XCTAssertTrue(MonitorHardwareSpec.isHDRPictureMode(7))
        XCTAssertTrue(MonitorHardwareSpec.isHDRPictureMode(15))
        XCTAssertTrue(MonitorHardwareSpec.isHDRPictureMode(17))
        XCTAssertTrue(MonitorHardwareSpec.isGamePictureMode(15))
        XCTAssertFalse(MonitorHardwareSpec.isGamePictureMode(22))
        XCTAssertFalse(MonitorHardwareSpec.isGamePictureMode(17))
        let hdrGameSnapshot = MonitorSnapshot(pictureMode: 15)
        XCTAssertTrue(hdrGameSnapshot.isHDR)
        XCTAssertTrue(hdrGameSnapshot.isGameMode)
    }

    func testSettingsCodecKeepsRawPresetAndExposesTypedPreset() {
        let decoded = MonitorCodec.decodeSettings(["picture_preset_scenario": "64"])
        XCTAssertEqual(decoded[.presetScenario]?.intValue, 64)
        XCTAssertEqual(decoded[.gamePreset]?.intValue, 64)

        let standard = MonitorCodec.decodeSettings(["picture_preset_scenario": "14"])
        XCTAssertEqual(standard[.presetScenario]?.intValue, 14)
        // 非游戏值也必须写入字段，否则旧子场景不会被清掉。
        XCTAssertEqual(standard[.gamePreset]?.intValue, 14)
    }

    func testJniCodecDecodesAuthoritativePresetKey() {
        let decoded = MonitorCodec.decodeJni(["g_video__preset_picture_mode": "68"], source: 29)
        XCTAssertEqual(decoded[.gamePreset]?.intValue, 68)
        // 非游戏值同样写入，供快照清除旧高亮。
        XCTAssertEqual(MonitorCodec.decodeJni(
            ["g_video__preset_picture_mode": "30"], source: 29)[.gamePreset]?.intValue, 30)
    }

    func testSnapshotTypedPresetClearsWhenCodecReportsNonGameValue() {
        var snapshot = MonitorSnapshot()
        snapshot.pictureMode = 4
        snapshot.presetScenario = 64
        snapshot.gamePresetRaw = 64
        XCTAssertEqual(snapshot.gamePreset, .fps)

        let decoded = MonitorCodec.decodeSettings(["picture_preset_scenario": "14"])
        for (field, value) in decoded { snapshot[field] = value }
        XCTAssertNil(snapshot.gamePreset, "切回标准模式后必须清除旧子场景")
    }

    func testSnapshotTypedPresetStaysNilOutsideGamePresetState() {
        var snapshot = MonitorSnapshot()
        snapshot.pictureMode = 2
        snapshot.presetScenario = 14
        XCTAssertNil(snapshot.gamePreset)

        snapshot.pictureMode = 4
        snapshot.presetScenario = 65
        XCTAssertEqual(snapshot.gamePreset, .rpg)

        snapshot.presetScenario = 26
        XCTAssertEqual(snapshot.gamePreset, .rpg)
    }

    func testPresetLabelsAreUserFacingChinese() {
        XCTAssertEqual(GamePreset.allCases.map(\.label),
                       ["个人设定", "FPS", "RPG", "RTS", "MOBA", "SPT"])
        XCTAssertEqual(ControlOptionCatalog.Picture.gamePresets.map(\.label),
                       GamePreset.allCases.map(\.label))
        XCTAssertEqual(ControlOptionCatalog.Picture.gamePresets.map(\.value),
                       GamePreset.allCases.map(\.rawValue))
    }
}
