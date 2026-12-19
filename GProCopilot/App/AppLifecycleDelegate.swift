import AppKit

/// 关闭主窗口时的应用行为（默认仅关闭窗口，保留菜单栏后台运行）。
enum WindowCloseBehavior: String, CaseIterable, Identifiable, Equatable {
    case closeWindow
    case quitApp

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .closeWindow: return "仅关闭窗口"
        case .quitApp: return "退出应用"
        }
    }

    static func current(defaults: UserDefaults = .standard) -> WindowCloseBehavior {
        guard let raw = defaults.string(forKey: AppPreferenceKey.windowCloseBehavior),
              let behavior = WindowCloseBehavior(rawValue: raw) else {
            return .closeWindow
        }
        return behavior
    }
}

/// 根据关闭偏好与退出状态决定窗口动作。
enum WindowCloseAction: Equatable {
    case allowClose
    case hideWindow
    case quitApp

    static func resolve(behavior: WindowCloseBehavior, isTerminating: Bool) -> WindowCloseAction {
        if isTerminating { return .allowClose }
        switch behavior {
        case .closeWindow: return .hideWindow
        case .quitApp: return .quitApp
        }
    }
}

/// Dock 图标显隐协调器：有可见主窗口时显示 Dock 图标，无主窗口时切回 `.accessory`。
@MainActor
enum DockVisibilityCoordinator {
    private static var observers: [NSObjectProtocol] = []

    static func startMonitoring() {
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.willCloseNotification,
        ]
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { note in
                guard !(note.object is NSPanel) else { return }
                Task { @MainActor in refresh() }
            }
        }
        refresh()
    }

    static func showDockIcon() {
        setActivationPolicy(.regular)
    }

    static func hideDockIcon() {
        setActivationPolicy(.accessory)
    }

    private static func setActivationPolicy(_ policy: NSApplication.ActivationPolicy) {
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
    }

    private static func hasVisibleMainWindow() -> Bool {
        NSApp.windows.contains {
            $0.isVisible && $0.styleMask.contains(.titled) && !($0 is NSPanel)
        }
    }

    static func refresh() {
        let desired: NSApplication.ActivationPolicy = hasVisibleMainWindow() ? .regular : .accessory
        setActivationPolicy(desired)
    }
}

/// 透明转发原 SwiftUI 窗口代理并拦截 `windowShouldClose(_:)`，按用户偏好隐藏窗口或退出应用。
final class MainWindowCloseDelegate: NSObject, NSWindowDelegate {
    private weak var originalDelegate: NSWindowDelegate?
    private let behaviorProvider: () -> WindowCloseBehavior
    private let isTerminatingProvider: () -> Bool
    private let onBeforeHide: (NSWindow) -> Void

    init(originalDelegate: NSWindowDelegate?,
         behaviorProvider: @escaping () -> WindowCloseBehavior = { WindowCloseBehavior.current() },
         isTerminatingProvider: @escaping () -> Bool,
         onBeforeHide: @escaping (NSWindow) -> Void = { _ in }) {
        self.originalDelegate = originalDelegate
        self.behaviorProvider = behaviorProvider
        self.isTerminatingProvider = isTerminatingProvider
        self.onBeforeHide = onBeforeHide
        super.init()
    }

    override func responds(to aSelector: Selector!) -> Bool {
        super.responds(to: aSelector) || (originalDelegate?.responds(to: aSelector) ?? false)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if super.responds(to: aSelector) { return self }
        return originalDelegate
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        switch WindowCloseAction.resolve(
            behavior: behaviorProvider(),
            isTerminating: isTerminatingProvider()
        ) {
        case .allowClose:
            return originalDelegate?.windowShouldClose?(sender) ?? true
        case .hideWindow:
            onBeforeHide(sender)
            sender.orderOut(nil)
            DockVisibilityCoordinator.refresh()
            return false
        case .quitApp:
            DispatchQueue.main.async { NSApp.terminate(nil) }
            return false
        }
    }
}

@MainActor
struct AppLifecycleEnvironment {
    var makeState: @MainActor () -> AppState
    var mainWindowPresenter: MainWindowPresenting
    var installStatusBar: @MainActor (AppState, MainWindowPresenting, AppLogger) -> Void
    var resolveLaunchMode: @MainActor () -> AppLaunchMode
    var applyAppIcon: @MainActor () -> Void
    var applyAppearance: @MainActor () -> Void
    var startDockMonitoring: @MainActor () -> Void
    var setDockVisible: @MainActor (Bool) -> Void
    var updateCheckDelay: Duration
    var blocksInTestHost: Bool

    static func production() -> AppLifecycleEnvironment {
        AppLifecycleEnvironment(
            makeState: { AppState() },
            mainWindowPresenter: MainWindowController.shared,
            installStatusBar: { state, presenter, logger in
                StatusBarController.shared.install(state: state,
                                                   mainWindowPresenter: presenter,
                                                   logger: logger)
            },
            resolveLaunchMode: { AppLaunchModeResolver.current() },
            applyAppIcon: {
                if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
                   let icon = NSImage(contentsOf: url) {
                    NSApp.applicationIconImage = icon
                }
            },
            applyAppearance: { AppAppearance.applyCurrent() },
            startDockMonitoring: { DockVisibilityCoordinator.startMonitoring() },
            setDockVisible: { visible in
                if visible {
                    DockVisibilityCoordinator.showDockIcon()
                } else {
                    DockVisibilityCoordinator.hideDockIcon()
                }
            },
            updateCheckDelay: .seconds(3),
            blocksInTestHost: true
        )
    }
}

