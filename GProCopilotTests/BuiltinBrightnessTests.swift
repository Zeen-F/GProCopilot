#if canImport(Cocoa)
import XCTest
import CoreGraphics
@testable import GProCopilot

private var lastWrittenBrightness: Float = -1

private func fakeSetBrightness(_ displayID: CGDirectDisplayID, _ value: Float) -> Int32 {
    lastWrittenBrightness = value
    return 0
}

private var registeredBrightnessCallback: DisplayServicesBrightnessNotifyCB?
private var registeredBrightnessContext: UnsafeMutableRawPointer?
private var brightnessUnregisterCount = 0
private var notificationBrightnessReads = 0
private var registeredBrightnessDisplayID: CGDirectDisplayID = 0
private var unregisteredBrightnessDisplayID: CGDirectDisplayID = 0

private final class RampWriteRecorder: @unchecked Sendable {
    let lock = NSLock()
    private var writes: [(Float, Bool)] = []
    func append(_ value: Float) {
        lock.lock(); defer { lock.unlock() }
        writes.append((value, Thread.isMainThread))
    }
    var snapshot: [(Float, Bool)] {
        lock.lock(); defer { lock.unlock() }
        return writes
    }
}
private let rampWriteRecorder = RampWriteRecorder()
private let reachedRampEndpoint = DispatchSemaphore(value: 0)

final class BuiltinBrightnessTests: XCTestCase {
    @MainActor
    func testNotificationRequiresUnregisterAPI() {
        let reader = BuiltinBrightness(
            getBrightness: { _, out in out.pointee = 0.4; return 0 },
            registerNotification: { _, _, _ in 0 },
            displayID: 1, isAsleep: { _ in false })
        XCTAssertFalse(reader.startBrightnessObserver { _ in
            XCTFail("registration without a matching unregister API is unsafe")
        })
    }

