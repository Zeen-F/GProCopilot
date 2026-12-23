import AppKit

/// 主窗口的尺寸策略：启动尺寸、最小尺寸、推荐尺寸、历史 frame 恢复与屏幕边界修正。
///
/// 主窗口启用 `.fullSizeContentView`，内容区已覆盖标题栏；几何尺寸直接按 frame 语义计算，
/// 不再额外扣除或叠加标题栏高度。
enum MainWindowGeometry {
    /// 标准启动尺寸（也是缩放吸附的推荐尺寸基准）。
    static let preferredContentSize = CGSize(width: 1200, height: 780)
    /// 启动尺寸上限，避免在大屏上被拉得过宽。
    static let maximumContentSize = CGSize(width: 1500, height: 1000)
    /// 最小窗口 frame 尺寸；屏幕更小时按 visibleFrame 收缩。
    static let minimumWindowFrameSize = CGSize(width: 900, height: 620)
    /// 启动窗口宽高不超过当前屏幕可用区域的 85%。
    static let maximumVisibleRatio: CGFloat = 0.85
    /// 无屏幕信息时的兜底可用区域，与历史默认屏幕尺寸一致。
    static let fallbackVisibleFrame = NSRect(x: 0, y: 0, width: 1600, height: 1000)

    static var launchScreen: NSScreen? {
        NSScreen.main ?? NSScreen.screens.first
    }

    static func visibleFrame(for window: NSWindow) -> NSRect {
        (window.screen ?? launchScreen)?.visibleFrame ?? fallbackVisibleFrame
    }

    static func initialContentSize(forVisibleFrame visible: NSRect) -> CGSize {
        let maxWidth = min(maximumContentSize.width,
                           floor(visible.width * maximumVisibleRatio))
        let maxHeight = min(maximumContentSize.height,
                            floor(visible.height * maximumVisibleRatio))
        let minWidth = min(minimumWindowFrameSize.width, floor(visible.width))
        let minHeight = min(minimumWindowFrameSize.height, floor(visible.height))

        return CGSize(
            width: max(minWidth, min(preferredContentSize.width, maxWidth)),
            height: max(minHeight, min(preferredContentSize.height, maxHeight))
        )
    }

    static func initialContentSize(for screen: NSScreen? = launchScreen) -> CGSize {
        initialContentSize(forVisibleFrame: screen?.visibleFrame ?? fallbackVisibleFrame)
    }

    static func minimumContentSize(forVisibleFrame visible: NSRect) -> CGSize {
        CGSize(
            width: min(minimumWindowFrameSize.width, floor(visible.width)),
            height: min(minimumWindowFrameSize.height, floor(visible.height))
        )
    }

    static func minimumContentSize(for screen: NSScreen? = launchScreen) -> CGSize {
        minimumContentSize(forVisibleFrame: screen?.visibleFrame ?? fallbackVisibleFrame)
    }

    /// `.fullSizeContentView` 下 content 与 frame 区域一致，最小 frame 直接等于最小尺寸常量的屏幕钳制结果。
    static func minimumFrameSize(for window: NSWindow, visibleFrame: NSRect) -> CGSize {
        let content = minimumContentSize(forVisibleFrame: visibleFrame)
        let frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
        return CGSize(width: min(frame.width, visibleFrame.width),
                      height: min(frame.height, visibleFrame.height))
    }

