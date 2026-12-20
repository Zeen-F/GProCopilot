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
