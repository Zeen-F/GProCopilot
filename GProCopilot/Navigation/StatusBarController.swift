import AppKit
import SwiftUI

/// 原生状态栏图标与非激活控制面板；点击图标不激活应用或前置后台主窗口。
@MainActor
final class StatusBarController: NSObject {
    static let shared = StatusBarController()

    private var statusItem: NSStatusItem?
    private var panel: StatusBarPanel?
    private var globalMonitor: Any?
    private var localMonitor: Any?
    private weak var state: AppState?
    private weak var mainWindowPresenter: MainWindowPresenting?

    private override init() {
        super.init()
    }

    init(mainWindowPresenter: MainWindowPresenting?) {
        self.mainWindowPresenter = mainWindowPresenter
        super.init()
    }

    // MARK: - 安装

    func install(state: AppState,
                 mainWindowPresenter: MainWindowPresenting? = nil,
                 logger: AppLogger = .shared) {
        self.state = state
        self.mainWindowPresenter = mainWindowPresenter ?? MainWindowController.shared
        TopCapsuleHUD.shared.statusItemFrameProvider = { [weak self] screen in
            self?.statusItemFrame(on: screen)
        }
        guard statusItem == nil else { return }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = Self.icon()
        item.button?.imagePosition = .imageOnly
        item.button?.toolTip = "GPro Copilot"
        item.button?.target = self
        item.button?.action = #selector(togglePanel)
        item.button?.sendAction(on: [.leftMouseDown])
        statusItem = item
        logger.log(.info, module: "StatusBar", "状态栏图标已安装")
    }

    /// 返回状态栏图标在目标屏的坐标；跨屏时按右侧偏移投影到目标屏，隐藏菜单栏或无法定位时回退右上角。
    func statusItemFrame(on targetScreen: NSScreen) -> NSRect? {
        guard let window = statusItem?.button?.window, window.isVisible else { return nil }
        let frame = window.frame
        guard frame.width > 0, frame.height > 0 else { return nil }
        guard let target = Self.displayNumber(of: targetScreen),
              let current = window.screen.flatMap(Self.displayNumber(of:)) else { return nil }
        if target == current {
            guard targetScreen.frame.contains(CGPoint(x: frame.midX, y: frame.midY)) else { return nil }
            return frame
        }
        guard let hostScreen = window.screen else { return nil }
        return TopCapsuleHUD.Layout.projectedIconFrame(
            itemFrame: frame,
            hostScreenFrame: hostScreen.frame,
            targetScreenFrame: targetScreen.frame)
    }

    // MARK: - 面板

    @objc private func togglePanel() {
        if panel?.isVisible == true {
            closePanel()
        } else {
            showPanel()
        }
    }

    private func showPanel() {
        guard let button = statusItem?.button, let state else { return }
        let panel = self.panel ?? StatusBarPanel()
        self.panel = panel
        let root = AppMenuBarPanel(
            onOpenMainWindow: { [weak self] in self?.openMainWindow() },
            onOpenSettings: { [weak self] in self?.openSettings() },
            onOpenAvailableUpdate: { [weak self] in self?.openAvailableUpdate() }
        )
            .environmentObject(state)
            .fixedSize(horizontal: false, vertical: true)
            .background {
                PanelVisualEffectBackground()
                    .clipShape(RoundedRectangle(cornerRadius: AppMenuBarPanel.cornerRadius, style: .continuous))
            }
            .overlay {
                PanelOutlineStyle()
            }
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { [weak self] height in
                self?.resizePanel(height: height)
            }
        let hosting = NSHostingController(rootView: root)
        panel.contentViewController = hosting
        let fitted = hosting.sizeThatFits(in: NSSize(width: AppMenuBarPanel.width, height: 2400))
        positionPanel(size: NSSize(width: AppMenuBarPanel.width, height: ceil(fitted.height)))
        state.menuBarPanelVisible = true
        button.highlight(true)
        panel.makeKeyAndOrderFront(nil)
        installEventMonitors()
    }