    /// 缩放吸附的推荐 frame 尺寸：基于启动尺寸换算，且不低于最小 frame。
    static func recommendedFrameSize(for window: NSWindow, visibleFrame: NSRect) -> CGSize {
        let content = initialContentSize(forVisibleFrame: visibleFrame)
        let frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content)).size
        let minimum = minimumFrameSize(for: window, visibleFrame: visibleFrame)
        return CGSize(width: max(frame.width, minimum.width),
                      height: max(frame.height, minimum.height))
    }

    /// 把过小的 frame 放大到最小尺寸，再收进屏幕可用区域。
    static func clampedToMinimumFrame(_ frame: NSRect,
                                      minimumFrameSize: CGSize,
                                      in visible: NSRect) -> NSRect {
        var result = frame
        result.size.width = max(result.size.width, minimumFrameSize.width)
        result.size.height = max(result.size.height, minimumFrameSize.height)
        return fitted(result, in: visible)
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

/// 纯逻辑缩放吸附状态机：宽高独立吸附到推荐尺寸，使用滞回阈值避免边缘抖动与重复震动。
struct WindowResizeSnapper {
    let enterThreshold: CGFloat
    let releaseThreshold: CGFloat
    private(set) var isWidthSnapped = false
    private(set) var isHeightSnapped = false

    init(enterThreshold: CGFloat = 10, releaseThreshold: CGFloat = 16) {
        self.enterThreshold = enterThreshold
        self.releaseThreshold = releaseThreshold
    }

    mutating func begin(currentSize: CGSize, targetSize: CGSize) {
        isWidthSnapped = abs(currentSize.width - targetSize.width) <= 1
        isHeightSnapped = abs(currentSize.height - targetSize.height) <= 1
    }

    mutating func process(proposedSize: CGSize,
                          targetSize: CGSize,
                          bypassSnap: Bool) -> (size: CGSize, didSnap: Bool) {
        guard !bypassSnap else {
            reset()
            return (proposedSize, false)
        }
        var didSnap = false
        let width = resolveAxis(proposed: proposedSize.width,
                                target: targetSize.width,
                                snapped: &isWidthSnapped,
                                didSnap: &didSnap)
        let height = resolveAxis(proposed: proposedSize.height,
                                 target: targetSize.height,
                                 snapped: &isHeightSnapped,
                                 didSnap: &didSnap)
        return (CGSize(width: width, height: height), didSnap)
    }

    mutating func reset() {
        isWidthSnapped = false
        isHeightSnapped = false
    }

    private func resolveAxis(proposed: CGFloat,
                             target: CGFloat,
                             snapped: inout Bool,
                             didSnap: inout Bool) -> CGFloat {
        let distance = abs(proposed - target)
        if snapped {
            if distance <= releaseThreshold {
                return target
            }
            snapped = false
            return proposed
        }
        if distance <= enterThreshold {
            snapped = true
            didSnap = true
            return target
        }
        return proposed
    }
}

/// 主窗口缩放代理：硬钳制最小尺寸，并在实时拖拽时吸附到推荐尺寸并触发触控板震动。
final class MainWindowResizeDelegate: NSObject, NSWindowDelegate {
    static let defaultHapticFeedback: () -> Void = {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    private let hapticFeedback: () -> Void
    private let isLiveResizeProvider: (NSWindow) -> Bool
    private var snapper = WindowResizeSnapper()

    init(hapticFeedback: @escaping () -> Void = MainWindowResizeDelegate.defaultHapticFeedback,
         isLiveResizeProvider: @escaping (NSWindow) -> Bool = { $0.inLiveResize }) {
        self.hapticFeedback = hapticFeedback
        self.isLiveResizeProvider = isLiveResizeProvider
        super.init()
    }

    func windowWillStartLiveResize(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        let visibleFrame = MainWindowGeometry.visibleFrame(for: window)
        let recommended = MainWindowGeometry.recommendedFrameSize(
            for: window, visibleFrame: visibleFrame)
        snapper.begin(currentSize: window.frame.size, targetSize: recommended)
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        snapper.reset()
    }

    func windowWillResize(_ sender: NSWindow, to frameSize: NSSize) -> NSSize {
        let visibleFrame = MainWindowGeometry.visibleFrame(for: sender)
        let minimum = MainWindowGeometry.minimumFrameSize(
            for: sender, visibleFrame: visibleFrame)
        var result = NSSize(width: max(frameSize.width, minimum.width),
                            height: max(frameSize.height, minimum.height))
        if isLiveResizeProvider(sender) {
            let recommended = MainWindowGeometry.recommendedFrameSize(
                for: sender, visibleFrame: visibleFrame)
            let snapped = snapper.process(
                proposedSize: result,
                targetSize: recommended,
                bypassSnap: NSEvent.modifierFlags.contains(.option))
            result = snapped.size
            if snapped.didSnap {
                hapticFeedback()
            }
            result.width = max(result.width, minimum.width)
            result.height = max(result.height, minimum.height)
        }
        return result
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
    private var resizeDelegates: [ObjectIdentifier: MainWindowResizeDelegate] = [:]
    private var pendingSave: DispatchWorkItem?
    private let defaults: UserDefaults
    private let hapticFeedback: () -> Void
    private let isLiveResizeProvider: (NSWindow) -> Bool

    init(defaults: UserDefaults = .standard,
         hapticFeedback: @escaping () -> Void = MainWindowResizeDelegate.defaultHapticFeedback,
         isLiveResizeProvider: @escaping (NSWindow) -> Bool = { $0.inLiveResize }) {
        self.defaults = defaults
        self.hapticFeedback = hapticFeedback
        self.isLiveResizeProvider = isLiveResizeProvider
    }

    func configureIfNeeded(_ window: NSWindow) {
        guard window.styleMask.contains(.titled), !(window is NSPanel) else { return }
        let id = ObjectIdentifier(window)
        guard !configuredWindows.contains(id) else { return }
        configuredWindows.insert(id)

        applyInitialFrame(to: window)
        clampFrameToVisibleScreen(for: window)
        let resizeDelegate = MainWindowResizeDelegate(
            hapticFeedback: hapticFeedback,
            isLiveResizeProvider: isLiveResizeProvider)
        resizeDelegates[id] = resizeDelegate
        // 必须先挂上缩放代理，再由 close delegate 包装转发，保证两者都能收到窗口回调。
        window.delegate = resizeDelegate
        installObservers(for: window)
        MainActor.assumeIsolated {
            AppLifecycleDelegate.shared?.attachCloseDelegateIfNeeded(to: window) { [weak self] target in
                self?.saveNow(target)
            }
        }
    }

    // MARK: - 首次尺寸

    private func applyInitialFrame(to window: NSWindow) {
        let launchVisibleFrame = (window.screen ?? MainWindowGeometry.launchScreen)?.visibleFrame
            ?? MainWindowGeometry.fallbackVisibleFrame
        let launchMinimumFrameSize = MainWindowGeometry.minimumFrameSize(
            for: window, visibleFrame: launchVisibleFrame)

        if let saved = savedFrame() {
            if let screen = bestScreen(for: saved) {
                // 上次的屏幕还在：保留位置，收进可用区域后再确保不低于最小尺寸。
                let fitted = MainWindowGeometry.fitted(saved, in: screen.visibleFrame)
                let clamped = MainWindowGeometry.clampedToMinimumFrame(
                    fitted,
                    minimumFrameSize: MainWindowGeometry.minimumFrameSize(
                        for: window, visibleFrame: screen.visibleFrame),
                    in: screen.visibleFrame)
                window.setFrame(clamped, display: false)
            } else {
                // 位置已失效（拔掉外接屏等）：保留尺寸，回到当前屏幕居中。
                var size = saved.size
                size.width = min(size.width, launchVisibleFrame.width)
                size.height = min(size.height, launchVisibleFrame.height)
                let centered = MainWindowGeometry.centered(size: size,
                                                           in: launchVisibleFrame)
                let clamped = MainWindowGeometry.clampedToMinimumFrame(
                    centered,
                    minimumFrameSize: launchMinimumFrameSize,
                    in: launchVisibleFrame)
                window.setFrame(clamped, display: false)
            }
            return
        }

        let content = MainWindowGeometry.initialContentSize(for: window.screen ?? MainWindowGeometry.launchScreen)
        let frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: content))
        let size = CGSize(
            width: min(frame.width, floor(launchVisibleFrame.width)),
            height: min(frame.height, floor(launchVisibleFrame.height))
        )
        window.setFrame(MainWindowGeometry.centered(size: size,
                                                    in: launchVisibleFrame),
                        display: false)
    }

    // MARK: - 最小尺寸

    private func updateMinimumSize(for window: NSWindow) {
        let visibleFrame = MainWindowGeometry.visibleFrame(for: window)
        let content = MainWindowGeometry.minimumContentSize(forVisibleFrame: visibleFrame)
        let frameSize = MainWindowGeometry.minimumFrameSize(for: window,
                                                            visibleFrame: visibleFrame)
        window.contentMinSize = NSSize(width: content.width, height: content.height)
        // 仅在 AppKit 未同步时补写，避免显式 setter 重新换算并叠加标题栏高度。
        if window.minSize != NSSize(width: frameSize.width, height: frameSize.height) {
            window.minSize = NSSize(width: frameSize.width, height: frameSize.height)
        }
    }

    /// 仅同步窗口最小尺寸，不移动或缩放用户当前窗口。
    func syncMinimumSize(for window: NSWindow) {
        updateMinimumSize(for: window)
    }

    /// 首次恢复与跨屏切换时，把过小或越界的 frame 钳制回当前屏幕可见区域。
    func clampFrameToVisibleScreen(for window: NSWindow) {
        updateMinimumSize(for: window)
        let visibleFrame = MainWindowGeometry.visibleFrame(for: window)
        let minimum = MainWindowGeometry.minimumFrameSize(for: window,
                                                          visibleFrame: visibleFrame)
        let clamped = MainWindowGeometry.clampedToMinimumFrame(
            window.frame, minimumFrameSize: minimum, in: visibleFrame)
        if clamped != window.frame {
            window.setFrame(clamped, display: true)
        }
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
            guard let self, let window, window.screen != nil else { return }
            self.clampFrameToVisibleScreen(for: window)
            self.scheduleSave(window)
        })

        tokens.append(center.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main
        ) { [weak self, weak window] _ in
            guard let self, let window else { return }
            self.syncMinimumSize(for: window)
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
            self.resizeDelegates.removeValue(forKey: id)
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
        let item = DispatchWorkItem { [weak self, weak window] in
            guard let self, let window, window.isVisible else { return }
            self.defaults.set(NSStringFromRect(window.frame),
                              forKey: Self.frameDefaultsKey)
        }
        pendingSave = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    private func saveNow(_ window: NSWindow) {
        pendingSave?.cancel()
        pendingSave = nil
        guard window.isVisible, window.frame.width > 0, window.frame.height > 0 else { return }
        defaults.set(NSStringFromRect(window.frame), forKey: Self.frameDefaultsKey)
    }

    private func savedFrame() -> NSRect? {
        guard let raw = defaults.string(forKey: Self.frameDefaultsKey) else {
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
