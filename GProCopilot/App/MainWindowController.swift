import AppKit
import SwiftUI

/// 需要打开主窗口或设置页的调用方使用的窄协议；便于测试菜单栏与生命周期路由。
@MainActor
protocol MainWindowPresenting: AnyObject {
    func configure(state: AppState)
    func showMainWindow()
    func showSettings()
}

/// AppKit 主窗口托管：单例复用 `NSWindowController` + `NSHostingController`，
/// 不依赖 SwiftUI `Window` scene 或 `openWindow` 环境动作。
@MainActor
final class MainWindowController: NSObject, MainWindowPresenting {
    static let shared = MainWindowController()

    private var state: AppState?
    private var windowController: NSWindowController?
    private var hostingController: NSHostingController<AnyView>?
    private let activateApplication: @MainActor () -> Void
    private let setDockVisible: @MainActor (Bool) -> Void
    private let presenterOverride: (@MainActor (AppState) -> Void)?

    init(activateApplication: (@MainActor () -> Void)? = nil,
         setDockVisible: (@MainActor (Bool) -> Void)? = nil,
         presenterOverride: (@MainActor (AppState) -> Void)? = nil) {
        self.activateApplication = activateApplication ?? { NSApp.activate(ignoringOtherApps: true) }
        self.setDockVisible = setDockVisible ?? { visible in
            if visible {
                DockVisibilityCoordinator.showDockIcon()
            } else {
                DockVisibilityCoordinator.hideDockIcon()
            }
        }
        self.presenterOverride = presenterOverride
        super.init()
    }

    func configure(state: AppState) {
        self.state = state
    }

    func showMainWindow() {
        guard let state else { return }
        setDockVisible(true)
        activateApplication()
        if let presenterOverride {
            presenterOverride(state)
            return
        }
        let window = ensureWindow(for: state)
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
    }

    func showSettings() {
        state?.navigate(to: .settings)
        showMainWindow()
    }

    private func ensureWindow(for state: AppState) -> NSWindow {
        if let existing = windowController?.window {
            return existing
        }
        let window = makeWindow(for: state)
        windowController = NSWindowController(window: window)
        return window
    }

    private func makeWindow(for state: AppState) -> NSWindow {
        let screen = MainWindowGeometry.launchScreen
        let contentSize = MainWindowGeometry.initialContentSize(for: screen)
        let minimumContentSize = MainWindowGeometry.minimumContentSize(for: screen)
        let styleMask: NSWindow.StyleMask = [
            .titled, .closable, .miniaturizable, .resizable, .fullSizeContentView
        ]
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        window.title = "GPro Copilot"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed

        let toolbar = NSToolbar(identifier: NSToolbar.Identifier("GProCopilot.MainWindow"))
        window.toolbar = toolbar

        let root = AppRootView()
            .environmentObject(state)
            .frame(minWidth: minimumContentSize.width,
                   minHeight: minimumContentSize.height)
        let hosting = NSHostingController(rootView: AnyView(root))
        hosting.sizingOptions = []
        hostingController = hosting
        window.contentViewController = hosting

        MainWindowFrameController.shared.configureIfNeeded(window)
        return window
    }
}
