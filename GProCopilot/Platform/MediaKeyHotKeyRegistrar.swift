import AppKit
import Carbon.HIToolbox
import Foundation

/// 媒体键专用扩展功能键候选：HID Keyboard Page Usage 与 Carbon 虚拟键码一一对应。
struct MediaKeyFunctionKey: Equatable, Hashable {
    let name: String
    let carbonKeyCode: UInt32
    let hidUsage: UInt64

    static let f13 = MediaKeyFunctionKey(
        name: "F13", carbonKeyCode: UInt32(kVK_F13), hidUsage: 0x70000_0068)
    static let f14 = MediaKeyFunctionKey(
        name: "F14", carbonKeyCode: UInt32(kVK_F14), hidUsage: 0x70000_0069)
    static let f15 = MediaKeyFunctionKey(
        name: "F15", carbonKeyCode: UInt32(kVK_F15), hidUsage: 0x70000_006A)
    static let f16 = MediaKeyFunctionKey(
        name: "F16", carbonKeyCode: UInt32(kVK_F16), hidUsage: 0x70000_006B)
    static let f17 = MediaKeyFunctionKey(
        name: "F17", carbonKeyCode: UInt32(kVK_F17), hidUsage: 0x70000_006C)
    static let f18 = MediaKeyFunctionKey(
        name: "F18", carbonKeyCode: UInt32(kVK_F18), hidUsage: 0x70000_006D)
    static let f19 = MediaKeyFunctionKey(
        name: "F19", carbonKeyCode: UInt32(kVK_F19), hidUsage: 0x70000_006E)
    static let f20 = MediaKeyFunctionKey(
        name: "F20", carbonKeyCode: UInt32(kVK_F20), hidUsage: 0x70000_006F)

    /// 动态挑选顺序：优先 F16–F18 等较少被占用的扩展功能键。
    /// F14/F15 不参与挑选：真机实测 macOS 会将其解释为系统亮度调节，映射后会额外触发亮度变化。
    static let probeOrder: [MediaKeyFunctionKey] = [f16, f17, f18, f19, f13, f20]
}

/// Carbon 热键注册与事件处理传输层抽象（用于单元测试注入假实现）。
protocol MediaKeyHotKeyTransport: AnyObject {
    /// `isPressed == true` 为 `kEventHotKeyPressed`，否则为 `kEventHotKeyReleased`。
    /// 返回 `true` 表示本注册器命中并处理了该热键事件。
    func installHandler(_ handler: @escaping (_ hotKeyID: UInt32, _ isPressed: Bool) -> Bool) -> Bool
    func register(id: UInt32, keyCode: UInt32, modifiers: UInt32) -> Bool
    func unregister(id: UInt32)
    func uninstallHandler()
}

/// Carbon 热键事件分发：只有签名和注册表都命中时才消费事件，否则交还事件链。
enum CarbonHotKeyEventRouting {
    static func disposition(hotKeyID: EventHotKeyID,
                            expectedSignature: OSType,
                            handle: () -> Bool) -> OSStatus {
        guard hotKeyID.signature == expectedSignature, handle() else {
            return OSStatus(eventNotHandledErr)
        }
        return noErr
    }
}

extension MediaKeyKind {
    /// 连续调节类媒体键允许长按连发；静音键严禁连发，避免反复切换抖动。
    var supportsRepeatFallback: Bool {
        switch self {
        case .brightnessUp, .brightnessDown, .volumeUp, .volumeDown:
            return true
        case .mute:
            return false
        }
    }
}

/// 连发定时器令牌与调度抽象（单元测试可注入假时钟/假调度器）。
protocol MediaKeyRepeatTimerToken: AnyObject {
    func cancel()
}

protocol MediaKeyRepeatScheduling: AnyObject {
    func schedule(after delay: TimeInterval, handler: @escaping () -> Void) -> MediaKeyRepeatTimerToken
}

