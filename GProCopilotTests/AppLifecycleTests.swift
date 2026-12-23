import AppKit
import Carbon
import SwiftUI
import XCTest
@testable import GProCopilot

private final class LaunchTestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() {
        lock.lock()
        value += 1
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class LaunchTestPresenter: MainWindowPresenting {
    private(set) var configuredStates: [AppState] = []
    private(set) var showMainWindowCalls = 0
    private(set) var showSettingsCalls = 0

    func configure(state: AppState) {
        configuredStates.append(state)
    }

    func showMainWindow() {
        showMainWindowCalls += 1
    }

    func showSettings() {
        showSettingsCalls += 1
    }
}

private final class LaunchTestLoginBackend: LoginItemBackend {
    var status: LoginItemStatus
    var statusAfterRegister: LoginItemStatus?
    private(set) var registerCalls = 0
    private(set) var unregisterCalls = 0
    private(set) var openSettingsCalls = 0

    init(status: LoginItemStatus) {
        self.status = status
    }

    func register() throws {
        registerCalls += 1
        if let statusAfterRegister {
            status = statusAfterRegister
        }
    }

    func unregister() throws {
        unregisterCalls += 1
        status = .notRegistered
    }

    func openSystemSettingsLoginItems() {
        openSettingsCalls += 1
    }
}

private final class LaunchTestDelegateBackend: LoginItemBackend {
    var status: LoginItemStatus = .notRegistered
    private(set) var registerCalls = 0
    private(set) var unregisterCalls = 0
    private(set) var openSettingsCalls = 0

    func register() throws {
        registerCalls += 1
        status = .enabled
    }

    func unregister() throws {
        unregisterCalls += 1
        status = .notRegistered
    }

