#if canImport(Cocoa)
import XCTest
import CoreGraphics
@testable import GProCopilot

/// 测试实例级亮度替身：通过 displayID 在 C 回调边界查表，避免文件级可变全局状态。
private final class BrightnessTestFixture: @unchecked Sendable {
    let displayID: CGDirectDisplayID
    private let lock = NSLock()

    private var currentBrightness: Float
    private var _writes: [(Float, Bool)] = []
    private var _readCount = 0
    private var _registerCallCount = 0
    private var _registerResult: Int32 = 0
    private var _unregisterCount = 0
    private var _registeredDisplayID: CGDirectDisplayID = 0
    private var _unregisteredDisplayID: CGDirectDisplayID = 0
    private var _callback: DisplayServicesBrightnessNotifyCB?
    private var _context: UnsafeMutableRawPointer?
    private var _endpointTarget: Float?

    let endpointReached = DispatchSemaphore(value: 0)

    init(displayID: CGDirectDisplayID, initialBrightness: Float) {
        self.displayID = displayID
        self.currentBrightness = initialBrightness
    }

    var brightness: Float {
        get { lock.lock(); defer { lock.unlock() }; return currentBrightness }
        set { lock.lock(); currentBrightness = newValue; lock.unlock() }
    }

    var writes: [(Float, Bool)] {
        lock.lock(); defer { lock.unlock() }; return _writes
    }

    var lastWritten: Float? {
        lock.lock(); defer { lock.unlock() }; return _writes.last?.0
    }

    var readCount: Int {
        lock.lock(); defer { lock.unlock() }; return _readCount
    }

    var registerCallCount: Int {
        lock.lock(); defer { lock.unlock() }; return _registerCallCount
    }

    var unregisterCount: Int {
        lock.lock(); defer { lock.unlock() }; return _unregisterCount
    }

    var registeredDisplayID: CGDirectDisplayID {
        lock.lock(); defer { lock.unlock() }; return _registeredDisplayID
    }

    var unregisteredDisplayID: CGDirectDisplayID {
        lock.lock(); defer { lock.unlock() }; return _unregisteredDisplayID
    }

    var registeredCallback: DisplayServicesBrightnessNotifyCB? {
        lock.lock(); defer { lock.unlock() }; return _callback
    }

    var registerResult: Int32 {
        get { lock.lock(); defer { lock.unlock() }; return _registerResult }
        set { lock.lock(); _registerResult = newValue; lock.unlock() }
    }

    var endpointTarget: Float? {
        get { lock.lock(); defer { lock.unlock() }; return _endpointTarget }
        set { lock.lock(); _endpointTarget = newValue; lock.unlock() }
    }

    func readBrightness(_ out: UnsafeMutablePointer<Float>) -> Int32 {
        lock.lock()
        _readCount += 1
        out.pointee = currentBrightness
        lock.unlock()
        return 0
    }

    func writeBrightness(_ value: Float) -> Int32 {
        lock.lock()
        currentBrightness = value
        _writes.append((value, Thread.isMainThread))
        let reached = _endpointTarget.map { abs(value - $0) < 0.00001 } ?? false
        lock.unlock()
        if reached { endpointReached.signal() }
        return 0
    }

    func registerNotification(context: UnsafeMutableRawPointer?,
                              callback: DisplayServicesBrightnessNotifyCB) -> Int32 {
        lock.lock()
        _registerCallCount += 1
        let result = _registerResult
        if result == 0 {
            _registeredDisplayID = displayID
            _context = context
            _callback = callback
        }
        lock.unlock()
        return result
    }

    func unregisterNotification(displayID: CGDirectDisplayID) -> Int32 {
        lock.lock()
        _unregisterCount += 1
        _unregisteredDisplayID = displayID
        _registeredDisplayID = 0
        lock.unlock()
        return 0
    }

    func invokeNotification() {
        lock.lock()
        let callback = _callback
        let context = _context
        lock.unlock()
        callback?(nil, context)
    }
}

private final class BrightnessTestRegistry: @unchecked Sendable {
    static let shared = BrightnessTestRegistry()
    private let lock = NSLock()
    private var nextDisplayID: CGDirectDisplayID = 0x7F00_0000
    private var fixtures: [CGDirectDisplayID: BrightnessTestFixture] = [:]

    func register(initialBrightness: Float) -> BrightnessTestFixture {
        lock.lock()
        nextDisplayID &+= 1
        let fixture = BrightnessTestFixture(displayID: nextDisplayID,
                                            initialBrightness: initialBrightness)
        fixtures[nextDisplayID] = fixture
        lock.unlock()
        return fixture
    }

