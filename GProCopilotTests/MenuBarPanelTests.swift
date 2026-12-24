import AppKit
import SwiftUI
import XCTest
@testable import GProCopilot

private final class PanelCredentialsStore: AgentCredentialsStore {
    let credentials: AgentCredentials?
    init(valid: Bool) {
        credentials = valid ? try! AgentCredentials(deviceId: String(repeating: "ab", count: 16),
                                                    token: String(repeating: "cd", count: 32)) : nil
    }
    func save(_ credentials: AgentCredentials) throws {}
    func load(deviceId: String) throws -> AgentCredentials? { credentials }
    func delete(deviceId: String) throws {}
}

@MainActor
final class MenuBarPanelTests: XCTestCase {
    private func makeState(connected: Bool, savedName: String? = nil,
                           holdConnection: Bool = false) async -> AppState {
        let suite = "MenuBarPanelTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        if let savedName {
            MonitorConnectionPreferences.save(SavedMonitor(
                host: "192.0.2.42", port: 39877, deviceId: String(repeating: "ab", count: 16), model: savedName,
                adbSerial: nil, packageName: "com.silencelee.agent"), to: defaults)
        }
        let session = RecordingMonitorSession()
        if holdConnection { await session.holdConnectionAttempts() }
        await session.setConnected(connected)
        await session.setSettings(["mitv.tvplayer.hdmi.last.source": "29"])
        let state = AppState(session: session, credentialsStore: PanelCredentialsStore(valid: holdConnection),
                             defaults: defaults, isMonitorAttached: { false })
        let deadline = Date().addingTimeInterval(2)
        while (!state.hasReceivedInitialSnapshot || (connected && !state.isConnected)) && Date() < deadline {
            await Task.yield()
        }
        return state
    }

    private func savedMonitor(model: String?) -> SavedMonitor {
        SavedMonitor(host: "192.0.2.42", port: 39877, deviceId: String(repeating: "ab", count: 16),
                     model: model, adbSerial: nil, packageName: "com.silencelee.agent")
    }

    func testFailureSubtitleReplacesSavedDeviceOrDefaultHelp() {
        let error = "显示器暂时无法连接，请检查网络"
        for saved in [savedMonitor(model: "Mi Monitor"), nil] {
            XCTAssertEqual(AppMenuBarPanel.disconnectedSubtitle(savedMonitor: saved, error: error,
                                                               isConnecting: false), error)
        }
    }

    func testConnectingSubtitleSuppressesPreviousError() {
        XCTAssertEqual(AppMenuBarPanel.disconnectedSubtitle(savedMonitor: savedMonitor(model: "Mi Monitor"),
                                                           error: "上一次连接失败", isConnecting: true),
                       "上次连接：Mi Monitor")
        XCTAssertEqual(AppMenuBarPanel.disconnectedSubtitle(savedMonitor: nil, error: "上一次连接失败",
                                                           isConnecting: true),
                       "连接显示器后，即可使用快捷控制功能")
    }

    func testSavedMonitorSubtitleUsesTrimmedModelOrFallsBackToHost() {
        for (model, expected) in [("  Mi Monitor\n", "上次连接：Mi Monitor"),
                                  (nil, "上次连接：192.0.2.42"),
                                  ("", "上次连接：192.0.2.42"),
                                  (" \n", "上次连接：192.0.2.42")] {
            XCTAssertEqual(AppMenuBarPanel.disconnectedSubtitle(savedMonitor: savedMonitor(model: model),
                                                               error: nil, isConnecting: false), expected)
        }
    }

    func testUnsavedMonitorSubtitleShowsConnectionHelp() {
        XCTAssertEqual(AppMenuBarPanel.disconnectedSubtitle(savedMonitor: nil, error: nil, isConnecting: false),
                       "连接显示器后，即可使用快捷控制功能")
    }

    @discardableResult
    private func render(_ state: AppState, scheme: ColorScheme, name: String) throws -> NSSize {
        let host = NSHostingView(rootView: AppMenuBarPanel(onOpenMainWindow: {})
            .environmentObject(state)
            .environment(\.colorScheme, scheme)
            .background(scheme == .dark ? Color(nsColor: .darkGray) : Color(nsColor: .windowBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: AppMenuBarPanel.cornerRadius, style: .continuous)))
        host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        let size = host.fittingSize
        XCTAssertEqual(size.width, 340, accuracy: 0.5, "面板应为 340 pt，不依赖连接状态")
        XCTAssertGreaterThan(size.height, 150)
        XCTAssertLessThan(size.height, 650, "长名称/错误不应造成过高面板")
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let image = NSImage(size: size)
        image.addRepresentation(bitmap)
        let attachment = XCTAttachment(image: image)
        attachment.name = "MenuBar-\(name)-\(scheme)"
        attachment.lifetime = .keepAlways
        add(attachment)
        return size
    }

    func testDisconnectedPanelFitsInBothAppearances() async throws {
        let state = await makeState(connected: false)
        for scheme in [ColorScheme.light, .dark] {
            try render(state, scheme: scheme, name: "Disconnected")
        }
    }

    func testConnectedPanelFitsInBothAppearances() async throws {
        let state = await makeState(connected: true)
        state.refreshPage("overview")
        state.refreshMonitorVolume()
        let deadline = Date().addingTimeInterval(2)
        while (state.monitorVolume == nil || state.monitorBrightnessValue == nil || !state.loadingPages.isEmpty)
                && Date() < deadline { await Task.yield() }
        XCTAssertEqual(state.monitorVolume, 40)
        XCTAssertEqual(state.monitorBrightnessValue, 60)
        for scheme in [ColorScheme.light, .dark] {
            try render(state, scheme: scheme, name: "Connected")
        }
    }

    func testLongSavedMonitorNameAndFailureFitInBothAppearances() async throws {
        let state = await makeState(connected: false, savedName: String(repeating: "超长显示器名称", count: 8),
                                    holdConnection: true)
        let session = try XCTUnwrap(state.session as? RecordingMonitorSession)
        let deadline = Date().addingTimeInterval(2)
        while !state.isMonitorSetupInProgress && Date() < deadline { await Task.yield() }
        XCTAssertTrue(state.isMonitorSetupInProgress)
        XCTAssertNil(state.monitorSetupError)
        for scheme in [ColorScheme.light, .dark] {
            try render(state, scheme: scheme, name: "Reconnecting-LongName")
        }
        await session.completeConnectionAttempt(fail: true)
        let failureDeadline = Date().addingTimeInterval(2)
        while state.isMonitorSetupInProgress && Date() < failureDeadline { await Task.yield() }
        XCTAssertNotNil(state.monitorSetupError)
        for scheme in [ColorScheme.light, .dark] {
            try render(state, scheme: scheme, name: "ReconnectFailed-LongName")
        }
    }

    func testReconnectingAndNetworkFailureFitInBothAppearancesWithoutStacking() async throws {
        let state = await makeState(connected: false, savedName: "Mi Monitor", holdConnection: true)
        let session = try XCTUnwrap(state.session as? RecordingMonitorSession)
        let deadline = Date().addingTimeInterval(2)
        while !state.isMonitorSetupInProgress && Date() < deadline { await Task.yield() }
        XCTAssertTrue(state.isMonitorSetupInProgress)
        var connectingHeights: [CGFloat] = []
        for scheme in [ColorScheme.light, .dark] {
            connectingHeights.append(try render(state, scheme: scheme, name: "Reconnecting").height)
        }
        let longError = String(repeating: "显示器暂时无法连接，请检查网络。", count: 8)
        await session.completeConnectionAttempt(fail: true, message: longError)
        let failureDeadline = Date().addingTimeInterval(2)
        while state.isMonitorSetupInProgress && Date() < failureDeadline { await Task.yield() }
        XCTAssertEqual(state.monitorSetupError, longError)
        XCTAssertEqual(AppMenuBarPanel.disconnectedSubtitle(savedMonitor: state.savedMonitor,
                                                           error: state.monitorSetupError, isConnecting: false), longError)
        for (index, scheme) in [ColorScheme.light, .dark].enumerated() {
            let failedSize = try render(state, scheme: scheme, name: "NetworkFailure-LongError")
            // Allow one extra helper-text line, not another error block plus settings button.
            XCTAssertLessThanOrEqual(failedSize.height, connectingHeights[index] + 16,
                                     "失败提示应替换副标题，不能在按钮下方堆叠错误区与辅助入口")
        }
    }
}