    func openSystemSettingsLoginItems() {
        openSettingsCalls += 1
    }
}

@MainActor
final class AppLifecycleTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        let suite = "AppLifecycleTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func makeLogger() throws -> (AppLogger, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return (AppLogger(directory: directory), directory)
    }

    private func makeState(defaults: UserDefaults,
                           logger: AppLogger,
                           loginBackend: LaunchTestLoginBackend,
                           updateCounter: LaunchTestCounter) -> AppState {
        let loginService = LoginItemService(backend: loginBackend,
                                            defaults: defaults,
                                            logger: logger)
        let client = GitHubReleaseClient(currentVersion: "1.0.5", fetch: { _ in
            updateCounter.increment()
            throw URLError(.notConnectedToInternet)
        })
        let updateService = AppUpdateService(currentVersion: "1.0.5",
                                             client: client,
                                             defaults: defaults,
                                             logger: logger)
        return AppState(session: RecordingMonitorSession(),
                        defaults: defaults,
                        logger: logger,
                        loginItemService: loginService,
                        updateService: updateService)
    }

    private func makeEnvironment(state: AppState,
                                 presenter: LaunchTestPresenter,
                                 mode: AppLaunchMode,
                                 installed: @escaping @MainActor (AppState) -> Void = { _ in },
                                 dockVisibility: @escaping @MainActor (Bool) -> Void = { _ in },
                                 updateDelay: Duration = .milliseconds(20))
        -> AppLifecycleEnvironment {
        AppLifecycleEnvironment(
            makeState: { state },
            mainWindowPresenter: presenter,
            installStatusBar: { installedState, _, _ in installed(installedState) },
            resolveLaunchMode: { mode },
            applyAppIcon: {},
            applyAppearance: {},
            startDockMonitoring: {},
            setDockVisible: { dockVisibility($0) },
            updateCheckDelay: updateDelay,
            blocksInTestHost: false
        )
    }

    private func waitForUpdateCheck(_ counter: LaunchTestCounter) async {
        let deadline = Date().addingTimeInterval(2)
        while counter.count == 0 && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func logText(_ logger: AppLogger, directory: URL) throws -> String {
        let export = directory.appendingPathComponent("export.txt")
        try logger.exportLog(to: export)
        return try String(contentsOf: export, encoding: .utf8)
    }

    func testZeroWindowLoginLaunchInitializesStatusBarReconcilesAndSchedulesUpdate() async throws {
        let defaults = makeDefaults()
        defaults.set(true, forKey: AppPreferenceKey.autostartDesired)
        let (logger, logDirectory) = try makeLogger()
        let backend = LaunchTestLoginBackend(status: .notRegistered)
        backend.statusAfterRegister = .enabled
        let updateCounter = LaunchTestCounter()
        let state = makeState(defaults: defaults, logger: logger,
                              loginBackend: backend, updateCounter: updateCounter)
        let presenter = LaunchTestPresenter()
        var installedStates: [AppState] = []
        var dockVisibility: [Bool] = []
        let environment = makeEnvironment(
            state: state,
            presenter: presenter,
            mode: .loginItem,
            installed: { installedStates.append($0) },
            dockVisibility: { dockVisibility.append($0) }
        )
        let delegate = AppLifecycleDelegate(environment: environment)

        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))

        XCTAssertEqual(presenter.configuredStates.count, 1)
        XCTAssertTrue(presenter.configuredStates.first === state)
        XCTAssertEqual(presenter.showMainWindowCalls, 0, "登录自启不应弹出主窗口")
        XCTAssertEqual(installedStates.count, 1, "状态栏安装不依赖视图挂载")
        XCTAssertTrue(installedStates.first === state)
        XCTAssertEqual(dockVisibility, [false])
        XCTAssertEqual(backend.registerCalls, 1, "启动对账应独立于窗口执行")
        XCTAssertEqual(state.autostartStatus, .enabled)

        await waitForUpdateCheck(updateCounter)
        XCTAssertEqual(updateCounter.count, 1, "延迟自动检查更新应独立于窗口执行")

        let log = try logText(logger, directory: logDirectory)
        XCTAssertTrue(log.contains("检测到登录自启，静默驻留菜单栏"))
        XCTAssertFalse(log.contains("手动启动，打开主窗口"))
    }

    func testManualLaunchShowsMainWindowAndStillRunsLaunchTasks() async throws {
        let defaults = makeDefaults()
        defaults.set(true, forKey: AppPreferenceKey.autostartDesired)
        let (logger, logDirectory) = try makeLogger()
        let backend = LaunchTestLoginBackend(status: .notRegistered)
        backend.statusAfterRegister = .enabled
        let updateCounter = LaunchTestCounter()
        let state = makeState(defaults: defaults, logger: logger,
                              loginBackend: backend, updateCounter: updateCounter)
        let presenter = LaunchTestPresenter()
        var installedStates: [AppState] = []
        var dockVisibility: [Bool] = []
        let environment = makeEnvironment(
            state: state,
            presenter: presenter,
            mode: .manual,
            installed: { installedStates.append($0) },
            dockVisibility: { dockVisibility.append($0) }
        )
        let delegate = AppLifecycleDelegate(environment: environment)

        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))

        XCTAssertEqual(presenter.showMainWindowCalls, 1)
        XCTAssertEqual(installedStates.count, 1)
        XCTAssertTrue(dockVisibility.isEmpty, "手动启动由 MainWindowController 负责置前与 Dock 显示")
        XCTAssertEqual(backend.registerCalls, 1)
        await waitForUpdateCheck(updateCounter)
        XCTAssertEqual(updateCounter.count, 1)

        let log = try logText(logger, directory: logDirectory)
        XCTAssertTrue(log.contains("手动启动，打开主窗口"))
        XCTAssertFalse(log.contains("检测到登录自启，静默驻留菜单栏"))
    }

    func testTestHostIsolationSkipsRealStartupSideEffects() throws {
        let defaults = makeDefaults()
        let (logger, _) = try makeLogger()
        let backend = LaunchTestDelegateBackend()
        let loginService = LoginItemService(backend: backend, defaults: defaults, logger: logger)
        let state = AppState(session: RecordingMonitorSession(),
                             defaults: defaults,
                             logger: logger,
                             loginItemService: loginService)
        let presenter = LaunchTestPresenter()
        var makeStateCalls = 0
        var installCalls = 0
        var iconCalls = 0
        var appearanceCalls = 0
        var dockMonitoringCalls = 0
        var dockVisibilityCalls = 0
        var resolveCalls = 0
        let environment = AppLifecycleEnvironment(
            makeState: {
                makeStateCalls += 1
                return state
            },
            mainWindowPresenter: presenter,
            installStatusBar: { _, _, _ in installCalls += 1 },
            resolveLaunchMode: {
                resolveCalls += 1
                return .manual
            },
            applyAppIcon: { iconCalls += 1 },
            applyAppearance: { appearanceCalls += 1 },
            startDockMonitoring: { dockMonitoringCalls += 1 },
            setDockVisible: { _ in dockVisibilityCalls += 1 },
            updateCheckDelay: .milliseconds(10),
            blocksInTestHost: true
        )
        let delegate = AppLifecycleDelegate(environment: environment)

        delegate.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))

        XCTAssertEqual(makeStateCalls, 0)
        XCTAssertEqual(installCalls, 0)
        XCTAssertEqual(iconCalls, 0)
        XCTAssertEqual(appearanceCalls, 0)
        XCTAssertEqual(dockMonitoringCalls, 0)
        XCTAssertEqual(dockVisibilityCalls, 0)
        XCTAssertEqual(resolveCalls, 0)
        XCTAssertEqual(presenter.configuredStates.count, 0)
        XCTAssertEqual(presenter.showMainWindowCalls, 0)
        XCTAssertEqual(backend.registerCalls, 0)
    }

    func testReopenWithoutVisibleWindowsShowsMainWindow() {
        let presenter = LaunchTestPresenter()
        let environment = AppLifecycleEnvironment(
            makeState: { fatalError("won't create state") },
            mainWindowPresenter: presenter,
            installStatusBar: { _, _, _ in },
            resolveLaunchMode: { .manual },
            applyAppIcon: {},
            applyAppearance: {},
            startDockMonitoring: {},
            setDockVisible: { _ in },
            updateCheckDelay: .seconds(1),
            blocksInTestHost: false
        )
        let delegate = AppLifecycleDelegate(environment: environment)
        let app = NSApplication.shared

        XCTAssertFalse(delegate.applicationShouldHandleReopen(app, hasVisibleWindows: false))
        XCTAssertEqual(presenter.showMainWindowCalls, 1)
        XCTAssertTrue(delegate.applicationShouldHandleReopen(app, hasVisibleWindows: true))
        XCTAssertEqual(presenter.showMainWindowCalls, 1)
    }

    func testMainWindowControllerAppliesMinimumContentSizeAndClampsRestoredFrame() {
        let defaults = makeDefaults()
        let smallSavedFrame = NSRect(x: 120, y: 120, width: 320, height: 240)
        defaults.set(NSStringFromRect(smallSavedFrame), forKey: AppPreferenceKey.windowFrame)
        let (logger, _) = try! makeLogger()
        let state = AppState(session: RecordingMonitorSession(),
                             defaults: defaults,
                             logger: logger)
        let frameController = MainWindowFrameController(defaults: defaults)
        let controller = MainWindowController(
            activateApplication: {},
            setDockVisible: { _ in },
            frameController: frameController
        )

        let window = controller.makeWindow(for: state)
        let visibleFrame = MainWindowGeometry.visibleFrame(for: window)
        let expectedContent = MainWindowGeometry.minimumContentSize(forVisibleFrame: visibleFrame)

        XCTAssertEqual(window.contentMinSize.width, expectedContent.width, accuracy: 0.5)
        XCTAssertEqual(window.contentMinSize.height, expectedContent.height, accuracy: 0.5)
        XCTAssertEqual(window.minSize.width, expectedContent.width, accuracy: 0.5)
        XCTAssertEqual(window.minSize.height, expectedContent.height, accuracy: 0.5)

        let restoredContent = window.contentRect(forFrameRect: window.frame).size
        XCTAssertGreaterThanOrEqual(restoredContent.width + 0.5, expectedContent.width,
                                    "过小的历史 frame 恢复后必须钳制到最小宽度")
        XCTAssertGreaterThanOrEqual(restoredContent.height + 0.5, expectedContent.height,
                                    "过小的历史 frame 恢复后必须钳制到最小高度")
    }

    func testMainWindowResizeDelegateClampsMinimumThroughCloseDelegateForwarding() {
        let defaults = makeDefaults()
        defaults.set(NSStringFromRect(NSRect(x: 120, y: 120, width: 1400, height: 850)),
                     forKey: AppPreferenceKey.windowFrame)
        let (logger, _) = try! makeLogger()
        let state = AppState(session: RecordingMonitorSession(),
                             defaults: defaults,
                             logger: logger)
        let presenter = LaunchTestPresenter()
        let environment = makeEnvironment(state: state, presenter: presenter, mode: .manual)
        let lifecycle = AppLifecycleDelegate(environment: environment)
        let controller = MainWindowController(
            activateApplication: {},
            setDockVisible: { _ in },
            frameController: MainWindowFrameController(defaults: defaults)
        )

        withExtendedLifetime(lifecycle) {
            let window = controller.makeWindow(for: state)
            XCTAssertTrue(window.delegate is MainWindowCloseDelegate,
                          "缩放代理应挂在窗口上，并由 close delegate 包装转发")

            let result = window.delegate?.windowWillResize?(
                window, to: NSSize(width: 400, height: 300))
            let visibleFrame = MainWindowGeometry.visibleFrame(for: window)
            let expectedContent = MainWindowGeometry.minimumContentSize(forVisibleFrame: visibleFrame)
            let minimum = MainWindowGeometry.minimumFrameSize(
                for: window, visibleFrame: visibleFrame)
            XCTAssertNotNil(result)
            XCTAssertEqual(result?.width ?? 0, minimum.width, accuracy: 0.5)
            XCTAssertEqual(result?.height ?? 0, minimum.height, accuracy: 0.5)
            XCTAssertEqual(window.contentMinSize.width, expectedContent.width, accuracy: 0.5)
            XCTAssertEqual(window.contentMinSize.height, expectedContent.height, accuracy: 0.5)
            XCTAssertLessThanOrEqual(minimum.width, visibleFrame.width + 0.5)
            XCTAssertLessThanOrEqual(minimum.height, visibleFrame.height + 0.5)
        }
    }

    func testMainWindowResizeDelegateSnapsDuringLiveResizeAndFiresHapticOnce() {
        let defaults = makeDefaults()
        let (logger, _) = try! makeLogger()
        let state = AppState(session: RecordingMonitorSession(),
                             defaults: defaults,
                             logger: logger)
        var haptics = 0
        var isLiveResize = false
        let frameController = MainWindowFrameController(
            defaults: defaults,
            hapticFeedback: { haptics += 1 },
            isLiveResizeProvider: { _ in isLiveResize }
        )
        let controller = MainWindowController(
            activateApplication: {},
            setDockVisible: { _ in },
            frameController: frameController
        )
        let window = controller.makeWindow(for: state)
        let visibleFrame = MainWindowGeometry.visibleFrame(for: window)
        let recommended = MainWindowGeometry.recommendedFrameSize(
            for: window, visibleFrame: visibleFrame)
        window.setFrame(NSRect(x: 120, y: 120,
                               width: recommended.width + 80,
                               height: recommended.height + 80),
                        display: false)
        XCTAssertGreaterThan(abs(window.frame.width - recommended.width), 50)
        XCTAssertGreaterThan(abs(window.frame.height - recommended.height), 50)

        isLiveResize = true
        let start = Notification(name: NSWindow.willStartLiveResizeNotification, object: window)
        window.delegate?.windowWillStartLiveResize?(start)

        let first = window.delegate?.windowWillResize?(
            window, to: NSSize(width: recommended.width + 6, height: recommended.height + 8))
        XCTAssertEqual(first?.width ?? 0, recommended.width, accuracy: 0.5)
        XCTAssertEqual(first?.height ?? 0, recommended.height, accuracy: 0.5)
        XCTAssertEqual(haptics, 1, "进入吸附范围应触发一次震动")

        let held = window.delegate?.windowWillResize?(
            window, to: NSSize(width: recommended.width + 12, height: recommended.height + 12))
        XCTAssertEqual(held?.width ?? 0, recommended.width, accuracy: 0.5)
        XCTAssertEqual(held?.height ?? 0, recommended.height, accuracy: 0.5)
        XCTAssertEqual(haptics, 1, "滞回区间内保持吸附且不得连续震动")

        let releasedProposal = NSSize(width: recommended.width + 17,
                                      height: recommended.height + 17)
        let released = window.delegate?.windowWillResize?(window, to: releasedProposal)
        XCTAssertEqual(released?.width ?? 0, releasedProposal.width, accuracy: 0.5)
        XCTAssertEqual(released?.height ?? 0, releasedProposal.height, accuracy: 0.5)
        XCTAssertEqual(haptics, 1, "脱离吸附不触发震动")

        let resnapped = window.delegate?.windowWillResize?(
            window, to: NSSize(width: recommended.width + 5, height: recommended.height + 5))
        XCTAssertEqual(resnapped?.width ?? 0, recommended.width, accuracy: 0.5)
        XCTAssertEqual(resnapped?.height ?? 0, recommended.height, accuracy: 0.5)
        XCTAssertEqual(haptics, 2, "重新进入吸附范围应再次震动一次")

        let end = Notification(name: NSWindow.didEndLiveResizeNotification, object: window)
        window.delegate?.windowDidEndLiveResize?(end)
    }

    func testMinimumFrameClampingExpandsSmallFrameAndKeepsItVisible() {
        let visible = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let minimum = CGSize(width: 900, height: 620)
        let small = NSRect(x: 100, y: 100, width: 320, height: 240)

        let clamped = MainWindowGeometry.clampedToMinimumFrame(
            small, minimumFrameSize: minimum, in: visible)

        XCTAssertEqual(clamped.width, minimum.width)
        XCTAssertEqual(clamped.height, minimum.height)
        XCTAssertTrue(visible.contains(clamped))

        let overflowing = NSRect(x: 800, y: 600, width: 320, height: 240)
        let fitted = MainWindowGeometry.clampedToMinimumFrame(
            overflowing, minimumFrameSize: minimum, in: visible)
        XCTAssertEqual(fitted.width, minimum.width)
        XCTAssertEqual(fitted.height, minimum.height)
        XCTAssertTrue(visible.contains(fitted))
    }

    func testMainWindowControllerRoutesShowAndSettings() {
        let defaults = makeDefaults()
        let (logger, _) = try! makeLogger()
        let state = AppState(session: RecordingMonitorSession(),
                             defaults: defaults,
                             logger: logger)
        var dockVisibility: [Bool] = []
        var activations = 0
        var presented: [AppState] = []
        let controller = MainWindowController(
            activateApplication: { activations += 1 },
            setDockVisible: { dockVisibility.append($0) },
            presenterOverride: { presented.append($0) }
        )
        controller.configure(state: state)

        controller.showMainWindow()
        XCTAssertEqual(dockVisibility, [true])
        XCTAssertEqual(activations, 1)
        XCTAssertEqual(presented.count, 1)
        XCTAssertTrue(presented.first === state)

        controller.showSettings()
        XCTAssertEqual(state.activeNativePage, .settings)
        XCTAssertEqual(dockVisibility, [true, true])
        XCTAssertEqual(activations, 2)
        XCTAssertEqual(presented.count, 2)
    }

    func testStatusBarRoutesMainWindowSettingsAndAvailableUpdate() {
        let presenter = LaunchTestPresenter()
        let controller = StatusBarController(mainWindowPresenter: presenter)

        controller.openMainWindow()
        XCTAssertEqual(presenter.showMainWindowCalls, 1)
        XCTAssertEqual(presenter.showSettingsCalls, 0)

        controller.openSettings()
        XCTAssertEqual(presenter.showSettingsCalls, 1)

        controller.openAvailableUpdate()
        XCTAssertEqual(presenter.showSettingsCalls, 2)
        XCTAssertEqual(presenter.showMainWindowCalls, 1)
    }

    func testDelegateOpenSettingsRoutesToMainWindowPresenter() {
        let presenter = LaunchTestPresenter()
        let environment = AppLifecycleEnvironment(
            makeState: { fatalError("won't create state") },
            mainWindowPresenter: presenter,
            installStatusBar: { _, _, _ in },
            resolveLaunchMode: { .manual },
            applyAppIcon: {},
            applyAppearance: {},
            startDockMonitoring: {},
            setDockVisible: { _ in },
            updateCheckDelay: .seconds(1),
            blocksInTestHost: false
        )
        let delegate = AppLifecycleDelegate(environment: environment)

        delegate.openSettings()
        XCTAssertEqual(presenter.showSettingsCalls, 1)
        XCTAssertEqual(presenter.showMainWindowCalls, 0)

        delegate.openSettingsMenuItem(nil)
        XCTAssertEqual(presenter.showSettingsCalls, 2)
    }

    func testAppMainMenuBuildsSettingsEntryWithTargetAndCommandShortcut() {
        let target = NSObject()
        let action = #selector(AppLifecycleDelegate.openSettingsMenuItem(_:))
        let menu = AppMainMenu.make(settingsTarget: target, settingsAction: action,
                                    pageTarget: nil, pageAction: NSSelectorFromString("openPage:"))

        XCTAssertEqual(menu.items.map(\.title), ["GPro Copilot", "编辑", "前往", "窗口"])
        let appMenu = try! XCTUnwrap(menu.items[0].submenu)
        let settings = try! XCTUnwrap(appMenu.items.first { $0.keyEquivalent == "," })
        XCTAssertEqual(settings.title, "设置…")
        XCTAssertEqual(settings.keyEquivalentModifierMask, [.command])
        XCTAssertTrue(settings.target === target)
        XCTAssertEqual(settings.action, action)

        let about = try! XCTUnwrap(appMenu.items.first { $0.title == "关于 GPro Copilot" })
        XCTAssertEqual(NSStringFromSelector(try! XCTUnwrap(about.action)),
                       "orderFrontStandardAboutPanel:")
        let hide = try! XCTUnwrap(appMenu.items.first { $0.title == "隐藏 GPro Copilot" })
        XCTAssertEqual(NSStringFromSelector(try! XCTUnwrap(hide.action)), "hide:")
        XCTAssertEqual(hide.keyEquivalent, "h")
        XCTAssertEqual(hide.keyEquivalentModifierMask, [.command])
        let hideOthers = try! XCTUnwrap(appMenu.items.first { $0.title == "隐藏其他" })
        XCTAssertEqual(NSStringFromSelector(try! XCTUnwrap(hideOthers.action)),
                       "hideOtherApplications:")
        XCTAssertEqual(hideOthers.keyEquivalentModifierMask, [.command, .option])
        let showAll = try! XCTUnwrap(appMenu.items.first { $0.title == "全部显示" })
        XCTAssertEqual(NSStringFromSelector(try! XCTUnwrap(showAll.action)),
                       "unhideAllApplications:")
        let quit = try! XCTUnwrap(appMenu.items.first { $0.title == "退出 GPro Copilot" })
        XCTAssertEqual(NSStringFromSelector(try! XCTUnwrap(quit.action)), "terminate:")
        XCTAssertEqual(quit.keyEquivalent, "q")
        XCTAssertEqual(quit.keyEquivalentModifierMask, [.command])
    }

    func testAppMainMenuProvidesStandardEditShortcuts() {
        let menu = AppMainMenu.make(settingsTarget: nil,
                                    settingsAction: NSSelectorFromString("openSettings:"),
                                    pageTarget: nil,
                                    pageAction: NSSelectorFromString("openPage:"))
        let edit = try! XCTUnwrap(menu.items.first { $0.title == "编辑" }?.submenu)

        let expected: [(String, String, String, NSEvent.ModifierFlags)] = [
            ("撤销", "undo:", "z", [.command]),
            ("重做", "redo:", "z", [.command, .shift]),
            ("剪切", "cut:", "x", [.command]),
            ("拷贝", "copy:", "c", [.command]),
            ("粘贴", "paste:", "v", [.command]),
            ("全选", "selectAll:", "a", [.command])
        ]
        for (title, selector, key, modifiers) in expected {
            let item = try! XCTUnwrap(edit.items.first { $0.title == title }, "缺少 \(title)")
            XCTAssertEqual(NSStringFromSelector(try! XCTUnwrap(item.action)), selector)
            XCTAssertEqual(item.keyEquivalent, key)
            XCTAssertEqual(item.keyEquivalentModifierMask, modifiers)
        }
        XCTAssertTrue(edit.items.contains { $0.isSeparatorItem })
    }

    func testAppMainMenuProvidesStandardWindowShortcuts() {
        let menu = AppMainMenu.make(settingsTarget: nil,
                                    settingsAction: NSSelectorFromString("openSettings:"),
                                    pageTarget: nil,
                                    pageAction: NSSelectorFromString("openPage:"))
        let window = try! XCTUnwrap(menu.items.first { $0.title == "窗口" }?.submenu)

        let close = try! XCTUnwrap(window.items.first { $0.title == "关闭" })
        XCTAssertEqual(NSStringFromSelector(try! XCTUnwrap(close.action)), "performClose:")
        XCTAssertEqual(close.keyEquivalent, "w")
        XCTAssertEqual(close.keyEquivalentModifierMask, [.command])

        let minimize = try! XCTUnwrap(window.items.first { $0.title == "最小化" })
        XCTAssertEqual(NSStringFromSelector(try! XCTUnwrap(minimize.action)), "performMiniaturize:")
        XCTAssertEqual(minimize.keyEquivalent, "m")
        XCTAssertEqual(minimize.keyEquivalentModifierMask, [.command])
    }

    func testAppMainMenuProvidesPageNavigationShortcuts() {
        let target = NSObject()
        let action = #selector(AppLifecycleDelegate.openPageMenuItem(_:))
        let menu = AppMainMenu.make(settingsTarget: nil,
                                    settingsAction: NSSelectorFromString("openSettings:"),
                                    pageTarget: target,
                                    pageAction: action)
        let navigate = try! XCTUnwrap(menu.items.first { $0.title == "前往" }?.submenu)

        let expectedPages: [(NativePage, String, String)] = [
            (.overview, "概览", "1"),
            (.picture, "显示", "2"),
            (.audio, "声音", "3"),
            (.game, "游戏", "4"),
            (.light, "氛围灯", "5"),
            (.automation, "自动化", "6"),
        ]
        XCTAssertEqual(navigate.items.count, expectedPages.count)
        for (index, expected) in expectedPages.enumerated() {
            let item = navigate.items[index]
            XCTAssertEqual(item.title, expected.1)
            XCTAssertEqual(item.keyEquivalent, expected.2)
            XCTAssertEqual(item.keyEquivalentModifierMask, [.command])
            XCTAssertTrue(item.target === target)
            XCTAssertEqual(item.action, action)
            XCTAssertEqual(item.representedObject as? String, expected.0.rawValue)
        }
    }

    func testDelegateOpenPageMenuItemShowsMainWindowAndNavigates() {
        let defaults = makeDefaults()
        let (logger, _) = try! makeLogger()
        let state = AppState(session: RecordingMonitorSession(),
                             defaults: defaults,
                             logger: logger)
        let presenter = LaunchTestPresenter()
        let environment = makeEnvironment(state: state, presenter: presenter, mode: .manual)
        let delegate = AppLifecycleDelegate(environment: environment)
        delegate.configure(state: state)

        let item = NSMenuItem(title: "自动化",
                              action: #selector(AppLifecycleDelegate.openPageMenuItem(_:)),
                              keyEquivalent: "6")
        item.representedObject = NativePage.automation.rawValue
        delegate.openPageMenuItem(item)

        XCTAssertEqual(state.activeNativePage, .automation)
        XCTAssertTrue(delegate.validateMenuItem(item))
        XCTAssertEqual(item.state, .on)
        XCTAssertEqual(presenter.showMainWindowCalls, 1)
    }

    func testDelegateRejectsConnectionDependentPageWhenDisconnected() {
        let defaults = makeDefaults()
        let (logger, _) = try! makeLogger()
        let state = AppState(session: RecordingMonitorSession(),
                             defaults: defaults,
                             logger: logger)
        let presenter = LaunchTestPresenter()
        let environment = makeEnvironment(state: state, presenter: presenter, mode: .manual)
        let delegate = AppLifecycleDelegate(environment: environment)
        delegate.configure(state: state)

        let item = NSMenuItem(title: "声音",
                              action: #selector(AppLifecycleDelegate.openPageMenuItem(_:)),
                              keyEquivalent: "3")
        item.representedObject = NativePage.audio.rawValue
        delegate.openPageMenuItem(item)

        XCTAssertEqual(state.activeNativePage, .overview)
        XCTAssertEqual(presenter.showMainWindowCalls, 0)
    }


    func testDelegateOpenPageSynchronizesActivePageWithAndWithoutRootView() async throws {
        let defaults = makeDefaults()
        let (logger, _) = try! makeLogger()
        let session = RecordingMonitorSession()
        let state = AppState(session: session,
                             defaults: defaults,
                             logger: logger)
        let presenter = LaunchTestPresenter()
        let environment = makeEnvironment(state: state, presenter: presenter, mode: .manual)
        let delegate = AppLifecycleDelegate(environment: environment)
        delegate.configure(state: state)

        func menuItem(_ page: NativePage, key: String = "") -> NSMenuItem {
            let item = NSMenuItem(title: page.title,
                                  action: #selector(AppLifecycleDelegate.openPageMenuItem(_:)),
                                  keyEquivalent: key)
            item.representedObject = page.rawValue
            return item
        }

        // 未挂载 AppRootView 时，菜单动作也必须同步更新单一数据源。
        let automationItem = menuItem(.automation, key: "6")
        delegate.openPageMenuItem(automationItem)
        XCTAssertEqual(state.activeNativePage, .automation)
        XCTAssertTrue(delegate.validateMenuItem(automationItem))
        XCTAssertEqual(automationItem.state, .on)

        // 挂载 AppRootView 后，菜单切换仍应立刻生效，且不依赖视图消费请求。
        let host = NSHostingView(rootView: AppRootView().environmentObject(state))
        host.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
        host.layoutSubtreeIfNeeded()
        defer { host.removeFromSuperview() }

        await session.setConnected()
        let deadline = Date().addingTimeInterval(2)
        while !state.isConnected && Date() < deadline { await Task.yield() }
        XCTAssertTrue(state.isConnected)

        let audioItem = menuItem(.audio, key: "3")
        delegate.openPageMenuItem(audioItem)
        XCTAssertEqual(state.activeNativePage, .audio)
        XCTAssertTrue(delegate.validateMenuItem(audioItem))
        XCTAssertEqual(audioItem.state, .on)
        XCTAssertTrue(delegate.validateMenuItem(automationItem))
        XCTAssertEqual(automationItem.state, .off)
    }

    func testDelegateMenuItemValidationDependencyAndCurrentPageState() async {
        let defaults = makeDefaults()
        let (logger, _) = try! makeLogger()
        let session = RecordingMonitorSession()
        let state = AppState(session: session,
                             defaults: defaults,
                             logger: logger)
        let presenter = LaunchTestPresenter()
        let environment = makeEnvironment(state: state, presenter: presenter, mode: .manual)
        let delegate = AppLifecycleDelegate(environment: environment)
        delegate.configure(state: state)

        func menuItem(_ page: NativePage) -> NSMenuItem {
            let item = NSMenuItem(title: page.title,
                                  action: #selector(AppLifecycleDelegate.openPageMenuItem(_:)),
                                  keyEquivalent: "")
            item.representedObject = page.rawValue
            return item
        }

        let overviewItem = menuItem(.overview)
        let audioItem = menuItem(.audio)
        let automationItem = menuItem(.automation)
        XCTAssertTrue(delegate.validateMenuItem(overviewItem))
        XCTAssertFalse(delegate.validateMenuItem(audioItem))
        XCTAssertTrue(delegate.validateMenuItem(automationItem))

        state.onNativePageAppear(.automation)
        XCTAssertTrue(delegate.validateMenuItem(automationItem))
        XCTAssertTrue(delegate.validateMenuItem(overviewItem))
        XCTAssertEqual(automationItem.state, .on)
        XCTAssertEqual(overviewItem.state, .off)

        await session.setConnected()
        let deadline = Date().addingTimeInterval(2)
        while !state.isConnected && Date() < deadline { await Task.yield() }
        XCTAssertTrue(state.isConnected)
        state.onNativePageAppear(.audio)
        XCTAssertTrue(delegate.validateMenuItem(audioItem))
        XCTAssertTrue(delegate.validateMenuItem(automationItem))
        XCTAssertEqual(audioItem.state, .on)
        XCTAssertEqual(automationItem.state, .off)
    }

    // MARK: - AppLaunchModeResolver

    func testLaunchModeResolvesLoginItemAppleEvent() {
        let loginEvent = AppLaunchEvent(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            launchedAsLoginItem: true
        )
        XCTAssertEqual(AppLaunchModeResolver.resolve(event: loginEvent, arguments: ["GPro"]),
                       .loginItem)

        let normalEvent = AppLaunchEvent(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            launchedAsLoginItem: false
        )
        XCTAssertEqual(AppLaunchModeResolver.resolve(event: normalEvent, arguments: ["GPro"]),
                       .manual)
        XCTAssertEqual(AppLaunchModeResolver.resolve(event: nil, arguments: ["GPro"]), .manual)
    }

    func testLaunchModeRejectsUnrelatedEventAndAcceptsArgumentFallback() {
        let unrelated = AppLaunchEvent(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEOpenApplication),
            launchedAsLoginItem: true
        )
        let wrongClass = AppLaunchEvent(
            eventClass: AEEventClass(0x646F6375),
            eventID: AEEventID(kAEOpenApplication),
            launchedAsLoginItem: true
        )
        XCTAssertEqual(AppLaunchModeResolver.resolve(event: wrongClass, arguments: []), .manual)
        XCTAssertEqual(AppLaunchModeResolver.resolve(event: unrelated, arguments: []), .loginItem)

        XCTAssertEqual(
            AppLaunchModeResolver.resolve(event: nil,
                                          arguments: ["GPro", AppLaunchModeResolver.loginItemArgument]),
            .loginItem
        )
        XCTAssertEqual(
            AppLaunchModeResolver.current(arguments: [AppLaunchModeResolver.loginItemArgument]),
            .loginItem
        )
    }

    func testApplicationWillTerminateFlushesPendingLogWrites() throws {
        let defaults = makeDefaults()
        let (logger, directory) = try makeLogger()
        let state = AppState(session: RecordingMonitorSession(),
                             defaults: defaults,
                             logger: logger)
        let presenter = LaunchTestPresenter()
        let environment = makeEnvironment(state: state, presenter: presenter, mode: .manual)
        let delegate = AppLifecycleDelegate(environment: environment)
        delegate.configure(state: state)

        logger.log(.info, module: "Lifecycle", "flush-on-terminate")
        delegate.applicationWillTerminate(Notification(name: Notification.Name("test")))

        let text = try String(contentsOf: directory.appendingPathComponent("runtime.log"),
                              encoding: .utf8)
        XCTAssertTrue(text.contains("flush-on-terminate"),
                      "applicationWillTerminate 必须同步 flush 日志")
    }
}


