import AppKit
import CoreGraphics
import Foundation
import QuartzCore

typealias DisplayServicesGetBrightnessFn =
    @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
typealias DisplayServicesSetBrightnessFn =
    @convention(c) (CGDirectDisplayID, Float) -> Int32
typealias DisplayServicesBrightnessNotifyCB =
    @convention(c) (UnsafeMutableRawPointer?, UnsafeMutableRawPointer?) -> Void
typealias DisplayServicesRegisterBrightnessFn =
    @convention(c) (CGDirectDisplayID, UnsafeMutableRawPointer?, DisplayServicesBrightnessNotifyCB) -> Int32
typealias DisplayServicesUnregisterBrightnessFn =
    @convention(c) (CGDirectDisplayID, UnsafeMutableRawPointer?) -> Int32

/// 二次缓出亮度插值，默认时长 260 ms，后台定时器兜底频率约 120 Hz。
enum EaseOutQuadRamp {
    static let frameIntervalNs: UInt64 = 8_333_333 // ~120 Hz 兜底步长
    static let defaultDurationMs: Int = 260

    static func easeOutQuad(_ t: Double) -> Double {
        let clamped = min(max(t, 0), 1)
        let inv = 1.0 - clamped
        return 1.0 - inv * inv
    }

    static func interpolate(from start: Double, to target: Double, progress t: Double) -> Double {
        start + (target - start) * easeOutQuad(t)
    }
}

private final class BrightnessObserverBox: @unchecked Sendable {
    weak var owner: BuiltinBrightness?
    let onChange: @MainActor (Double) -> Void

    init(owner: BuiltinBrightness, onChange: @escaping @MainActor (Double) -> Void) {
        self.owner = owner
        self.onChange = onChange
    }
}

private final class VSyncRampState: @unchecked Sendable {
    let lock = NSLock()
    var active = false
    var generation: UInt64 = 0
    var startValue: Double = 0
    var targetValue: Double = 0
    var lastWrittenValue: Double = 0
    var startNs: UInt64 = 0
    var durationNs: UInt64 = 0
    var onComplete: (@MainActor (Double) -> Void)?
}

/// Opaque registration IDs are never dereferenced. A delayed system callback after
/// unregistration therefore cannot access a released observer context.
private final class BrightnessObserverRegistry: @unchecked Sendable {
    static let shared = BrightnessObserverRegistry()
    private let lock = NSLock()
    private var nextID: UInt = 0
    private var observers: [UInt: BrightnessObserverBox] = [:]

    func insert(_ box: BrightnessObserverBox) -> UnsafeMutableRawPointer {
        lock.lock(); defer { lock.unlock() }
        nextID += 1
        observers[nextID] = box
        return UnsafeMutableRawPointer(bitPattern: nextID)!
    }

    func lookup(_ id: UInt) -> BrightnessObserverBox? {
        lock.lock(); defer { lock.unlock() }
        return observers[id]
    }

    func remove(_ token: UnsafeMutableRawPointer) {
        lock.lock(); defer { lock.unlock() }
        observers.removeValue(forKey: UInt(bitPattern: token))
    }
}

private func displayServicesBrightnessCallback(_ arg0: UnsafeMutableRawPointer?,
                                               _ arg1: UnsafeMutableRawPointer?) {
    // macOS 27.3 Beta 2 实测 observer 指针位于 arg1（arg0 为 nil）。
    guard let raw = arg1 ?? arg0 else { return }
    let id = UInt(bitPattern: raw)
    Task { @MainActor in
        guard let box = BrightnessObserverRegistry.shared.lookup(id),
              let owner = box.owner, let value = owner.current() else { return }
        box.onChange(value)
    }
}

private final class DisplayLinkTarget: NSObject {
    let onTick: () -> Void

    init(onTick: @escaping () -> Void) {
        self.onTick = onTick
        super.init()
    }

    @objc func handleTick(_ sender: CADisplayLink) {
        onTick()
    }
}

/// 读写内建屏亮度（0...1），提供 VSync 渐变与亮度变更通知。
final class BuiltinBrightness {
    private let getBrightness: DisplayServicesGetBrightnessFn?
    private let setBrightness: DisplayServicesSetBrightnessFn?
    private let registerNotification: DisplayServicesRegisterBrightnessFn?
    private let unregisterNotification: DisplayServicesUnregisterBrightnessFn?
    private let isAsleep: (CGDirectDisplayID) -> Bool
    private let nowNs: @Sendable () -> UInt64
    private let customSleepNs: (@Sendable (UInt64) async -> Void)?
    private let activeDisplayProvider: (CGDirectDisplayID) -> Bool
    private(set) var displayID: CGDirectDisplayID?

