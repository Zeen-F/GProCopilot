import AppKit
import Observation
import SwiftUI

/// 非激活顶部胶囊提示，展示控制结果并延时淡出。
@MainActor
final class TopCapsuleHUD {
    static let shared = TopCapsuleHUD()

    static let levelSize = NSSize(width: 236, height: 40)
    static let statusSize = NSSize(width: 220, height: 44)

    /// 顶部胶囊与菜单栏面板共用的纯几何定位计算。
    enum Layout {
        static let topInset: CGFloat = 8
        static let edgeInset: CGFloat = 12
        static let fallbackInset: CGFloat = 16

        static func screenIndex(containing point: CGPoint, frames: [CGRect]) -> Int? {
            frames.firstIndex { $0.contains(point) }
        }

        /// 跨屏投影状态栏图标：保持距宿主屏右边缘的距离，并贴齐目标屏顶部。
        static func projectedIconFrame(itemFrame: CGRect,
                                       hostScreenFrame: CGRect,
                                       targetScreenFrame: CGRect) -> CGRect? {
            guard itemFrame.width > 0, itemFrame.height > 0 else { return nil }
            let rightOffset = hostScreenFrame.maxX - itemFrame.maxX
            let x = targetScreenFrame.maxX - rightOffset - itemFrame.width
            let y = targetScreenFrame.maxY - itemFrame.height
            return CGRect(x: x, y: y, width: itemFrame.width, height: itemFrame.height)
        }

        static func origin(panelSize: CGSize, visibleFrame: CGRect, iconFrame: CGRect?) -> CGPoint {
            let y = visibleFrame.maxY - panelSize.height - topInset
            let leading = visibleFrame.minX + edgeInset
            let trailing = max(leading, visibleFrame.maxX - panelSize.width - edgeInset)
            let x: CGFloat
            if let iconFrame, iconFrame.width > 0 {
                let centered = iconFrame.midX - panelSize.width / 2
                x = min(max(centered, leading), trailing)
            } else {
                x = min(max(leading, visibleFrame.maxX - panelSize.width - fallbackInset), trailing)
            }
            return CGPoint(x: x.rounded(), y: y.rounded())
        }
    }

    /// 由 `StatusBarController` 注入：返回状态栏图标在目标屏的坐标，不可见时返回 nil。
    var statusItemFrameProvider: ((NSScreen) -> NSRect?)?

    private let content = TopCapsuleHUDContent()
    private var panel: NSPanel?
    private var hideTask: Task<Void, Never>?
    private var isFadingOut = false

    private let visibleDuration: Duration = .milliseconds(1800)
    private let fadeDuration: TimeInterval = 0.25

    private init() {}

    // MARK: - 展示入口

    func showLevel(symbol: String, title: String, fraction: Double, valueText: String) {
        content.style = .level
        content.update(symbol: symbol, title: title, value: valueText)
        content.fraction = min(max(fraction, 0), 1)
        present(size: Self.levelSize)
    }

    func showStatus(symbol: String = "circle.fill", title: String, value: String) {
        content.style = .status
        content.update(symbol: symbol, title: title, value: value)
        present(size: Self.statusSize)
    }

    // MARK: - 内部呈现

    private func present(size: NSSize) {
        let panel = ensurePanel()
        hideTask?.cancel()

        if panel.frame.size != size {
            panel.setContentSize(size)
            panel.contentView?.frame = NSRect(origin: .zero, size: size)
        }

        if isFadingOut || !panel.isVisible {
            isFadingOut = false
            NSAnimationContext.beginGrouping()
            NSAnimationContext.current.duration = 0
            panel.animator().alphaValue = 1
            NSAnimationContext.endGrouping()
        }

        reposition(panel)
        if !panel.isVisible {
            panel.orderFrontRegardless()
        }

        hideTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.visibleDuration)
            guard !Task.isCancelled else { return }
            self.fadeOut()
        }
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }

        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.levelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .statusBar
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.alphaValue = 0

        let host = NSHostingView(rootView: TopCapsuleHUDView(content: content))
        host.frame = NSRect(origin: .zero, size: Self.levelSize)
        host.autoresizingMask = [.width, .height]
        panel.contentView = host

        self.panel = panel
        return panel
    }

    private func reposition(_ panel: NSPanel) {
        let screens = NSScreen.screens
        let mouse = NSEvent.mouseLocation
        let screen = Layout.screenIndex(containing: mouse, frames: screens.map(\.frame))
            .map { screens[$0] } ?? NSScreen.main
        guard let screen else { return }
        panel.setFrameOrigin(
            Layout.origin(
                panelSize: panel.frame.size,
                visibleFrame: screen.visibleFrame,
                iconFrame: statusItemFrameProvider?(screen)
            )
        )
    }

    private func fadeOut() {
        guard let panel else { return }
        isFadingOut = true
        let fadeTask = hideTask
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = fadeDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.hideTask == fadeTask, self.isFadingOut else { return }
                self.isFadingOut = false
                panel.orderOut(nil)
            }
        }
    }
}

// MARK: - 内容状态与视图

@MainActor
@Observable
private final class TopCapsuleHUDContent {
    enum Style: Equatable {
        case level
        case status
    }

    var style: Style = .status
    var symbol: String = "display"
    var title: String = ""
    var fraction: Double = 0
    var value: String = ""

    func update(symbol: String, title: String, value: String) {
        if self.symbol != symbol { self.symbol = symbol }
        if self.title != title { self.title = title }
        if self.value != value { self.value = value }
    }
}

private struct TopCapsuleHUDView: View {
    let content: TopCapsuleHUDContent

    var body: some View {
        Group {
            switch content.style {
            case .level: levelBody
            case .status: statusBody
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: Capsule())
        .overlay {
            Capsule().stroke(.primary.opacity(0.10), lineWidth: 1)
        }
    }

    private var levelBody: some View {
        HStack(spacing: 10) {
            Image(systemName: content.symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 20)

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule().fill(.primary.opacity(0.12))
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: proxy.size.width * min(max(content.fraction, 0), 1))
                }
            }
            .frame(height: 5)
            .animation(.easeOut(duration: 0.12), value: content.fraction)

            Text(content.value)
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .frame(minWidth: 34, alignment: .trailing)
                .animation(nil, value: content.value)
        }
        .padding(.leading, 16)
        .padding(.trailing, 14)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(content.title)
        .accessibilityValue(content.value)
    }

    private var statusBody: some View {
        HStack(spacing: 9) {
            Image(systemName: content.symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 18)

            Text(content.title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 8)

            Text(content.value)
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(Capsule().fill(.primary.opacity(0.08)))
                .animation(nil, value: content.value)
        }
        .padding(.horizontal, 16)
    }
}
