import CoreGraphics
import XCTest
@testable import GProCopilot

/// HUD 的屏幕选择、菜单栏间距、图标中轴与边界夹紧规则。
final class HUDLayoutTests: XCTestCase {
    private let panel = CGSize(width: 236, height: 48)
    private let wide = CGRect(x: 0, y: 0, width: 1512, height: 950)

    func testPanelSitsJustBelowMenuBar() {
        let origin = TopCapsuleHUD.Layout.origin(panelSize: panel, visibleFrame: wide, iconFrame: nil)
        XCTAssertEqual(origin.y, 950 - 48 - 8)
    }

    /// 全屏隐藏菜单栏时 visibleFrame 与 frame 相同，仍然只留 8 pt 间距。
    func testPanelStaysInsideVisibleFrameWhenMenuBarIsHidden() {
        let fullScreen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let origin = TopCapsuleHUD.Layout.origin(panelSize: panel, visibleFrame: fullScreen, iconFrame: nil)
        XCTAssertEqual(origin.y, 982 - 48 - 8)
    }

    func testIconOnThisScreenCentersPanelOnIconAxis() {
        let icon = CGRect(x: 1280, y: 960, width: 24, height: 24)
        let origin = TopCapsuleHUD.Layout.origin(panelSize: panel, visibleFrame: wide, iconFrame: icon)
        XCTAssertEqual(origin.x, 1292 - 236 / 2)
        XCTAssertEqual(origin.y, 950 - 48 - 8)
    }

    func testPanelShiftsRightWhenIconIsNearLeftEdge() {
        let icon = CGRect(x: 20, y: 960, width: 20, height: 20)
        let origin = TopCapsuleHUD.Layout.origin(panelSize: panel, visibleFrame: wide, iconFrame: icon)
        XCTAssertEqual(origin.x, wide.minX + 12)
    }

    func testPanelShiftsLeftWhenIconIsNearRightEdge() {
        let icon = CGRect(x: 1480, y: 960, width: 20, height: 20)
        let origin = TopCapsuleHUD.Layout.origin(panelSize: panel, visibleFrame: wide, iconFrame: icon)
        XCTAssertEqual(origin.x, wide.maxX - 236 - 12)
    }

    /// 多屏时图标停在另一块屏，或菜单栏被折叠 —— 调用方传 nil，回退本屏右上角。
    func testFallsBackToTopRightWithoutIconOnThisScreen() {
        let origin = TopCapsuleHUD.Layout.origin(panelSize: panel, visibleFrame: wide, iconFrame: nil)
        XCTAssertEqual(origin.x, 1512 - 236 - 16)
        XCTAssertEqual(origin.y, 950 - 48 - 8)
    }

    func testNarrowScreenKeepsPanelAtLeadingEdge() {
        let narrow = CGRect(x: 0, y: 0, width: 200, height: 600)
        let icon = CGRect(x: 190, y: 610, width: 20, height: 20)
        let origin = TopCapsuleHUD.Layout.origin(panelSize: panel, visibleFrame: narrow, iconFrame: icon)
        XCTAssertEqual(origin.x, 12)
        XCTAssertGreaterThanOrEqual(origin.x, narrow.minX)
    }

    func testCrossScreenIconProjectsRightOffsetToTargetScreen() {
        let host = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let target = CGRect(x: 1512, y: 0, width: 1920, height: 1080)
        let icon = CGRect(x: 1280, y: 960, width: 24, height: 24)
        let projected = TopCapsuleHUD.Layout.projectedIconFrame(
            itemFrame: icon, hostScreenFrame: host, targetScreenFrame: target)
        guard let projected else { return XCTFail("投影不应失败") }
        XCTAssertEqual(projected.width, icon.width)
        XCTAssertEqual(projected.height, icon.height)
        XCTAssertEqual(projected.maxX, target.maxX - (host.maxX - icon.maxX))
        XCTAssertEqual(projected.maxY, target.maxY)

        let origin = TopCapsuleHUD.Layout.origin(panelSize: panel, visibleFrame: target,
                                                 iconFrame: projected)
        XCTAssertEqual(origin.x, projected.midX - panel.width / 2)
        XCTAssertEqual(origin.y, target.maxY - panel.height - 8)
        XCTAssertNil(TopCapsuleHUD.Layout.projectedIconFrame(
            itemFrame: .zero, hostScreenFrame: host, targetScreenFrame: target))
    }

    func testTargetScreenPrefersMouseLocation() {
        let frames = [CGRect(x: 0, y: 0, width: 1512, height: 982),
                      CGRect(x: 1512, y: 0, width: 1920, height: 1080)]
        XCTAssertEqual(TopCapsuleHUD.Layout.screenIndex(containing: CGPoint(x: 100, y: 100), frames: frames), 0)
        XCTAssertEqual(TopCapsuleHUD.Layout.screenIndex(containing: CGPoint(x: 2000, y: 400), frames: frames), 1)
        XCTAssertNil(TopCapsuleHUD.Layout.screenIndex(containing: CGPoint(x: -400, y: 400), frames: frames))
    }
}