    private let vsyncState = VSyncRampState()
    private var displayLink: CADisplayLink?
    private var displayLinkTarget: DisplayLinkTarget?
    private var fallbackTimer: DispatchSourceTimer?
    private var observerToken: UnsafeMutableRawPointer?
    private var registeredDisplayID: CGDirectDisplayID?

    @MainActor private var rampTask: Task<Void, Never>?
    @MainActor private(set) var isRamping = false
    @MainActor private(set) var rampTarget: Double?
    @MainActor private var lastWrittenValue: Double?

    init(getBrightness: DisplayServicesGetBrightnessFn?,
         setBrightness: DisplayServicesSetBrightnessFn? = nil,
         registerNotification: DisplayServicesRegisterBrightnessFn? = nil,
         unregisterNotification: DisplayServicesUnregisterBrightnessFn? = nil,
         displayID: CGDirectDisplayID?,
         isAsleep: @escaping (CGDirectDisplayID) -> Bool,
         nowNs: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
         sleepNs: (@Sendable (UInt64) async -> Void)? = nil,
         activeDisplayProvider: ((CGDirectDisplayID) -> Bool)? = nil) {
        self.getBrightness = getBrightness
        self.setBrightness = setBrightness
        self.registerNotification = registerNotification
        self.unregisterNotification = unregisterNotification
        self.displayID = displayID
        self.isAsleep = isAsleep
        self.nowNs = nowNs
        self.customSleepNs = sleepNs
        self.activeDisplayProvider = activeDisplayProvider ?? { Self.isDisplayActive($0) }
    }

    convenience init() {
        self.init(getBrightness: Self.loadAPI(),
                  setBrightness: Self.loadSetAPI(),
                  registerNotification: Self.loadRegisterNotificationAPI(),
                  unregisterNotification: Self.loadUnregisterNotificationAPI(),
                  displayID: Self.findBuiltinDisplay(),
                  isAsleep: { CGDisplayIsAsleep($0) != 0 })
    }

    deinit {
        stopDisplayLink()
        stopBrightnessObserver()
    }

    var isAvailable: Bool { getBrightness != nil && displayID != nil }
    var isWritable: Bool { setBrightness != nil && displayID != nil }

    /// 合盖启动后开盖或活动显示器变化时重新探测内建屏，避免 displayID 长期为空。
    @discardableResult
    func refreshDisplayIfNeeded() -> Bool {
        if let displayID, activeDisplayProvider(displayID) {
            return true
        }
        displayID = Self.findBuiltinDisplay()
        return displayID != nil
    }