/// 基于主 RunLoop 的真实连发调度器。
final class RunLoopMediaKeyRepeatScheduler: MediaKeyRepeatScheduling {
    func schedule(after delay: TimeInterval, handler: @escaping () -> Void) -> MediaKeyRepeatTimerToken {
        let timer = Timer(timeInterval: max(delay, 0), repeats: false) { _ in handler() }
        RunLoop.main.add(timer, forMode: .common)
        return RunLoopMediaKeyRepeatTimerToken(timer: timer)
    }
}

private final class RunLoopMediaKeyRepeatTimerToken: MediaKeyRepeatTimerToken {
    private var timer: Timer?

    init(timer: Timer) {
        self.timer = timer
    }

    func cancel() {
        timer?.invalidate()
        timer = nil
    }

    deinit {
        timer?.invalidate()
    }
}

/// 独立的媒体键 Carbon 热键注册器：与用户自定义快捷键 `GlobalShortcutRegistrar` 完全隔离。
final class MediaKeyHotKeyRegistrar {
    struct RepeatFallback: Equatable {
        static let defaultInitialDelay: TimeInterval = 0.35
        static let defaultInterval: TimeInterval = 0.085
        static let defaultMaximumHoldDuration: TimeInterval = 10.0
        static let initialDelayRange: ClosedRange<TimeInterval> = 0.25...0.60
        static let intervalRange: ClosedRange<TimeInterval> = 0.06...0.15

        var initialDelay: TimeInterval
        var interval: TimeInterval
        var maximumHoldDuration: TimeInterval

        init(initialDelay: TimeInterval,
             interval: TimeInterval,
             maximumHoldDuration: TimeInterval = defaultMaximumHoldDuration) {
            self.initialDelay = initialDelay
            self.interval = interval
            self.maximumHoldDuration = maximumHoldDuration
        }

        /// 将任意输入钳制到安全范围；nil 使用默认值。
        static func clamped(initialDelay: TimeInterval?,
                            interval: TimeInterval?,
                            maximumHoldDuration: TimeInterval = defaultMaximumHoldDuration)
            -> RepeatFallback {
            let rawInitial = initialDelay ?? defaultInitialDelay
            let rawInterval = interval ?? defaultInterval
            return RepeatFallback(
                initialDelay: min(max(rawInitial, initialDelayRange.lowerBound),
                                  initialDelayRange.upperBound),
                interval: min(max(rawInterval, intervalRange.lowerBound),
                              intervalRange.upperBound),
                maximumHoldDuration: max(maximumHoldDuration, 0.1))
        }

        /// 优先读取系统键盘重复设置并钳制。
        static func systemDefault() -> RepeatFallback {
            clamped(initialDelay: NSEvent.keyRepeatDelay, interval: NSEvent.keyRepeatInterval)
        }
    }

    private static let kindOrder: [MediaKeyKind] = [
        .brightnessUp, .brightnessDown, .volumeUp, .volumeDown, .mute,
    ]

    private struct ActiveBinding {
        let candidate: MediaKeyFunctionKey
        let id: UInt32
    }

    private let transport: MediaKeyHotKeyTransport
    private let log: (LogLevel, String) -> Void
    private let now: () -> TimeInterval
    private let repeatScheduler: MediaKeyRepeatScheduling

    private var active: [MediaKeyKind: ActiveBinding] = [:]
    private var idToKind: [UInt32: MediaKeyKind] = [:]
    private var nextID: UInt32 = 1
    private var isHandlerInstalled = false
    private var pressedKinds: Set<MediaKeyKind> = []
    private var repeatTimerToken: MediaKeyRepeatTimerToken?
    private var activeRepeatKind: MediaKeyKind?
    private var repeatStartedAt: TimeInterval?

    var onTrigger: ((MediaKeyKind) -> Void)?
    /// 连续调节键的长按连发配置；静音键不会使用该配置。
    var repeatFallback: RepeatFallback?

    init(transport: MediaKeyHotKeyTransport = CarbonMediaKeyHotKeyTransport(),
         log: @escaping (LogLevel, String) -> Void = { _, _ in },
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         repeatFallback: RepeatFallback? = .systemDefault(),
         repeatScheduler: MediaKeyRepeatScheduling = RunLoopMediaKeyRepeatScheduler()) {
        self.transport = transport
        self.log = log
        self.now = now
        self.repeatFallback = repeatFallback
        self.repeatScheduler = repeatScheduler
    }