/// 应用生命周期代理：应用启动即初始化状态栏、主窗口托管与登录自启分流。
@MainActor
final class AppLifecycleDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private(set) static weak var shared: AppLifecycleDelegate?

    private(set) var isTerminating = false
    private var closeDelegates: [ObjectIdentifier: MainWindowCloseDelegate] = [:]
    private(set) var appState: AppState?
    private let environment: AppLifecycleEnvironment
    private var didFinishLaunching = false
    private var launchTasksScheduled = false
    private var launchTask: Task<Void, Never>?
    private var capturedLaunchMode: AppLaunchMode?

    override init() {
        self.environment = .production()
        super.init()
        Self.shared = self
    }

    init(environment: AppLifecycleEnvironment) {
        self.environment = environment
        super.init()
        Self.shared = self
    }

    func configure(state: AppState) {
        appState = state
        environment.mainWindowPresenter.configure(state: state)
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        capturedLaunchMode = environment.resolveLaunchMode()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.shared = self
        didFinishLaunching = true
        guard !(environment.blocksInTestHost && Self.isRunningTests) else { return }

        environment.applyAppIcon()
        environment.applyAppearance()
        environment.startDockMonitoring()
        if !Self.isRunningTests {
            NSApp.mainMenu = AppMainMenu.make(
                settingsTarget: self,
                settingsAction: #selector(openSettingsMenuItem(_:)),
                pageTarget: self,
                pageAction: #selector(openPageMenuItem(_:))
            )
        }

        if appState == nil {
            configure(state: environment.makeState())
        }
        guard let state = appState else { return }
        environment.installStatusBar(state, environment.mainWindowPresenter, state.logger)
        presentLaunchUI(for: capturedLaunchMode ?? environment.resolveLaunchMode(), state: state)
        scheduleLaunchTasksIfReady()
    }

    func openSettings() {
        environment.mainWindowPresenter.showSettings()
    }

    @objc func openSettingsMenuItem(_ sender: Any?) {
        openSettings()
    }

    @objc func openPageMenuItem(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let page = NativePage(rawValue: rawValue) else { return }
        openPage(page)
    }

    /// 从主菜单跳转页面：先写入目标页再唤起主窗口；未连接时拒绝需要连接的页面。
    func openPage(_ page: NativePage) {
        guard let state = appState else { return }
        guard !page.needsConnection || state.isConnected else { return }
        // 直接更新 activeNativePage，避免依赖 AppRootView 消费请求造成菜单勾选滞后。
        state.selectPage(page)
        environment.mainWindowPresenter.showMainWindow()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(openSettingsMenuItem(_:)) {
            return true
        }
        guard menuItem.action == #selector(openPageMenuItem(_:)),
              let rawValue = menuItem.representedObject as? String,
              let page = NativePage(rawValue: rawValue) else {
            return true
        }
        guard let state = appState else {
            menuItem.state = .off
            return false
        }
        menuItem.state = state.activeNativePage == page ? .on : .off
        return !page.needsConnection || state.isConnected
    }

    private func presentLaunchUI(for mode: AppLaunchMode, state: AppState) {
        switch mode {
        case .loginItem:
            environment.setDockVisible(false)
            state.logger.log(.info, module: "App", "检测到登录自启，静默驻留菜单栏")
        case .manual:
            state.logger.log(.info, module: "App", "手动启动，打开主窗口")
            environment.mainWindowPresenter.showMainWindow()
        }
    }

    /// 在启动完成后做一次登录项静默对账，并延迟数秒发起自动检查更新。
    /// 单元测试宿主进程不得触碰本机登录项或发起真实网络请求。
    private func scheduleLaunchTasksIfReady() {
        guard didFinishLaunching, let state = appState, !launchTasksScheduled else { return }
        guard !(environment.blocksInTestHost && Self.isRunningTests) else { return }
        launchTasksScheduled = true
        state.reconcileAutostartOnLaunch()
        let delay = environment.updateCheckDelay
        launchTask = Task { @MainActor [weak state] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let state else { return }
            await state.updateService.checkForUpdates(userInitiated: false)
        }
    }

    private static var isRunningTests: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || environment["XCTestSessionIdentifier"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    func attachCloseDelegateIfNeeded(to window: NSWindow, onBeforeHide: @escaping (NSWindow) -> Void) {
        guard window.styleMask.contains(.titled), !(window is NSPanel) else { return }
        if window.delegate is MainWindowCloseDelegate { return }
        let id = ObjectIdentifier(window)
        let proxy = MainWindowCloseDelegate(
            originalDelegate: window.delegate,
            isTerminatingProvider: { [weak self] in self?.isTerminating ?? false },
            onBeforeHide: onBeforeHide
        )
        closeDelegates[id] = proxy
        window.delegate = proxy
    }

    func detachCloseDelegate(for window: NSWindow) {
        closeDelegates.removeValue(forKey: ObjectIdentifier(window))
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        isTerminating = true
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        isTerminating = true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            environment.mainWindowPresenter.showMainWindow()
            return false
        }
        return true
    }
}
