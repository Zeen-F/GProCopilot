import AppKit

/// 主窗口的尺寸策略：启动尺寸、最小尺寸、历史 frame 恢复与屏幕边界修正。
///
/// 尺寸都以 **content size**（不含标题栏）表达；真正写入 NSWindow 时会用
/// `frameRect(forContentRect:)` 换算成 frame，避免在可用区域边缘超出屏幕。
enum MainWindowGeometry {
    /// 标准启动内容尺寸。
    static let preferredContentSize = CGSize(width: 1200, height: 780)
    /// 启动尺寸上限，避免在大屏上被拉得过宽。
    static let maximumContentSize = CGSize(width: 1500, height: 1000)
    /// 最小窗口尺寸（按 frame 计，含标题栏/工具栏）；屏幕更小时会按 visibleFrame 收缩。
    static let minimumWindowFrameSize = CGSize(width: 900, height: 620)
    /// 启动窗口宽高不超过当前屏幕可用区域的 85%。
    static let maximumVisibleRatio: CGFloat = 0.85

    /// 带统一工具栏的窗口里，标题栏 + 工具栏占用的高度。
    /// 从窗口 frame 换算 content 约束时需要扣除。
    static let toolbarChromeHeight: CGFloat = 52

    static var launchScreen: NSScreen? {
        NSScreen.main ?? NSScreen.screens.first
    }

    static func initialContentSize(for screen: NSScreen? = launchScreen) -> CGSize {
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1600, height: 1000)
        let maxWidth = min(maximumContentSize.width,
                           floor(visible.width * maximumVisibleRatio))
        let maxHeight = min(maximumContentSize.height,
                            floor(visible.height * maximumVisibleRatio))
        let minWidth = min(minimumWindowFrameSize.width, floor(visible.width))
        let minHeight = min(minimumWindowFrameSize.height - toolbarChromeHeight,
                            floor(visible.height - toolbarChromeHeight))

        return CGSize(
            width: max(minWidth, min(preferredContentSize.width, maxWidth)),
            height: max(minHeight, min(preferredContentSize.height, maxHeight))
        )
    }

    static func minimumContentSize(for screen: NSScreen? = launchScreen) -> CGSize {
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1600, height: 1000)
        return CGSize(
            width: min(minimumWindowFrameSize.width, floor(visible.width)),
            height: max(320,
                        min(minimumWindowFrameSize.height - toolbarChromeHeight,
                            floor(visible.height - toolbarChromeHeight)))
        )
    }

    /// 把 frame 收进指定屏幕的可用区域；尺寸过大时先缩小，再贴边。
    static func fitted(_ frame: NSRect, in visible: NSRect) -> NSRect {
        var result = frame
        result.size.width = min(result.size.width, visible.width)
        result.size.height = min(result.size.height, visible.height)
        result.origin.x = min(max(result.origin.x, visible.minX),
                              visible.maxX - result.size.width)
        result.origin.y = min(max(result.origin.y, visible.minY),
                              visible.maxY - result.size.height)
        return result
    }

    static func centered(size: CGSize, in visible: NSRect) -> NSRect {
        NSRect(x: visible.midX - size.width / 2,
               y: visible.midY - size.height / 2,
               width: size.width,
               height: size.height)
    }
}

/// 主窗口首次创建时套用启动尺寸 / 恢复上次 frame，并在之后持续保存。
///
/// 只在窗口第一次挂到 NSView 时调整一次，页面切换不会重算；
/// 用户手动 resize 只保存，不反向重置。
final class MainWindowFrameController {
    static let shared = MainWindowFrameController()

    private static let frameDefaultsKey = AppPreferenceKey.windowFrame
    /// 恢复的 frame 至少要有这么大面积落在某块屏幕上，否则视为已失效。
    private static let minimumRestorableIntersection: CGFloat = 120 * 80

    private var configuredWindows: Set<ObjectIdentifier> = []
    private var observers: [ObjectIdentifier: [NSObjectProtocol]] = [:]
    private var pendingSave: DispatchWorkItem?

    private init() {}

    func configureIfNeeded(_ window: NSWindow) {
        guard window.styleMask.contains(.titled), !(window is NSPanel) else { return }
        let id = ObjectIdentifier(window)
        guard !configuredWindows.contains(id) else { return }
        configuredWindows.insert(id)

        applyInitialFrame(to: window)
        updateMinimumSize(for: window)
        installObservers(for: window)
        MainActor.assumeIsolated {
            AppLifecycleDelegate.shared?.attachCloseDelegateIfNeeded(to: window) { [weak self] target in
                self?.saveNow(target)
            }
        }
    }

    // MARK: - 首次尺寸