    deinit {
        unregisterAll()
        transport.uninstallHandler()
    }

    private(set) var assignments: [MediaKeyKind: MediaKeyFunctionKey] = [:]

    /// 按当前需要接管的媒体键集合注册/保留热键，并避让已占用的目标 Usage 与注册失败键位。
    ///
    /// - Parameter preferredCandidates: 用户已有映射所指向的目标功能键，优先沿用且视作本应用预留，
    ///   即使该目标的 Usage 已出现在 `occupiedUsages` 中（由调用方确认其来源是本应用管理的媒体键源）。
    @discardableResult
    func configure(kinds: Set<MediaKeyKind>,
                   occupiedUsages: Set<UInt64>,
                   preferredCandidates: [MediaKeyKind: MediaKeyFunctionKey] = [:])
        -> [MediaKeyKind: MediaKeyFunctionKey] {
        if kinds.isEmpty {
            unregisterAll()
            return [:]
        }
        cancelRepeatIfKindNotIn(kinds)
        guard ensureHandlerInstalled() else { return [:] }

        let orderedKinds = Self.kindOrder.filter { kinds.contains($0) }
        let preferred = preferredCandidates.filter { kinds.contains($0.key) }

        // 先释放不再需要、与用户沿用目标不一致、或目标 Key 已被外部映射占用的旧注册。
        for (kind, binding) in active {
            let stillNeeded = kinds.contains(kind)
            let preferredKey = preferred[kind]
            let mismatchesPreferred = preferredKey.map { $0 != binding.candidate } ?? false
            let usageBlocked = occupiedUsages.contains(binding.candidate.hidUsage)
                && preferredKey?.hidUsage != binding.candidate.hidUsage
            if !stillNeeded || usageBlocked || mismatchesPreferred {
                if activeRepeatKind == kind {
                    stopRepeatTimer()
                }
                transport.unregister(id: binding.id)
                active.removeValue(forKey: kind)
                idToKind.removeValue(forKey: binding.id)
                pressedKinds.remove(kind)
            }
        }

        var reservedUsages = Set(active.values.map(\.candidate.hidUsage))
        var effectivePreferred: [MediaKeyKind: MediaKeyFunctionKey] = [:]
        for kind in orderedKinds where active[kind] == nil {
            guard let candidate = preferred[kind] else { continue }
            guard !reservedUsages.contains(candidate.hidUsage) else { continue }
            effectivePreferred[kind] = candidate
            reservedUsages.insert(candidate.hidUsage)
        }

        var failedUsages: Set<UInt64> = []
        for kind in orderedKinds where active[kind] == nil {
            var assigned: MediaKeyFunctionKey?
            if let preferredCandidate = effectivePreferred[kind] {
                let id = allocateID()
                if transport.register(id: id, keyCode: preferredCandidate.carbonKeyCode, modifiers: 0) {
                    active[kind] = ActiveBinding(candidate: preferredCandidate, id: id)
                    idToKind[id] = kind
                    assigned = preferredCandidate
                } else {
                    reservedUsages.remove(preferredCandidate.hidUsage)
                    failedUsages.insert(preferredCandidate.hidUsage)
                    log(.info, "媒体热键沿用目标 \(preferredCandidate.name) 注册失败（可能被其他应用占用），尝试其他候选")
                }
            }
            if assigned == nil {
                for candidate in MediaKeyFunctionKey.probeOrder {
                    if occupiedUsages.contains(candidate.hidUsage) { continue }
                    if reservedUsages.contains(candidate.hidUsage) { continue }
                    if failedUsages.contains(candidate.hidUsage) { continue }
                    let id = allocateID()
                    if transport.register(id: id, keyCode: candidate.carbonKeyCode, modifiers: 0) {
                        active[kind] = ActiveBinding(candidate: candidate, id: id)
                        idToKind[id] = kind
                        reservedUsages.insert(candidate.hidUsage)
                        assigned = candidate
                        break
                    }
                    failedUsages.insert(candidate.hidUsage)
                    log(.info, "媒体热键候选 \(candidate.name) 注册失败（可能被其他应用占用），尝试下一个")
                }
            }
            if assigned == nil {
                log(.warn, "媒体键 \(kind) 没有空闲的扩展功能键可用，跳过接管")
            }
        }

        assignments = active.mapValues(\.candidate)
        return assignments
    }