final class WindowResizeSnapperTests: XCTestCase {
    private let target = CGSize(width: 1200, height: 780)

    func testMinimumWindowSizeUsesFullSizeContentViewFrameSemantics() {
        let normal = MainWindowGeometry.minimumContentSize(
            forVisibleFrame: NSRect(x: 0, y: 0, width: 1512, height: 949))
        XCTAssertEqual(normal, CGSize(width: 900, height: 620))

        let smallScreen = MainWindowGeometry.minimumContentSize(
            forVisibleFrame: NSRect(x: 0, y: 0, width: 800, height: 500))
        XCTAssertEqual(smallScreen, CGSize(width: 800, height: 500))
    }

    func testSnapsWithinEnterThresholdOnBothAxes() {
        var snapper = WindowResizeSnapper()
        snapper.begin(currentSize: CGSize(width: 1000, height: 600), targetSize: target)

        let result = snapper.process(
            proposedSize: CGSize(width: target.width - 10, height: target.height + 7),
            targetSize: target,
            bypassSnap: false)

        XCTAssertEqual(result.size, target)
        XCTAssertTrue(result.didSnap)
        XCTAssertTrue(snapper.isWidthSnapped)
        XCTAssertTrue(snapper.isHeightSnapped)
    }

    func testHoldsSnapInsideHysteresisWithoutRetriggering() {
        var snapper = WindowResizeSnapper()
        snapper.begin(currentSize: CGSize(width: 1000, height: 600), targetSize: target)
        let first = snapper.process(
            proposedSize: CGSize(width: target.width - 5, height: target.height - 5),
            targetSize: target,
            bypassSnap: false)
        XCTAssertTrue(first.didSnap)
        XCTAssertEqual(first.size, target)

        let held = snapper.process(
            proposedSize: CGSize(width: target.width + 15, height: target.height - 15),
            targetSize: target,
            bypassSnap: false)

        XCTAssertEqual(held.size, target)
        XCTAssertFalse(held.didSnap)
        XCTAssertTrue(snapper.isWidthSnapped)
        XCTAssertTrue(snapper.isHeightSnapped)
    }