    func unregister(_ fixture: BrightnessTestFixture) {
        lock.lock()
        fixtures.removeValue(forKey: fixture.displayID)
        lock.unlock()
    }

    private func fixture(for displayID: CGDirectDisplayID) -> BrightnessTestFixture? {
        lock.lock(); defer { lock.unlock() }
        return fixtures[displayID]
    }

    func readBrightness(_ displayID: CGDirectDisplayID,
                        _ out: UnsafeMutablePointer<Float>) -> Int32 {
        fixture(for: displayID)?.readBrightness(out) ?? 0
    }

    func writeBrightness(_ displayID: CGDirectDisplayID, _ value: Float) -> Int32 {
        fixture(for: displayID)?.writeBrightness(value) ?? 0
    }

    func registerNotification(_ displayID: CGDirectDisplayID,
                              _ context: UnsafeMutableRawPointer?,
                              _ callback: DisplayServicesBrightnessNotifyCB) -> Int32 {
        fixture(for: displayID)?.registerNotification(context: context, callback: callback) ?? -1
    }

    func unregisterNotification(_ displayID: CGDirectDisplayID,
                                _ context: UnsafeMutableRawPointer?) -> Int32 {
        fixture(for: displayID)?.unregisterNotification(displayID: displayID) ?? 0
    }
}

/// 可控 ramp 时钟：paused 时在 sleep 处挂起，由测试显式放行；非 paused 时立即推进。
private final class FakeRampClock: @unchecked Sendable {
    private let lock = NSLock()
    private var now: UInt64 = 0
    private var paused: Bool
    private var continuation: CheckedContinuation<Void, Never>?

    init(paused: Bool = false) {
        self.paused = paused
    }

    var nowNs: UInt64 {
        lock.lock(); defer { lock.unlock() }; return now
    }

    func setPaused(_ value: Bool) {
        let waiter = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            paused = value
            guard !value else { return nil }
            let waiter = continuation
            continuation = nil
            return waiter
        }
        waiter?.resume()
    }

    func sleep(_ nanoseconds: UInt64) async {
        let shouldSuspend = lock.withLock { () -> Bool in
            now &+= nanoseconds
            return paused
        }
        guard shouldSuspend else {
            await Task.yield()
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let shouldResumeImmediately = lock.withLock { () -> Bool in
                if paused {
                    self.continuation = continuation
                    return false
                }
                return true
            }
            if shouldResumeImmediately {
                continuation.resume()
            }
        }
    }
}

final class BuiltinBrightnessTests: XCTestCase {
    private var fixture: BrightnessTestFixture!

    override func setUp() {
        super.setUp()
        fixture = BrightnessTestRegistry.shared.register(initialBrightness: 0.5)
    }

    override func tearDown() {
        if let fixture {
            BrightnessTestRegistry.shared.unregister(fixture)
        }
        fixture = nil
        super.tearDown()
    }

    private func makeReader(hasGet: Bool = true,
                            hasSet: Bool = true,
                            hasRegister: Bool = false,
                            hasUnregister: Bool = false,
                            asleep: Bool = false,
                            active: Bool = true,
                            clock: FakeRampClock? = nil) -> BuiltinBrightness {
        let get: DisplayServicesGetBrightnessFn? = hasGet
            ? { id, out in BrightnessTestRegistry.shared.readBrightness(id, out) }
            : nil
        let set: DisplayServicesSetBrightnessFn? = hasSet
            ? { id, value in BrightnessTestRegistry.shared.writeBrightness(id, value) }
            : nil
        let register: DisplayServicesRegisterBrightnessFn? = hasRegister
            ? { id, context, callback in
                BrightnessTestRegistry.shared.registerNotification(id, context, callback)
            }
            : nil
        let unregister: DisplayServicesUnregisterBrightnessFn? = hasUnregister
            ? { id, context in
                BrightnessTestRegistry.shared.unregisterNotification(id, context)
            }
            : nil
        let nowProvider: @Sendable () -> UInt64
        let sleepProvider: (@Sendable (UInt64) async -> Void)?
        if let clock {
            nowProvider = { clock.nowNs }
            sleepProvider = { nanoseconds in await clock.sleep(nanoseconds) }
        } else {
            nowProvider = { DispatchTime.now().uptimeNanoseconds }
            sleepProvider = nil
        }
        return BuiltinBrightness(
            getBrightness: get,
            setBrightness: set,
            registerNotification: register,
            unregisterNotification: unregister,
            displayID: fixture.displayID,
            isAsleep: { _ in asleep },
            nowNs: nowProvider,
            sleepNs: sleepProvider,
            activeDisplayProvider: { _ in active })
    }