    private static func isDisplayActive(_ displayID: CGDirectDisplayID) -> Bool {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return false }
        return ids.prefix(Int(count)).contains(displayID)
    }

    func current() -> Double? {
        guard let getBrightness, let displayID else { return nil }
        var value: Float = 0
        guard getBrightness(displayID, &value) == 0 else { return nil }
        let double = Double(value)
        guard double.isFinite, (0...1).contains(double) else { return nil }
        return double
    }

    var isDisplayAwake: Bool {
        guard let displayID else { return false }
        return !isAsleep(displayID)
    }

    @discardableResult
    func set(_ value: Double) -> Bool {
        guard let setBrightness, let displayID else { return false }
        let clamped = min(max(value, 0), 1)
        return setBrightness(displayID, Float(clamped)) == 0
    }

    // MARK: - 实时亮度变更通知

    @discardableResult
    func startBrightnessObserver(_ onChange: @escaping @MainActor (Double) -> Void) -> Bool {
        stopBrightnessObserver()
        guard let registerNotification, unregisterNotification != nil, let displayID else { return false }
        let box = BrightnessObserverBox(owner: self, onChange: onChange)
        let ptr = BrightnessObserverRegistry.shared.insert(box)
        let rc = registerNotification(displayID, ptr, displayServicesBrightnessCallback)
        guard rc == 0 else {
            BrightnessObserverRegistry.shared.remove(ptr)
            return false
        }
        observerToken = ptr
        registeredDisplayID = displayID
        return true
    }

    func stopBrightnessObserver() {
        guard let ptr = observerToken else { return }
        observerToken = nil
        if let unregisterNotification, let registeredDisplayID {
            _ = unregisterNotification(registeredDisplayID, ptr)
        }
        registeredDisplayID = nil
        BrightnessObserverRegistry.shared.remove(ptr)
    }

    // MARK: - 渐变控制

    /// 立即取消进行中的渐变任务（含 VSync 与异步兜底）。
    @MainActor
    func cancelRamp() {
        rampTask?.cancel()
        rampTask = nil
        vsyncState.lock.lock()
        vsyncState.active = false
        vsyncState.generation &+= 1
        vsyncState.onComplete = nil
        vsyncState.lock.unlock()
        stopDisplayLink()
        isRamping = false
        rampTarget = nil
    }

    /// 连续拖动直写：先取消在途渐变，再瞬时写入并记录当前值。
    @MainActor
    @discardableResult
    func setImmediate(_ value: Double) -> Bool {
        cancelRamp()
        let clamped = min(max(value, 0), 1)
        let ok = set(clamped)
        if ok {
            lastWrittenValue = clamped
            vsyncState.lock.lock()
            vsyncState.lastWrittenValue = clamped
            vsyncState.lock.unlock()
        }
        return ok
    }

    /// 按二次缓出曲线渐变，新目标从当前已写入亮度续接。
    @MainActor
    @discardableResult
    func ramp(to target: Double,
              durationMs: Int = EaseOutQuadRamp.defaultDurationMs,
              onStep: ((Double) -> Void)? = nil,
              onComplete: ((Double) -> Void)? = nil) -> Task<Void, Never>? {
        guard setBrightness != nil, let displayID else { return nil }
        let clampedTarget = min(max(target, 0), 1)

        vsyncState.lock.lock()
        let currentVSyncVal = (displayLink != nil || fallbackTimer != nil)
            ? vsyncState.lastWrittenValue : nil
        vsyncState.lock.unlock()
        let start = currentVSyncVal ?? (isRamping ? lastWrittenValue : nil) ?? current() ?? lastWrittenValue ?? clampedTarget

        if durationMs <= 0 || abs(clampedTarget - start) < 0.0005 {
            cancelRamp()
            if set(clampedTarget) {
                lastWrittenValue = clampedTarget
                vsyncState.lock.lock()
                vsyncState.lastWrittenValue = clampedTarget
                vsyncState.lock.unlock()
            }
            onStep?(clampedTarget)
            onComplete?(clampedTarget)
            return nil
        }

        // NSScreen display link supplies VSync; hardware writes run on a serial worker.
        rampTask?.cancel()
        rampTask = nil
        if customSleepNs == nil, onStep == nil,
           startVSyncRamp(displayID: displayID, from: start, to: clampedTarget,
                          durationMs: durationMs, onComplete: onComplete) {
            isRamping = true
            rampTarget = clampedTarget
            return nil
        }

        // 自定义时钟或逐帧回调使用异步推进路径。
        rampTask?.cancel()
        rampTask = nil
        stopDisplayLink()

        isRamping = true
        rampTarget = clampedTarget
        let durationNs = UInt64(durationMs) * 1_000_000
        let nowProvider = self.nowNs
        let sleepProvider: @Sendable (UInt64) async -> Void = customSleepNs ?? {
            try? await Task.sleep(nanoseconds: $0)
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            let startNs = nowProvider()
            var frame: UInt64 = 0
            while !Task.isCancelled {
                let now = nowProvider()
                let elapsed = now >= startNs ? now - startNs : 0
                let progress = min(1.0, Double(elapsed) / Double(durationNs))
                let value = EaseOutQuadRamp.interpolate(from: start, to: clampedTarget, progress: progress)
                if self.set(value) {
                    self.lastWrittenValue = value
                }
                onStep?(value)
                if progress >= 1.0 {
                    break
                }
                frame += 1
                let nextNs = startNs + frame * EaseOutQuadRamp.frameIntervalNs
                let afterWrite = nowProvider()
                let delay = nextNs > afterWrite ? nextNs - afterWrite : EaseOutQuadRamp.frameIntervalNs
                await sleepProvider(delay)
            }
            guard !Task.isCancelled else { return }
            if self.lastWrittenValue != clampedTarget {
                if self.set(clampedTarget) {
                    self.lastWrittenValue = clampedTarget
                }
            }
            self.isRamping = false
            self.rampTarget = nil
            self.rampTask = nil
            onComplete?(clampedTarget)
        }
        rampTask = task
        return task
    }

    @MainActor
    private func startVSyncRamp(displayID: CGDirectDisplayID,
                                from start: Double,
                                to target: Double,
                                durationMs: Int,
                                onComplete: (@MainActor (Double) -> Void)?) -> Bool {
        vsyncState.lock.lock()
        // The worker may have advanced after ramp() sampled the value, including
        // reaching its endpoint before main-actor completion can be delivered.
        let actualStart = (displayLink != nil || fallbackTimer != nil)
            ? vsyncState.lastWrittenValue : start
        vsyncState.active = true
        vsyncState.generation &+= 1
        vsyncState.startValue = actualStart
        vsyncState.targetValue = target
        vsyncState.lastWrittenValue = actualStart
        vsyncState.startNs = nowNs()
        vsyncState.durationNs = UInt64(durationMs) * 1_000_000
        vsyncState.onComplete = onComplete
        vsyncState.lock.unlock()

        if displayLink != nil || fallbackTimer != nil {
            return true
        }

        let state = vsyncState
        let setFn = setBrightness
        let nowProvider = nowNs
        let finishOnMain: @Sendable (UInt64, Double, (@MainActor (Double) -> Void)?) -> Void = { [weak self] generation, targetVal, completion in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let isLatest = state.lock.withLock { state.generation == generation }
                guard isLatest else { return }
                self.lastWrittenValue = targetVal
                self.isRamping = false
                self.rampTarget = nil
                self.stopDisplayLink()
                completion?(targetVal)
            }
        }
        let step: @Sendable () -> Void = {
            state.lock.lock()
            guard state.active else {
                state.lock.unlock()
                return
            }
            let currentGen = state.generation
            let startVal = state.startValue
            let targetVal = state.targetValue
            let startNs = state.startNs
            let durationNs = max(state.durationNs, 1)
            // Keep the generation lock through I/O: cancellation waits for the
            // current write, so a stale frame cannot overwrite an immediate drag.
            let now = nowProvider()
            let elapsed = now >= startNs ? now - startNs : 0
            let progress = min(1.0, Double(elapsed) / Double(durationNs))
            let value = EaseOutQuadRamp.interpolate(from: startVal, to: targetVal, progress: progress)
            if let setFn, setFn(displayID, Float(value)) == 0 {
                state.lastWrittenValue = value
            }
            if progress >= 1.0 {
                state.active = false
                let completion = state.onComplete
                state.onComplete = nil
                state.lock.unlock()
                finishOnMain(currentGen, targetVal, completion)
            } else {
                state.lock.unlock()
            }
        }

        let worker = DispatchQueue(label: "gpro.brightness.ramp", qos: .userInteractive)
        if let screen = Self.screen(for: displayID) {
            let linkTarget = DisplayLinkTarget(onTick: { worker.async(execute: step) })
            let link = screen.displayLink(target: linkTarget, selector: #selector(DisplayLinkTarget.handleTick(_:)))
            link.add(to: .main, forMode: .common)
            displayLinkTarget = linkTarget
            displayLink = link
            return true
        }

        // 无匹配 NSScreen 时退回高优先级后台 120 Hz DispatchSourceTimer。
        let timer = DispatchSource.makeTimerSource(queue: worker)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(Int(EaseOutQuadRamp.frameIntervalNs)), leeway: .milliseconds(1))
        timer.setEventHandler(handler: step)
        timer.resume()
        fallbackTimer = timer
        return true
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        displayLinkTarget = nil
        fallbackTimer?.cancel()
        fallbackTimer = nil
    }

    @MainActor
    private static func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { screen in
            guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return false
            }
            return CGDirectDisplayID(num.uint32Value) == displayID
        }
    }

    static func loadAPI() -> DisplayServicesGetBrightnessFn? {
        guard let handle = dlopen(
            "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
            RTLD_NOW),
              let symbol = dlsym(handle, "DisplayServicesGetBrightness") else { return nil }
        return unsafeBitCast(symbol, to: DisplayServicesGetBrightnessFn.self)
    }

    static func loadSetAPI() -> DisplayServicesSetBrightnessFn? {
        guard let handle = dlopen(
            "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
            RTLD_NOW),
              let symbol = dlsym(handle, "DisplayServicesSetBrightness") else { return nil }
        return unsafeBitCast(symbol, to: DisplayServicesSetBrightnessFn.self)
    }

    static func loadRegisterNotificationAPI() -> DisplayServicesRegisterBrightnessFn? {
        guard let handle = dlopen(
            "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
            RTLD_NOW),
              let symbol = dlsym(handle, "DisplayServicesRegisterForBrightnessChangeNotifications") else { return nil }
        return unsafeBitCast(symbol, to: DisplayServicesRegisterBrightnessFn.self)
    }

    static func loadUnregisterNotificationAPI() -> DisplayServicesUnregisterBrightnessFn? {
        guard let handle = dlopen(
            "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices",
            RTLD_NOW),
              let symbol = dlsym(handle, "DisplayServicesUnregisterForBrightnessChangeNotifications") else { return nil }
        return unsafeBitCast(symbol, to: DisplayServicesUnregisterBrightnessFn.self)
    }

    private static func findBuiltinDisplay() -> CGDirectDisplayID? {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        guard count > 0 else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        return ids.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }
}

/// 同步循环通过这些闭包持有亮度读取器。
struct BuiltinBrightnessReaders {
    let read: () -> Double?
    let isAwake: () -> Bool

    init(builtin: BuiltinBrightness) {
        read = { builtin.current() }
        isAwake = { builtin.isDisplayAwake }
    }
}