    func testReleasesBeyondReleaseThresholdThenResnapsWithSingleTrigger() {
        var snapper = WindowResizeSnapper()
        snapper.begin(currentSize: CGSize(width: 1000, height: 600), targetSize: target)
        let first = snapper.process(
            proposedSize: CGSize(width: target.width - 8, height: target.height - 8),
            targetSize: target,
            bypassSnap: false)
        XCTAssertTrue(first.didSnap)

        let releasedSize = CGSize(width: target.width + 17, height: target.height - 17)
        let released = snapper.process(proposedSize: releasedSize,
                                       targetSize: target,
                                       bypassSnap: false)
        XCTAssertEqual(released.size, releasedSize)
        XCTAssertFalse(released.didSnap)
        XCTAssertFalse(snapper.isWidthSnapped)
        XCTAssertFalse(snapper.isHeightSnapped)

        let resnapped = snapper.process(
            proposedSize: CGSize(width: target.width + 9, height: target.height + 9),
            targetSize: target,
            bypassSnap: false)
        XCTAssertEqual(resnapped.size, target)
        XCTAssertTrue(resnapped.didSnap)
        XCTAssertTrue(snapper.isWidthSnapped)
        XCTAssertTrue(snapper.isHeightSnapped)
    }

    func testBeginAtTargetAvoidsFalseSnapWhenDraggingAway() {
        var snapper = WindowResizeSnapper()
        snapper.begin(currentSize: target, targetSize: target)
        XCTAssertTrue(snapper.isWidthSnapped)
        XCTAssertTrue(snapper.isHeightSnapped)

        let leaving = snapper.process(
            proposedSize: CGSize(width: target.width - 5, height: target.height - 5),
            targetSize: target,
            bypassSnap: false)
        XCTAssertEqual(leaving.size, target)
        XCTAssertFalse(leaving.didSnap)

        let awaySize = CGSize(width: target.width - 17, height: target.height - 17)
        let away = snapper.process(proposedSize: awaySize,
                                   targetSize: target,
                                   bypassSnap: false)
        XCTAssertEqual(away.size, awaySize)
        XCTAssertFalse(away.didSnap)
    }