    @MainActor
    private func waitUntil(timeout: TimeInterval = 2,
                           file: StaticString = #filePath,
                           line: UInt = #line,
                           _ condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(2))
        }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    @MainActor
    func testNotificationRequiresUnregisterAPI() {
        let reader = makeReader(hasRegister: true, hasUnregister: false)
        XCTAssertFalse(reader.startBrightnessObserver { _ in
            XCTFail("registration without a matching unregister API is unsafe")
        })
        XCTAssertEqual(fixture.registerCallCount, 0)
    }

    @MainActor
    func testNotificationPublishesAndStopsWithFollowPreference() async {
        fixture.brightness = 0.4
        let reader = makeReader(hasRegister: true, hasUnregister: true)
        let suite = "BrightnessLifecycle.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            reader.stopBrightnessObserver()
        }
        let session = RecordingMonitorSession()
        let coordinator = BrightnessSyncCoordinator(
            pipeline: ControlPipeline(session: session), session: session,
            builtinReader: reader, defaults: defaults)
        coordinator.start(displayNameProvider: { "MiMonitor" }, canControlProvider: { false },
                          isPresetBusyProvider: { false }, isHDRProvider: { false },
                          supportsBacklightRampProvider: { false })
        XCTAssertNil(fixture.registeredCallback, "disabled following must not register")
        coordinator.enabled = true
        XCTAssertNotNil(fixture.registeredCallback)
        fixture.brightness = 0.75
        fixture.invokeNotification()
        await waitUntil {
            coordinator.builtinBrightness.map { abs($0 - 0.75) < 0.001 } ?? false
        }
        coordinator.enabled = false
        XCTAssertEqual(fixture.unregisterCount, 1)
        XCTAssertFalse(defaults.bool(forKey: AppPreferenceKey.brightnessSyncEnabled))
    }

    @MainActor
    func testMediaKeyBuiltinRampUsesTargetAsNextBaseAndClampsMinimum() async {
        fixture.brightness = 0.2
        let clock = FakeRampClock(paused: true)
        let reader = makeReader(clock: clock)
        let suite = "BrightnessMediaKey.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = RecordingMonitorSession()
        let coordinator = BrightnessSyncCoordinator(
            pipeline: ControlPipeline(session: session), session: session,
            builtinReader: reader, defaults: defaults)

        XCTAssertTrue(coordinator.applyMediaKeyBuiltinBrightness(0.55))
        XCTAssertEqual(coordinator.builtinBrightness ?? -1, 0.55, accuracy: 0.001)
        XCTAssertTrue(reader.isRamping)
        // 渐变中连按基准值应取上一次目标，而非硬件中间值。
        XCTAssertEqual(coordinator.currentBuiltinBrightness() ?? -1, 0.55, accuracy: 0.001)
        clock.setPaused(false)
        await waitUntil { !reader.isRamping }
        XCTAssertEqual(Double(fixture.lastWritten ?? -1), 0.55, accuracy: 0.002)

        XCTAssertTrue(coordinator.applyMediaKeyBuiltinBrightness(0.0))
        XCTAssertEqual(coordinator.builtinBrightness ?? -1, 0.01, accuracy: 0.001)
        await waitUntil { !reader.isRamping }
        XCTAssertEqual(Double(fixture.lastWritten ?? -1), 0.01, accuracy: 0.001)
    }

    @MainActor
    func testMediaKeyBuiltinRampTicksOnlyAfterCompletion() async throws {
        fixture.brightness = 0.2
        let clock = FakeRampClock(paused: true)
        let reader = makeReader(hasRegister: true, hasUnregister: true, clock: clock)
        let suite = "BrightnessMediaKeyTickOrder.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: AppPreferenceKey.brightnessSyncEnabled)
        defer { defaults.removePersistentDomain(forName: suite) }
        let session = RecordingMonitorSession()
        await session.setConnected()
        let coordinator = BrightnessSyncCoordinator(
            pipeline: ControlPipeline(session: session), session: session,
            builtinReader: reader, defaults: defaults)
        coordinator.start(displayNameProvider: { "MiMonitor" }, canControlProvider: { true },
                          isPresetBusyProvider: { false }, isHDRProvider: { false },
                          supportsBacklightRampProvider: { false })
        let deadline = Date().addingTimeInterval(1)
        var baselineWrites = await session.writes
        while baselineWrites.isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(2))
            baselineWrites = await session.writes
        }
        let baseline = baselineWrites.count
        XCTAssertGreaterThan(baseline, 0, "启动后应完成一次初始同步写入")

        XCTAssertTrue(coordinator.applyMediaKeyBuiltinBrightness(0.55))
        for _ in 0..<5 { await Task.yield() }
        let beforeRampCompletion = await session.writes.count
        XCTAssertEqual(beforeRampCompletion, baseline,
                       "ramp 未完成前不得提前 tick 外接背光同步")
        XCTAssertTrue(reader.isRamping)

        clock.setPaused(false)
        await waitUntil { !reader.isRamping }
        let completedDeadline = Date().addingTimeInterval(1)
        var afterRampCompletion = await session.writes.count
        while afterRampCompletion <= baseline, Date() < completedDeadline {
            try await Task.sleep(for: .milliseconds(2))
            afterRampCompletion = await session.writes.count
        }
        XCTAssertGreaterThan(afterRampCompletion, baseline,
                             "ramp 完成后应 tick 一次并驱动外接背光")
    }

    @MainActor
    func testUnregisterUsesOriginallyRegisteredDisplayAfterRefresh() {
        let reader = makeReader(hasRegister: true, hasUnregister: true, active: false)
        XCTAssertTrue(reader.startBrightnessObserver { _ in })
        XCTAssertEqual(fixture.registeredDisplayID, fixture.displayID)
        _ = reader.refreshDisplayIfNeeded()
        reader.stopBrightnessObserver()
        XCTAssertEqual(fixture.unregisteredDisplayID, fixture.displayID,
                       "注销必须使用注册时的 displayID")
    }

    @MainActor
    func testProductionRampWritesOffMainAndImmediateCancelsOldTarget() async throws {
        fixture.brightness = 0.2
        let reader = makeReader()
        reader.ramp(to: 0.8, durationMs: 40)
        await waitUntil { !reader.isRamping }
        let writes = fixture.writes
        XCTAssertFalse(writes.isEmpty)
        XCTAssertFalse(writes.contains { $0.1 }, "VSync must not perform hardware I/O on main")
        XCTAssertEqual(writes.last?.0 ?? -1, 0.8, accuracy: 0.001)
        XCTAssertFalse(reader.isRamping)
        reader.ramp(to: 0.9, durationMs: 80)
        XCTAssertTrue(reader.isRamping)
        XCTAssertTrue(reader.setImmediate(0.3))
        let afterImmediate = fixture.writes.count
        // 短于 80ms ramp 结束时间，确认旧 VSync 定时器不会继续写入。
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(fixture.writes.count, afterImmediate)
        XCTAssertFalse(reader.isRamping)
    }

    @MainActor
    func testRetargetAfterWorkerEndpointBeforeMainCompletionUsesActualValue() async throws {
        fixture.brightness = 0.2
        fixture.endpointTarget = 0.8
        let reader = makeReader()
        reader.setImmediate(0.2)
        reader.ramp(to: 0.8, durationMs: 40)
        // Deliberately hold MainActor: the background fallback reaches the
        // endpoint while its main-actor completion is still queued.
        XCTAssertEqual(fixture.endpointReached.wait(timeout: .now() + 0.5), .success)
        let offset = fixture.writes.count
        reader.ramp(to: 0.7, durationMs: 100)
        let deadline = Date().addingTimeInterval(1)
        var replacement: [(Float, Bool)] = []
        while replacement.isEmpty, Date() < deadline {
            try await Task.sleep(for: .milliseconds(2))
            replacement = Array(fixture.writes.dropFirst(offset))
        }
        XCTAssertFalse(replacement.isEmpty)
        XCTAssertGreaterThan(replacement.first?.0 ?? 0, 0.75,
                             "retarget must start at the completed 0.8, not cached 0.2")
        reader.cancelRamp()
    }

    @MainActor
    func testNotificationRegistrationFailureFallsBackWithoutUnregister() {
        fixture.brightness = 0.6
        fixture.registerResult = -1
        let reader = makeReader(hasRegister: true, hasUnregister: true)
        XCTAssertFalse(reader.startBrightnessObserver { _ in XCTFail("failed registration callback") })
        XCTAssertEqual(reader.current() ?? -1, 0.6, accuracy: 0.001)
        reader.stopBrightnessObserver()
        XCTAssertEqual(fixture.unregisterCount, 0)
    }

    @MainActor
    func testRealtimeFollowingUsesLowFrequencyFallbackAndIgnoresLateCallbacks() async throws {
        fixture.brightness = 0.6
        let reader = makeReader(hasRegister: true, hasUnregister: true)
        let suite = "BrightnessEventDriven.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: AppPreferenceKey.brightnessSyncEnabled)
        let session = RecordingMonitorSession()
        await session.setConnected()
        let coordinator = BrightnessSyncCoordinator(
            pipeline: ControlPipeline(session: session), session: session,
            builtinReader: reader, defaults: defaults)
        coordinator.start(displayNameProvider: { "MiMonitor" }, canControlProvider: { true },
                          isPresetBusyProvider: { false }, isHDRProvider: { false },
                          supportsBacklightRampProvider: { true })
        let readsAfterStart = fixture.readCount
        // 旧实现按 10Hz 轮询；观察窗口需覆盖一个旧轮询周期。
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(fixture.readCount, readsAfterStart,
                       "notification support must disable the old 10Hz brightness polling")
        fixture.invokeNotification()
        await waitUntil { fixture.readCount > readsAfterStart }
        coordinator.enabled = false
        let readsAfterStop = fixture.readCount
        fixture.invokeNotification()
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(fixture.readCount, readsAfterStop,
                       "a delayed callback after unregister must be ignored safely")
    }

    func testReadsBrightness() {
        fixture.brightness = 0.7
        let reader = makeReader()
        XCTAssertEqual(reader.current() ?? -1, 0.7, accuracy: 0.001)
        XCTAssertTrue(reader.isDisplayAwake)
    }

    func testMissingAPIReportsUnavailable() {
        let reader = BuiltinBrightness(getBrightness: nil, displayID: fixture.displayID,
                                       isAsleep: { _ in false })
        XCTAssertFalse(reader.isAvailable)
        XCTAssertNil(reader.current())
    }

    func testAsleepIsNotAwake() {
        let reader = makeReader(asleep: true)
        XCTAssertFalse(reader.isDisplayAwake)
    }

    func testSetsBrightnessThroughDisplayServices() {
        fixture.brightness = 0.5
        let reader = makeReader()
        XCTAssertTrue(reader.set(0.42))
        XCTAssertEqual(fixture.lastWritten ?? -1, 0.42, accuracy: 0.001)
    }

    func testSetFailsWithoutAPI() {
        let reader = makeReader(hasSet: false)
        XCTAssertFalse(reader.set(0.42))
    }

    func testReadersKeepBuiltinAliveAfterFactoryReturns() {
        fixture.brightness = 0.7
        weak var weakReader: BuiltinBrightness?
        var readers: BuiltinBrightnessReaders?
        do {
            let builtin = makeReader()
            weakReader = builtin
            readers = BuiltinBrightnessReaders(builtin: builtin)
        }
        XCTAssertNotNil(weakReader)
        XCTAssertEqual(readers?.read() ?? -1, 0.7, accuracy: 0.001)
        XCTAssertTrue(readers?.isAwake() ?? false)
    }

    @MainActor
    func testBuiltinRampInterruptsSmoothlyFromCurrentValue() async {
        fixture.brightness = 0.2
        let clock = FakeRampClock()
        var written: [Double] = []
        let reader = makeReader(clock: clock)

        var interrupted = false
        let firstTask = reader.ramp(to: 0.8, durationMs: 200, onStep: { value in
            written.append(value)
            if !interrupted && written.count == 3 {
                interrupted = true
                let midValue = value
                // 中途反向新目标：应从当前中间值起步，不回跳到 0.2 或 0.8
                let secondTask = reader.ramp(to: 0.3, durationMs: 200, onStep: { v in
                    written.append(v)
                })
                XCTAssertNotNil(secondTask)
                XCTAssertEqual(reader.rampTarget ?? -1, 0.3, accuracy: 0.0001)
                XCTAssertGreaterThan(midValue, 0.2)
                XCTAssertLessThan(midValue, 0.8)
            }
        })
        await firstTask?.value
        await waitUntil { !reader.isRamping }
        XCTAssertFalse(reader.isRamping)
        XCTAssertEqual(Double(fixture.lastWritten ?? -1), 0.3, accuracy: 0.001)
    }
}
#endif