    private func resizePanel(height: CGFloat) {
        guard let panel, panel.isVisible, height > 0,
              abs(panel.frame.height - ceil(height)) > 0.5 else { return }
        positionPanel(size: NSSize(width: AppMenuBarPanel.width, height: ceil(height)))
    }

    private func positionPanel(size: NSSize) {
        guard let panel, let iconWindow = statusItem?.button?.window,
              let screen = iconWindow.screen else { return }
        var origin = TopCapsuleHUD.Layout.origin(panelSize: size, visibleFrame: screen.visibleFrame,
                                                 iconFrame: iconWindow.frame)
        // 共用 HUD 的中轴与左右 12 pt 夹紧，控制面板距菜单栏更近（6 pt）。
        origin.y = screen.visibleFrame.maxY - size.height - 6
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    private func closePanel() {
        panel?.orderOut(nil)
        // 销毁本次托管树，确保拖动中收起也执行滑块的 onDisappear 解除隔离。
        panel?.contentViewController = nil
        state?.menuBarPanelVisible = false
        statusItem?.button?.highlight(false)
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
    }

    private func isMouseInsideStatusItemButton() -> Bool {
        guard let buttonWindow = statusItem?.button?.window else { return false }
        return buttonWindow.frame.contains(NSEvent.mouseLocation)
    }

    private func installEventMonitors() {
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isMouseInsideStatusItemButton() else { return }
                self.closePanel()
            }
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown]) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                guard let self else { return false }
                if event.type == .keyDown {
                    if event.keyCode == 53 {
                        self.closePanel()
                        return true
                    }
                } else if event.window !== self.panel
                            && event.window !== self.statusItem?.button?.window
                            && !self.isMouseInsideStatusItemButton() {
                    // 图标自身的 mouseDown 交给 togglePanel，避免先关后开反弹。
                    self.closePanel()
                }
                return false
            }
            return consumed ? nil : event
        }
    }

    // MARK: - 主窗口

    /// 只有用户明确点「打开主窗口」/设置入口时才激活应用、还原并前置窗口。
    func openMainWindow() {
        closePanel()
        mainWindowPresenter?.showMainWindow()
    }

    func openSettings() {
        closePanel()
        mainWindowPresenter?.showSettings()
    }

    func openAvailableUpdate() {
        closePanel()
        mainWindowPresenter?.showSettings()
        state?.presentReleaseNotes()
    }

    // MARK: - 图标

    private static func icon() -> NSImage? {
        guard let url = Bundle.main.url(forResource: "menu_bar", withExtension: "svg"),
              let image = NSImage(contentsOf: url) else {
            return NSImage(systemSymbolName: "display", accessibilityDescription: "GPro Copilot")
        }
        image.isTemplate = true
        image.size = NSSize(width: 20, height: 20)
        return image
    }

    private static func displayNumber(of screen: NSScreen) -> NSNumber? {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
    }
}

private final class StatusBarPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        setAccessibilityLabel("GPro Copilot 控制面板")
    }
}

/// 激活浮窗的锐利边缘；随 SwiftUI 外观在深浅色下切换。
private struct PanelOutlineStyle: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        RoundedRectangle(cornerRadius: AppMenuBarPanel.cornerRadius, style: .continuous)
            .strokeBorder(colorScheme == .dark
                              ? Color.white.opacity(0.14)
                              : Color.black.opacity(0.08),
                          lineWidth: 0.75)
    }
}

/// 非激活 `NSPanel` 上的毛玻璃背景。
///
/// SwiftUI 的 `Material` 会跟随窗口激活状态退化；`nonactivatingPanel` 从不成为
/// 主窗口，浅色模式下底色会发灰。这里显式使用 `.active` 状态的
/// `NSVisualEffectView`，让面板在未激活时也保持正常的 popover 毛玻璃。
private struct PanelVisualEffectBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .popover
        view.blendingMode = .behindWindow
        view.state = .active
        view.isEmphasized = false
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = .popover
        nsView.blendingMode = .behindWindow
        nsView.state = .active
    }
}