    @MainActor
    func testNotificationPublishesAndStopsWithFollowPreference() async {
        brightnessUnregisterCount = 0
        let reader = BuiltinBrightness(
            getBrightness: { _, out in out.pointee = 0.4; return 0 },
            registerNotification: { _, context, callback in
                registeredBrightnessContext = context
                registeredBrightnessCallback = callback
                return 0
            },
            unregisterNotification: { _, _ in
                brightnessUnregisterCount += 1
                return 0
            }, displayID: 1, isAsleep: { _ in false })
        let suite = "BrightnessLifecycle.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            reader.stopBrightnessObserver()
            registeredBrightnessCallback = nil
            registeredBrightnessContext = nil
        }
        let session = RecordingMonitorSession()
        let coordinator = BrightnessSyncCoordinator(
            pipeline: ControlPipeline(session: session), session: session,
            builtinReader: reader, defaults: defaults)
        coordinator.start(displayNameProvider: { "MiMonitor" }, canControlProvider: { false },
                          isPresetBusyProvider: { false }, isHDRProvider: { false },
                          supportsBacklightRampProvider: { false })
        XCTAssertNil(registeredBrightnessContext, "disabled following must not register")
        coordinator.enabled = true
        XCTAssertNotNil(registeredBrightnessContext)
        registeredBrightnessCallback?(nil, registeredBrightnessContext)
        await Task.yield()
        XCTAssertEqual(coordinator.builtinBrightness ?? -1, 0.4, accuracy: 0.001)
        coordinator.enabled = false
        XCTAssertEqual(brightnessUnregisterCount, 1)
        XCTAssertFalse(defaults.bool(forKey: AppPreferenceKey.brightnessSyncEnabled))
    }

    @MainActor
    func testMediaKeyBuiltinRampUsesTargetAsNextBaseAndClampsMinimum() async throws {
        lastWrittenBrightness = 0.2
        let reader = BuiltinBrightness(
            getBrightness: { _, out in out.pointee = lastWrittenBrightness; return 0 },
            setBrightness: fakeSetBrightness,
            displayID: 99,
            isAsleep: { _ in false },
            activeDisplayProvider: { _ in true })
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
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(Double(lastWrittenBrightness), 0.55, accuracy: 0.002)
        XCTAssertFalse(reader.isRamping)

        XCTAssertTrue(coordinator.applyMediaKeyBuiltinBrightness(0.0))
        XCTAssertEqual(coordinator.builtinBrightness ?? -1, 0.01, accuracy: 0.001)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(Double(lastWrittenBrightness), 0.01, accuracy: 0.001)
    }

    @MainActor
    func testMediaKeyBuiltinRampTicksOnlyAfterCompletion() async throws {
        lastWrittenBrightness = 0.2
        let reader = BuiltinBrightness(
            getBrightness: { _, out in out.pointee = lastWrittenBrightness; return 0 },
            setBrightness: fakeSetBrightness,
            registerNotification: { _, _, _ in 0 },
            unregisterNotification: { _, _ in 0 },
            displayID: 99,
            isAsleep: { _ in false },
            activeDisplayProvider: { _ in true })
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
        try await Task.sleep(for: .milliseconds(250))
        let baseline = await session.writes.count

        XCTAssertTrue(coordinator.applyMediaKeyBuiltinBrightness(0.55))
        try await Task.sleep(for: .milliseconds(90))
        let beforeRampCompletion = await session.writes.count
        XCTAssertEqual(beforeRampCompletion, baseline,
                       "ramp 未完成前不得提前 tick 外接背光同步")

        try await Task.sleep(for: .milliseconds(400))
        let afterRampCompletion = await session.writes.count
        XCTAssertGreaterThan(afterRampCompletion, baseline,
                             "ramp 完成后应 tick 一次并驱动外接背光")
    }

    @MainActor
    func testUnregisterUsesOriginallyRegisteredDisplayAfterRefresh() {
        registeredBrightnessDisplayID = 0
        unregisteredBrightnessDisplayID = 0
        let reader = BuiltinBrightness(
            getBrightness: { _, out in out.pointee = 0.5; return 0 },
            registerNotification: { displayID, _, _ in
                registeredBrightnessDisplayID = displayID
                return 0
            },
            unregisterNotification: { displayID, _ in
                unregisteredBrightnessDisplayID = displayID
                return 0
            },
            displayID: 123_456_789,
            isAsleep: { _ in false },
            activeDisplayProvider: { _ in false })
        XCTAssertTrue(reader.startBrightnessObserver { _ in })
        XCTAssertEqual(registeredBrightnessDisplayID, 123_456_789)
        _ = reader.refreshDisplayIfNeeded()
        reader.stopBrightnessObserver()
        XCTAssertEqual(unregisteredBrightnessDisplayID, 123_456_789,
                       "注销必须使用注册时的 displayID")
    }

    @MainActor
    func testProductionRampWritesOffMainAndImmediateCancelsOldTarget() async throws {
        let offset = rampWriteRecorder.snapshot.count
        let reader = BuiltinBrightness(
            getBrightness: { _, out in out.pointee = 0.2; return 0 },
            setBrightness: { _, value in rampWriteRecorder.append(value); return 0 },
            displayID: 1, isAsleep: { _ in false })
        reader.ramp(to: 0.8, durationMs: 80)
        try await Task.sleep(for: .milliseconds(200))
        let writes = Array(rampWriteRecorder.snapshot.dropFirst(offset))
        XCTAssertFalse(writes.isEmpty)
        XCTAssertFalse(writes.contains { $0.1 }, "VSync must not perform hardware I/O on main")
        XCTAssertEqual(writes.last?.0 ?? -1, 0.8, accuracy: 0.001)
        XCTAssertFalse(reader.isRamping)
        reader.ramp(to: 0.9, durationMs: 120)
        try await Task.sleep(for: .milliseconds(25))
        XCTAssertTrue(reader.setImmediate(0.3))
        let afterImmediate = rampWriteRecorder.snapshot.count
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(rampWriteRecorder.snapshot.count, afterImmediate)
        XCTAssertFalse(reader.isRamping)
    }

    @MainActor
    func testRetargetAfterWorkerEndpointBeforeMainCompletionUsesActualValue() async throws {
        let reader = BuiltinBrightness(
            getBrightness: { _, out in out.pointee = 0.2; return 0 },
            setBrightness: { _, value in
                rampWriteRecorder.append(value)
                if abs(value - 0.8) < 0.00001 { reachedRampEndpoint.signal() }
                return 0
            }, displayID: .max, isAsleep: { _ in false })
        reader.setImmediate(0.2)
        reader.ramp(to: 0.8, durationMs: 40)
        // Deliberately hold MainActor: the background fallback reaches the
        // endpoint while its main-actor completion is still queued.
        XCTAssertEqual(reachedRampEndpoint.wait(timeout: .now() + 1), .success)
        let offset = rampWriteRecorder.snapshot.count
        reader.ramp(to: 0.7, durationMs: 100)
        try await Task.sleep(for: .milliseconds(30))
        let replacement = Array(rampWriteRecorder.snapshot.dropFirst(offset))
        XCTAssertFalse(replacement.isEmpty)
        XCTAssertGreaterThan(replacement.first?.0 ?? 0, 0.75,
                             "retarget must start at the completed 0.8, not cached 0.2")
        reader.cancelRamp()
    }

    @MainActor
    func testNotificationRegistrationFailureFallsBackWithoutUnregister() {
        brightnessUnregisterCount = 0
        let reader = BuiltinBrightness(
            getBrightness: { _, out in out.pointee = 0.6; return 0 },
            registerNotification: { _, _, _ in -1 },
            unregisterNotification: { _, _ in brightnessUnregisterCount += 1; return 0 },
            displayID: 1, isAsleep: { _ in false })
        XCTAssertFalse(reader.startBrightnessObserver { _ in XCTFail("failed registration callback") })
        XCTAssertEqual(reader.current() ?? -1, 0.6, accuracy: 0.001)
        reader.stopBrightnessObserver()
        XCTAssertEqual(brightnessUnregisterCount, 0)
    }

    @MainActor
    func testRealtimeFollowingUsesLowFrequencyFallbackAndIgnoresLateCallbacks() async throws {
        notificationBrightnessReads = 0
        let reader = BuiltinBrightness(
            getBrightness: { _, out in
                notificationBrightnessReads += 1
                out.pointee = 0.6
                return 0
            },
            registerNotification: { _, context, callback in
                registeredBrightnessContext = context
                registeredBrightnessCallback = callback
                return 0
            }, unregisterNotification: { _, _ in 0 },
            displayID: 1, isAsleep: { _ in false })
        let suite = "BrightnessEventDriven.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer {
            defaults.removePersistentDomain(forName: suite)
            registeredBrightnessCallback = nil
            registeredBrightnessContext = nil
        }
        defaults.set(true, forKey: AppPreferenceKey.brightnessSyncEnabled)
        let session = RecordingMonitorSession()
        await session.setConnected()
        let coordinator = BrightnessSyncCoordinator(
            pipeline: ControlPipeline(session: session), session: session,
            builtinReader: reader, defaults: defaults)
        coordinator.start(displayNameProvider: { "MiMonitor" }, canControlProvider: { true },
                          isPresetBusyProvider: { false }, isHDRProvider: { false },
                          supportsBacklightRampProvider: { true })
        let readsAfterStart = notificationBrightnessReads
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(notificationBrightnessReads, readsAfterStart,
                       "notification support must disable the old 10Hz brightness polling")
        registeredBrightnessCallback?(nil, registeredBrightnessContext)
        await Task.yield()
        XCTAssertGreaterThan(notificationBrightnessReads, readsAfterStart)
        coordinator.enabled = false
        let readsAfterStop = notificationBrightnessReads
        registeredBrightnessCallback?(nil, registeredBrightnessContext)
        await Task.yield()
        XCTAssertEqual(notificationBrightnessReads, readsAfterStop,
                       "a delayed callback after unregister must be ignored safely")
    }

    func testReadsBrightness() {
        let fn: DisplayServicesGetBrightnessFn = { _, out in out.pointee = 0.7; return 0 }
        let reader = BuiltinBrightness(getBrightness: fn, displayID: 1, isAsleep: { _ in false })
        XCTAssertEqual(reader.current() ?? -1, 0.7, accuracy: 0.001)
        XCTAssertTrue(reader.isDisplayAwake)
    }

    func testMissingAPIReportsUnavailable() {
        let reader = BuiltinBrightness(getBrightness: nil, displayID: 1, isAsleep: { _ in false })
        XCTAssertFalse(reader.isAvailable)
        XCTAssertNil(reader.current())
    }

    func testAsleepIsNotAwake() {
        let fn: DisplayServicesGetBrightnessFn = { _, out in out.pointee = 0.5; return 0 }
        let reader = BuiltinBrightness(getBrightness: fn, displayID: 1, isAsleep: { _ in true })
        XCTAssertFalse(reader.isDisplayAwake)
    }

    func testSetsBrightnessThroughDisplayServices() {
        lastWrittenBrightness = -1
        let get: DisplayServicesGetBrightnessFn = { _, out in out.pointee = 0.5; return 0 }
        let reader = BuiltinBrightness(getBrightness: get, setBrightness: fakeSetBrightness,
                                       displayID: 1, isAsleep: { _ in false })
        XCTAssertTrue(reader.set(0.42))
        XCTAssertEqual(lastWrittenBrightness, 0.42, accuracy: 0.001)
    }

    func testSetFailsWithoutAPI() {
        let get: DisplayServicesGetBrightnessFn = { _, out in out.pointee = 0.5; return 0 }
        let reader = BuiltinBrightness(getBrightness: get, setBrightness: nil,
                                       displayID: 1, isAsleep: { _ in false })
        XCTAssertFalse(reader.set(0.42))
    }

    func testReadersKeepBuiltinAliveAfterFactoryReturns() {
        weak var weakReader: BuiltinBrightness?
        var readers: BuiltinBrightnessReaders?
        do {
            let fn: DisplayServicesGetBrightnessFn = { _, out in out.pointee = 0.7; return 0 }
            let builtin = BuiltinBrightness(getBrightness: fn, displayID: 1,
                                            isAsleep: { _ in false })
            weakReader = builtin
            readers = BuiltinBrightnessReaders(builtin: builtin)
        }
        XCTAssertNotNil(weakReader)
        XCTAssertEqual(readers?.read() ?? -1, 0.7, accuracy: 0.001)
        XCTAssertTrue(readers?.isAwake() ?? false)
    }

    func testEaseOutQuadRampBoundariesAndMonotonicity() {
        XCTAssertEqual(EaseOutQuadRamp.interpolate(from: 0.2, to: 0.8, progress: 0.0), 0.2, accuracy: 0.0001)
        XCTAssertEqual(EaseOutQuadRamp.interpolate(from: 0.2, to: 0.8, progress: 1.0), 0.8, accuracy: 0.0001)
        XCTAssertEqual(EaseOutQuadRamp.interpolate(from: 0.2, to: 0.8, progress: 0.5), 0.65, accuracy: 0.0001)

        var previous = 0.2
        for step in 0...20 {
            let t = Double(step) / 20.0
            let value = EaseOutQuadRamp.interpolate(from: 0.2, to: 0.8, progress: t)
            XCTAssertGreaterThanOrEqual(value, previous - 0.00001)
            previous = value
        }
    }

    @MainActor
    func testBuiltinRampInterruptsSmoothlyFromCurrentValue() async {
        final class Clock: @unchecked Sendable {
            var nowNs: UInt64 = 0
        }
        let clock = Clock()
        var written: [Double] = []
        lastWrittenBrightness = 0.2

        let get: DisplayServicesGetBrightnessFn = { _, out in
            out.pointee = lastWrittenBrightness
            return 0
        }
        let reader = BuiltinBrightness(
            getBrightness: get,
            setBrightness: fakeSetBrightness,
            displayID: 1,
            isAsleep: { _ in false },
            nowNs: { clock.nowNs },
            sleepNs: { ns in
                clock.nowNs += ns
                await Task.yield()
            }
        )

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
        // 等第二次 ramp 收尾
        for _ in 0..<40 where reader.isRamping {
            await Task.yield()
        }
        XCTAssertFalse(reader.isRamping)
        XCTAssertEqual(Double(lastWrittenBrightness), 0.3, accuracy: 0.001)
    }
}
#endif
