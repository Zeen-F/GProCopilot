import AppKit
import SwiftUI

/// 主窗口无修饰键 `Esc` 关闭快捷键的纯判定逻辑。
enum MainWindowEscapeShortcut {
    static let escapeKeyCode: UInt16 = 53
    private static let blockingModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    static func shouldClose(keyCode: UInt16,
                            modifierFlags: NSEvent.ModifierFlags,
                            isMainWindow: Bool,
                            hasAttachedSheet: Bool,
                            hasModalWindow: Bool,
                            isRecordingShortcut: Bool,
                            isEditingText: Bool,
                            isReleaseNotesPresented: Bool = false) -> Bool {
        guard keyCode == escapeKeyCode else { return false }
        guard modifierFlags.intersection(blockingModifiers).isEmpty else { return false }
        guard isMainWindow else { return false }
        return !hasAttachedSheet
            && !hasModalWindow
            && !isRecordingShortcut
            && !isEditingText
            && !isReleaseNotesPresented
    }

    /// 事件目标必须就是当前主窗口，且不是菜单栏面板/HUD 等 `NSPanel`。
    static func isTargetMainWindow(_ window: NSWindow?, mainWindow: NSWindow?) -> Bool {
        guard let window, let mainWindow, window === mainWindow else { return false }
        return !(window is NSPanel) && window.canBecomeMain
    }

    /// 字段编辑器或可编辑文本视图持有焦点时，`Esc` 应交给输入控件处理。
    static func isEditingText(firstResponder: NSResponder?) -> Bool {
        guard let textView = firstResponder as? NSTextView else { return false }
        return textView.isEditable
    }
}

/// 快捷键录制状态登记，供主窗口 `Esc` 判定在录制期间让事件透传给录制器。
@MainActor
final class ShortcutRecordingTracker {
    static let shared = ShortcutRecordingTracker()
    private var activeCount = 0

    var isRecording: Bool { activeCount > 0 }

    func begin() { activeCount += 1 }

    func end() { activeCount = max(0, activeCount - 1) }
}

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
    private let frameController: MainWindowFrameController
    private var escapeKeyMonitor: Any?
    private var escapeWindowCloseObserver: NSObjectProtocol?
    private weak var escapeObservedWindow: NSWindow?

    init(activateApplication: (@MainActor () -> Void)? = nil,
         setDockVisible: (@MainActor (Bool) -> Void)? = nil,
         presenterOverride: (@MainActor (AppState) -> Void)? = nil,
         frameController: MainWindowFrameController = .shared) {
        self.activateApplication = activateApplication ?? { NSApp.activate(ignoringOtherApps: true) }
        self.setDockVisible = setDockVisible ?? { visible in
            if visible {
                DockVisibilityCoordinator.showDockIcon()
            } else {
                DockVisibilityCoordinator.hideDockIcon()
            }
        }
        self.presenterOverride = presenterOverride
        self.frameController = frameController
        super.init()
    }

    deinit {
        if let escapeKeyMonitor {
            NSEvent.removeMonitor(escapeKeyMonitor)
        }
        if let escapeWindowCloseObserver {
            NotificationCenter.default.removeObserver(escapeWindowCloseObserver)
        }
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
        frameController.syncMinimumSize(for: window)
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

    func makeWindow(for state: AppState) -> NSWindow {
        let contentSize = MainWindowGeometry.initialContentSize()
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
        let hosting = NSHostingController(rootView: AnyView(root))
        hosting.sizingOptions = []
        hostingController = hosting
        window.contentViewController = hosting

        frameController.configureIfNeeded(window)
        installEscapeShortcutMonitor(for: window)
        return window
    }

    // MARK: - Esc 关闭主窗口

    private func installEscapeShortcutMonitor(for window: NSWindow) {
        removeEscapeShortcutMonitor()
        escapeObservedWindow = window
        escapeKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            guard let self, let window else { return event }
            let consumed = MainActor.assumeIsolated {
                self.handleEscapeKeyDown(event, window: window)
            }
            return consumed ? nil : event
        }
        escapeWindowCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self, weak window] _ in
            MainActor.assumeIsolated {
                guard let self, let window, self.escapeObservedWindow === window else { return }
                self.removeEscapeShortcutMonitor()
            }
        }
    }

    private func removeEscapeShortcutMonitor() {
        if let escapeKeyMonitor {
            NSEvent.removeMonitor(escapeKeyMonitor)
            self.escapeKeyMonitor = nil
        }
        if let escapeWindowCloseObserver {
            NotificationCenter.default.removeObserver(escapeWindowCloseObserver)
            self.escapeWindowCloseObserver = nil
        }
        escapeObservedWindow = nil
    }

    private func handleEscapeKeyDown(_ event: NSEvent, window: NSWindow) -> Bool {
        guard !event.isARepeat, let eventWindow = event.window else { return false }
        let shouldClose = MainWindowEscapeShortcut.shouldClose(
            keyCode: event.keyCode,
            modifierFlags: event.modifierFlags,
            isMainWindow: MainWindowEscapeShortcut.isTargetMainWindow(eventWindow, mainWindow: window),
            hasAttachedSheet: window.attachedSheet != nil || eventWindow.attachedSheet != nil,
            hasModalWindow: NSApp.modalWindow != nil,
            isRecordingShortcut: ShortcutRecordingTracker.shared.isRecording,
            isEditingText: MainWindowEscapeShortcut.isEditingText(firstResponder: eventWindow.firstResponder),
            isReleaseNotesPresented: state?.isReleaseNotesPresented ?? false
        )
        guard shouldClose else { return false }
        window.performClose(nil)
        return true
    }
}