    private func applyInitialFrame(to window: NSWindow) {
        let launchScreen = window.screen ?? MainWindowGeometry.launchScreen
        guard let launchScreen else { return }

        if let saved = savedFrame() {
            if let screen = bestScreen(for: saved) {
                // 上次的屏幕还在：保留位置，必要时收进可用区域。
                window.setFrame(MainWindowGeometry.fitted(saved, in: screen.visibleFrame),
                                display: false)
            } else {
                // 位置已失效（拔掉外接屏等）：保留尺寸，回到当前屏幕居中。
                var size = saved.size
                size.width = min(size.width, launchScreen.visibleFrame.width)
                size.height = min(size.height, launchScreen.visibleFrame.height)
                window.setFrame(MainWindowGeometry.centered(size: size,
                                                            in: launchScreen.visibleFrame),
                                display: false)
            }
            return
        }

        let content = MainWindowGeometry.initialContentSize(for: launchScreen)
        let frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        let size = CGSize(
            width: min(frame.width, floor(launchScreen.visibleFrame.width)),
            height: min(frame.height, floor(launchScreen.visibleFrame.height))
        )
        window.setFrame(MainWindowGeometry.centered(size: size,
                                                    in: launchScreen.visibleFrame),
                        display: false)
    }

    // MARK: - 最小尺寸

    private func updateMinimumSize(for window: NSWindow) {
        guard let screen = window.screen ?? MainWindowGeometry.launchScreen else { return }
        let content = MainWindowGeometry.minimumContentSize(for: screen)
        let frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
        window.contentMinSize = NSSize(width: content.width, height: content.height)
        window.minSize = NSSize(width: min(frame.width, screen.visibleFrame.width),
                                height: min(frame.height, screen.visibleFrame.height))
    }

    // MARK: - 观察

    private func installObservers(for window: NSWindow) {
        let id = ObjectIdentifier(window)
        var tokens: [NSObjectProtocol] = []
        let center = NotificationCenter.default

        tokens.append(center.addObserver(
            forName: NSWindow.didMoveNotification, object: window, queue: .main
        ) { [weak self, weak window] _ in
            guard let self, let window else { return }
            self.scheduleSave(window)
        })

        tokens.append(center.addObserver(
            forName: NSWindow.didResizeNotification, object: window, queue: .main
        ) { [weak self, weak window] _ in
            guard let self, let window else { return }
            self.scheduleSave(window)
        })

        // 拖到另一块屏幕时，最小尺寸和边界要跟着新屏幕走。
        tokens.append(center.addObserver(
            forName: NSWindow.didChangeScreenNotification, object: window, queue: .main
        ) { [weak self, weak window] _ in
            guard let self, let window, let screen = window.screen else { return }
            self.updateMinimumSize(for: window)
            let fitted = MainWindowGeometry.fitted(window.frame, in: screen.visibleFrame)
            if fitted != window.frame {
                window.setFrame(fitted, display: true)
            }
            self.scheduleSave(window)
        })

        tokens.append(center.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            self.saveNow(window)
            MainActor.assumeIsolated {
                AppLifecycleDelegate.shared?.detachCloseDelegate(for: window)
            }
            for token in self.observers.removeValue(forKey: id) ?? [] {
                center.removeObserver(token)
            }
            self.configuredWindows.remove(id)
        })

        tokens.append(center.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self, weak window] _ in
            guard let self, let window else { return }
            self.saveNow(window)
        })

        observers[id] = tokens
    }

    // MARK: - 保存 / 恢复

    private func scheduleSave(_ window: NSWindow) {
        pendingSave?.cancel()
        let item = DispatchWorkItem { [weak window] in
            guard let window, window.isVisible else { return }
            UserDefaults.standard.set(NSStringFromRect(window.frame),
                                      forKey: Self.frameDefaultsKey)
        }
        pendingSave = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    private func saveNow(_ window: NSWindow) {
        pendingSave?.cancel()
        pendingSave = nil
        guard window.isVisible, window.frame.width > 0, window.frame.height > 0 else { return }
        UserDefaults.standard.set(NSStringFromRect(window.frame),
                                  forKey: Self.frameDefaultsKey)
    }

    private func savedFrame() -> NSRect? {
        guard let raw = UserDefaults.standard.string(forKey: Self.frameDefaultsKey) else {
            return nil
        }
        let rect = NSRectFromString(raw)
        guard rect.width > 0, rect.height > 0 else { return nil }
        return rect
    }

    /// 找出与保存 frame 交集最大的屏幕；交集过小视为位置已失效。
    private func bestScreen(for frame: NSRect) -> NSScreen? {
        var best: (screen: NSScreen, area: CGFloat)?
        for screen in NSScreen.screens {
            let intersection = frame.intersection(screen.visibleFrame)
            guard !intersection.isNull else { continue }
            let area = intersection.width * intersection.height
            if area > (best?.area ?? 0) {
                best = (screen, area)
            }
        }
        guard let best, best.area >= Self.minimumRestorableIntersection else { return nil }
        return best.screen
    }
}