    func testBypassSnapResetsStateAndReturnsProposedSize() {
        var snapper = WindowResizeSnapper()
        snapper.begin(currentSize: CGSize(width: 1000, height: 600), targetSize: target)
        let snapped = snapper.process(
            proposedSize: CGSize(width: target.width - 4, height: target.height - 4),
            targetSize: target,
            bypassSnap: false)
        XCTAssertTrue(snapped.didSnap)

        let proposed = CGSize(width: target.width - 2, height: target.height - 2)
        let bypassed = snapper.process(proposedSize: proposed,
                                       targetSize: target,
                                       bypassSnap: true)

        XCTAssertEqual(bypassed.size, proposed)
        XCTAssertFalse(bypassed.didSnap)
        XCTAssertFalse(snapper.isWidthSnapped)
        XCTAssertFalse(snapper.isHeightSnapped)
    }

    func testSnapsAxesIndependently() {
        var snapper = WindowResizeSnapper()
        snapper.begin(currentSize: CGSize(width: 1000, height: 600), targetSize: target)

        let result = snapper.process(
            proposedSize: CGSize(width: target.width - 4, height: target.height - 40),
            targetSize: target,
            bypassSnap: false)

        XCTAssertEqual(result.size.width, target.width)
        XCTAssertEqual(result.size.height, target.height - 40)
        XCTAssertTrue(result.didSnap)
        XCTAssertTrue(snapper.isWidthSnapped)
        XCTAssertFalse(snapper.isHeightSnapped)
    }
}

