import XCTest
@testable import GProCopilot

/// 真实信号域（video.info）与画面模式推算的优先级。
final class MonitorSnapshotTests: XCTestCase {
    /// signalIsHDR 为 false 时，滞留的 HDR pictureMode 不得把 UI 留在 HDR 域。
    func testSignalDomainOverridesStaleHDRPictureMode() {
        var snapshot = MonitorSnapshot.empty
        snapshot.pictureMode = 15 // HDR 游戏（滞留）
        snapshot.signalIsHDR = false

        XCTAssertFalse(snapshot.isHDR)
    }

    /// 信号域为 HDR 时，即使画面模式仍是 SDR 值也应显示为 HDR。
    func testSignalDomainOverridesSDRPictureMode() {
        var snapshot = MonitorSnapshot.empty
        snapshot.pictureMode = 4 // SDR 游戏
        snapshot.signalIsHDR = true

        XCTAssertTrue(snapshot.isHDR)
    }

    /// 旧 Agent 没有信号域读数时回退到 pictureMode 推算。
    func testFallsBackToPictureModeWhenSignalDomainUnknown() {
        var snapshot = MonitorSnapshot.empty
        snapshot.pictureMode = 15
        XCTAssertNil(snapshot.signalIsHDR)
        XCTAssertTrue(snapshot.isHDR)

        snapshot.pictureMode = 4
        XCTAssertFalse(snapshot.isHDR)
    }

    /// 断链重置使用 .empty，信号域必须一并清空。
    func testEmptySnapshotClearsSignalDomain() {
        var snapshot = MonitorSnapshot.empty
        snapshot.signalIsHDR = false
        snapshot.pictureMode = 15

        snapshot = .empty
        XCTAssertNil(snapshot.signalIsHDR)
        XCTAssertNil(snapshot.pictureMode)
    }
}