    /// 回滚到指定分配（用于映射写入失败时恢复上一组可用热键）。
    @discardableResult
    func restore(assignments desired: [MediaKeyKind: MediaKeyFunctionKey]) -> Bool {
        unregisterAll()
        guard !desired.isEmpty else { return true }
        guard ensureHandlerInstalled() else { return false }
        var allRegistered = true
        for kind in Self.kindOrder where desired[kind] != nil {
            guard let candidate = desired[kind] else { continue }
            let id = allocateID()
            if transport.register(id: id, keyCode: candidate.carbonKeyCode, modifiers: 0) {
                active[kind] = ActiveBinding(candidate: candidate, id: id)
                idToKind[id] = kind
            } else {
                allRegistered = false
            }
        }
        assignments = active.mapValues(\.candidate)
        return allRegistered
    }

    /// 捕获计划更新后，正在连发的按键不再属于计划时立即停止定时器并清理按下状态。
    func cancelRepeatIfKindNotIn(_ kinds: Set<MediaKeyKind>) {
        let removed = pressedKinds.subtracting(kinds)
        for kind in removed {
            pressedKinds.remove(kind)
        }
        guard let activeRepeatKind, !kinds.contains(activeRepeatKind) else { return }
        stopRepeatTimer()
    }

    func unregisterAll() {
        stopRepeatTimer()
        for binding in active.values {
            transport.unregister(id: binding.id)
        }
        active.removeAll()
        idToKind.removeAll()
        assignments = [:]
        pressedKinds.removeAll()
    }

    // MARK: - 事件分发

    private func ensureHandlerInstalled() -> Bool {
        if isHandlerInstalled { return true }
        let installed = transport.installHandler { [weak self] id, isPressed in
            self?.handleHotKeyEvent(id: id, isPressed: isPressed) ?? false
        }
        guard installed else {
            log(.error, "安装媒体键 Carbon 事件处理器失败")
            return false
        }
        isHandlerInstalled = true
        return true
    }

    private func allocateID() -> UInt32 {
        let id = nextID
        nextID &+= 1
        if nextID == 0 { nextID = 1 }
        return id
    }

    private func handleHotKeyEvent(id: UInt32, isPressed: Bool) -> Bool {
        guard let kind = idToKind[id], let binding = active[kind] else { return false }
        let timestamp = String(format: "%.3f", now())
        if isPressed {
            if pressedKinds.contains(kind) {
                // 部分系统版本/外接键盘按住期间会重复发送 Pressed：忽略，避免双倍触发。
                log(.info, "媒体热键重复 Pressed 已忽略 kind=\(kind) key=\(binding.candidate.name) t=\(timestamp)")
                return true
            }
            // 切换新键时先停掉旧键的连发定时器。
            stopRepeatTimer()
            pressedKinds.insert(kind)
            log(.info, "媒体热键按下 kind=\(kind) key=\(binding.candidate.name) t=\(timestamp)")
            onTrigger?(kind)
            if kind.supportsRepeatFallback {
                startRepeatFallbackIfNeeded(for: kind)
            }
        } else {
            let wasPressed = pressedKinds.remove(kind) != nil
            if activeRepeatKind == kind {
                stopRepeatTimer()
            }
            if wasPressed {
                log(.info, "媒体热键松开 kind=\(kind) key=\(binding.candidate.name) t=\(timestamp)")
            }
        }
        return true
    }

    private func startRepeatFallbackIfNeeded(for kind: MediaKeyKind) {
        guard let fallback = repeatFallback else { return }
        stopRepeatTimer()
        activeRepeatKind = kind
        repeatStartedAt = now()
        scheduleRepeatTick(for: kind,
                           delay: fallback.initialDelay,
                           maximumHoldDuration: fallback.maximumHoldDuration)
    }