@MainActor
final class MainWindowEscapeShortcutTests: XCTestCase {
    private final class MainCapableWindow: NSWindow {
        override var canBecomeMain: Bool { true }
    }

    private final class NonMainWindow: NSWindow {
        override var canBecomeMain: Bool { false }
    }

    private func decide(keyCode: UInt16 = MainWindowEscapeShortcut.escapeKeyCode,
                        modifierFlags: NSEvent.ModifierFlags = [],
                        isMainWindow: Bool = true,
                        hasAttachedSheet: Bool = false,
                        hasModalWindow: Bool = false,
                        isRecordingShortcut: Bool = false,
                        isEditingText: Bool = false,
                        isReleaseNotesPresented: Bool = false) -> Bool {
        MainWindowEscapeShortcut.shouldClose(
            keyCode: keyCode,
            modifierFlags: modifierFlags,
            isMainWindow: isMainWindow,
            hasAttachedSheet: hasAttachedSheet,
            hasModalWindow: hasModalWindow,
            isRecordingShortcut: isRecordingShortcut,
            isEditingText: isEditingText,
            isReleaseNotesPresented: isReleaseNotesPresented)
    }

    func testPlainEscapeOnMainWindowAllowsClose() {
        XCTAssertTrue(decide())
        XCTAssertTrue(decide(modifierFlags: [.capsLock, .numericPad, .function]))
    }

