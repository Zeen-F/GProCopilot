import AppKit
import SwiftUI
import XCTest
@testable import GProCopilot

/// 声音页与显示页在三档窗口宽度下的托管检查。
@MainActor
final class AudioLayoutTests: XCTestCase {
    private let widths: [CGFloat] = [900, 1100, 1450]

    private func detailWidth(for windowWidth: CGFloat) -> CGFloat {
        let layoutClass = WindowLayoutClass(width: windowWidth)
        let sidebar = layoutClass == .compact
            ? AppSpacing.sidebarCompactIdealWidth
            : AppSpacing.sidebarIdealWidth
        return windowWidth - sidebar
    }

    private func makeState() -> AppState {
        let defaultsName = "AudioLayoutTests.\(UUID())"
        let defaults = UserDefaults(suiteName: defaultsName)!
        addTeardownBlock { defaults.removePersistentDomain(forName: defaultsName) }
        return AppState(
            session: MonitorSession(),
            defaults: defaults,
            isMonitorAttached: { false })
    }

    private func makeConnectedDisplayState(pictureOverrides: [String: String] = [:],
                                           powerSupply: Int = 6) async -> AppState {
        let session = RecordingMonitorSession()
        await session.setConnected()
        await session.setSystemSettings(["current_usb_c_type": "3", "current_usb_power_supply": String(powerSupply)])
        await session.setSettings([
            "picture_mode": "7", "picture_backlight": "38", "picture_brightness": "50", "picture_contrast": "50",
            "picture_saturation": "50", "picture_hue": "50", "picture_sharpness": "0",
            "picture_color_temperature": "2", "picture_local_dimming": "0",
            "picture_response_time": "1", "picture_gamma_mode": "0", "picture_gamma": "2",
            "tv_picture_light_sensor": "0", "picture_black_stretch": "0",
            "tv_picture_video_hdmi_rgb_range": "0", "tv_picture_video_color_space": "0",
        ].merging(pictureOverrides) { _, new in new })
        let name = "DisplayLayoutTests.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        let state = AppState(session: session, defaults: defaults, isMonitorAttached: { true })
        let deadline = Date().addingTimeInterval(2)
        while !state.isConnected && Date() < deadline { await Task.yield() }
        XCTAssertTrue(state.supportsUsbCControl, "布局检查必须包含 USB-C 卡片")
        state.onNativePageAppear(.picture)
        let readDeadline = Date().addingTimeInterval(2)
        while (!state.loadingPages.isEmpty || state.snapshot.pictureMode == nil) && Date() < readDeadline {
            await Task.yield()
        }
        return state
    }

    func testAudioViewHostsAtAllWindowWidths() {
        let state = makeState()
        for width in widths {
            let proposed = detailWidth(for: width)
            let host = NSHostingView(
                rootView: AudioView()
                    .environmentObject(state)
                    .environment(\.windowLayoutClass, WindowLayoutClass(width: width))
                    .frame(width: proposed))
            host.frame = NSRect(x: 0, y: 0, width: proposed, height: 1200)
            host.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(host.fittingSize.width, proposed + 1,
                                     "声音页在 \(width)pt 窗口下横向越界")
            XCTAssertGreaterThan(host.fittingSize.height, 0)
        }
    }

    func testDisplayViewHostsUsbCControlsAtAllWindowWidths() async {
        let state = await makeConnectedDisplayState()
        XCTAssertEqual(state.snapshot.pictureMode, 0)
        XCTAssertEqual(state.usbCTypeBinding.wrappedValue, 3)
        XCTAssertEqual(state.usbPowerSupplyBinding.wrappedValue, 6)
        for width in widths {
            let proposed = detailWidth(for: width)
            let host = NSHostingView(
                rootView: DisplayView()
                    .environmentObject(state)
                    .environment(\.windowLayoutClass, WindowLayoutClass(width: width))
                    .frame(width: proposed))
            host.frame = NSRect(x: 0, y: 0, width: proposed, height: 1800)
            host.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(host.fittingSize.width, proposed + 1,
                                     "显示页在 \(width)pt 窗口下横向越界")
            XCTAssertGreaterThan(host.fittingSize.height, 0)
        }
    }

    func testExternalSliderUpdatesAnimateOnlyAfterInitialSync() {
        XCTAssertFalse(ControlSlider.shouldAnimateExternalValueChange(
            isDragging: false, didSyncInitialValue: false))
        XCTAssertFalse(ControlSlider.shouldAnimateExternalValueChange(
            isDragging: true, didSyncInitialValue: true))
        XCTAssertTrue(ControlSlider.shouldAnimateExternalValueChange(
            isDragging: false, didSyncInitialValue: true))
    }
}