    private func scheduleRepeatTick(for kind: MediaKeyKind,
                                    delay: TimeInterval,
                                    maximumHoldDuration: TimeInterval) {
        repeatTimerToken = repeatScheduler.schedule(after: delay) { [weak self] in
            self?.handleRepeatTick(kind: kind, maximumHoldDuration: maximumHoldDuration)
        }
    }

    private func handleRepeatTick(kind: MediaKeyKind, maximumHoldDuration: TimeInterval) {
        repeatTimerToken?.cancel()
        repeatTimerToken = nil
        guard activeRepeatKind == kind, pressedKinds.contains(kind) else { return }
        let startedAt = repeatStartedAt ?? now()
        if now() - startedAt >= maximumHoldDuration - 0.000_001 {
            log(.warn, "媒体热键 \(kind) 连发超过上限 \(String(format: "%.2f", maximumHoldDuration))s，强制停止定时器以防卡键")
            stopRepeatTimer()
            return
        }
        onTrigger?(kind)
        guard activeRepeatKind == kind, let fallback = repeatFallback else { return }
        scheduleRepeatTick(for: kind,
                           delay: fallback.interval,
                           maximumHoldDuration: fallback.maximumHoldDuration)
    }

    private func stopRepeatTimer() {
        repeatTimerToken?.cancel()
        repeatTimerToken = nil
        activeRepeatKind = nil
        repeatStartedAt = nil
    }
}

/// 真实 Carbon 热键实现：独立签名 `'GPMK'`，同时监听 Pressed 与 Released。
final class CarbonMediaKeyHotKeyTransport: MediaKeyHotKeyTransport {
    static let signature: OSType = 0x4750_4D4B // 'GPMK'

    private var eventHandler: EventHandlerRef?
    private var handler: ((UInt32, Bool) -> Bool)?
    private var refs: [UInt32: EventHotKeyRef] = [:]

    deinit {
        uninstallHandler()
        for (_, ref) in refs { UnregisterEventHotKey(ref) }
    }

    func installHandler(_ handler: @escaping (UInt32, Bool) -> Bool) -> Bool {
        if eventHandler != nil {
            self.handler = handler
            return true
        }
        self.handler = handler
        var specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                          eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                          eventKind: UInt32(kEventHotKeyReleased)),
        ]
        let userData = Unmanaged.passUnretained(self).toOpaque()
        var handlerRef: EventHandlerRef?
        let status = specs.withUnsafeMutableBufferPointer { buffer -> OSStatus in
            InstallEventHandler(
                GetApplicationEventTarget(),
                { _, event, userData -> OSStatus in
                    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                    var hotKeyID = EventHotKeyID()
                    let err = GetEventParameter(
                        event,
                        EventParamName(kEventParamDirectObject),
                        EventParamType(typeEventHotKeyID),
                        nil,
                        MemoryLayout<EventHotKeyID>.size,
                        nil,
                        &hotKeyID)
                    guard err == noErr else { return OSStatus(eventNotHandledErr) }
                    let transport = Unmanaged<CarbonMediaKeyHotKeyTransport>
                        .fromOpaque(userData).takeUnretainedValue()
                    let isPressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
                    return CarbonHotKeyEventRouting.disposition(
                        hotKeyID: hotKeyID,
                        expectedSignature: CarbonMediaKeyHotKeyTransport.signature
                    ) {
                        guard let handler = transport.handler else { return false }
                        return handler(hotKeyID.id, isPressed)
                    }
                },
                buffer.count,
                buffer.baseAddress,
                userData,
                &handlerRef)
        }
        guard status == noErr else {
            self.handler = nil
            return false
        }
        eventHandler = handlerRef
        return true
    }

    func register(id: UInt32, keyCode: UInt32, modifiers: UInt32) -> Bool {
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &ref)
        guard status == noErr, let ref else { return false }
        refs[id] = ref
        return true
    }

    func unregister(id: UInt32) {
        guard let ref = refs.removeValue(forKey: id) else { return }
        UnregisterEventHotKey(ref)
    }

    func uninstallHandler() {
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
        handler = nil
    }
}