    func testEscapeWithBlockingModifiersDoesNotClose() {
        for flags in [NSEvent.ModifierFlags.command, .option, .control, .shift] {
            XCTAssertFalse(decide(modifierFlags: flags), "修饰键 \(flags) 不应触发 Esc 关闭")
        }
        XCTAssertFalse(decide(modifierFlags: [.command, .shift]))
    }

    func testNonEscapeKeyDoesNotClose() {
        XCTAssertFalse(decide(keyCode: 36))
    }

    func testBlockedStatesDoNotClose() {
        XCTAssertFalse(decide(isMainWindow: false), "非主窗口不应响应")
        XCTAssertFalse(decide(hasAttachedSheet: true), "存在 attachedSheet 时应交由 Sheet 处理")
        XCTAssertFalse(decide(hasModalWindow: true), "存在模态窗口时不应关闭主窗口")
        XCTAssertFalse(decide(isRecordingShortcut: true), "快捷键录制中应取消录制而非关闭窗口")
        XCTAssertFalse(decide(isEditingText: true), "文本编辑中 Esc 应交给输入控件")
        XCTAssertFalse(decide(isReleaseNotesPresented: true), "Release Notes 浮层应由 onExitCommand 关闭")
    }

    func testTargetMainWindowRequiresIdentityAndNonPanel() {
        let window = MainCapableWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                                      styleMask: [.titled, .closable],
                                      backing: .buffered,
                                      defer: false)
        let otherWindow = MainCapableWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                                           styleMask: [.titled, .closable],
                                           backing: .buffered,
                                           defer: false)
        let nonMainWindow = NonMainWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                                          styleMask: [.titled, .closable],
                                          backing: .buffered,
                                          defer: false)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
                            styleMask: [.titled, .nonactivatingPanel],
                            backing: .buffered,
                            defer: false)

        XCTAssertTrue(MainWindowEscapeShortcut.isTargetMainWindow(window, mainWindow: window))
        XCTAssertFalse(MainWindowEscapeShortcut.isTargetMainWindow(otherWindow, mainWindow: window))
        XCTAssertFalse(MainWindowEscapeShortcut.isTargetMainWindow(nonMainWindow, mainWindow: nonMainWindow))
        XCTAssertFalse(MainWindowEscapeShortcut.isTargetMainWindow(panel, mainWindow: panel))
        XCTAssertFalse(MainWindowEscapeShortcut.isTargetMainWindow(nil, mainWindow: window))
        XCTAssertFalse(MainWindowEscapeShortcut.isTargetMainWindow(window, mainWindow: nil))
    }

    func testTextEditingDetectionHonorsEditableTextView() {
        let textView = NSTextView()
        textView.isEditable = false
        XCTAssertFalse(MainWindowEscapeShortcut.isEditingText(firstResponder: textView))
        textView.isEditable = true
        XCTAssertTrue(MainWindowEscapeShortcut.isEditingText(firstResponder: textView))
        XCTAssertFalse(MainWindowEscapeShortcut.isEditingText(firstResponder: NSView()))
        XCTAssertFalse(MainWindowEscapeShortcut.isEditingText(firstResponder: nil))
    }

    func testRecordingTrackerCountsNestedSessionsAndClampsAtZero() {
        let tracker = ShortcutRecordingTracker()
        XCTAssertFalse(tracker.isRecording)
        tracker.begin()
        XCTAssertTrue(tracker.isRecording)
        tracker.begin()
        tracker.end()
        XCTAssertTrue(tracker.isRecording)
        tracker.end()
        XCTAssertFalse(tracker.isRecording)
        tracker.end()
        XCTAssertFalse(tracker.isRecording)
    }
}
