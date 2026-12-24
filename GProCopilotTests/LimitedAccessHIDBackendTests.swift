import Carbon.HIToolbox
import XCTest
@testable import GProCopilot

final class LimitedAccessHIDBackendTests: XCTestCase {
    private let capsLockToEscape = HIDKeyMappingEntry(src: 0x700000039, dst: 0x700000029)

    private func defaults() -> UserDefaults {
        let name = "LimitedAccessBackendTests.\(UUID())"
        let value = UserDefaults(suiteName: name)!
        addTeardownBlock { value.removePersistentDomain(forName: name) }
        return value
    }

    private func makeBackend(access: MockHIDUserKeyMappingAccess,
                             transport: FakeMediaKeyHotKeyTransport,
                             defaults: UserDefaults,
                             scheduler: FakeMediaKeyRepeatScheduler = FakeMediaKeyRepeatScheduler(),
                             repeatFallback: MediaKeyHotKeyRegistrar.RepeatFallback? = .init(
                                initialDelay: 0.3, interval: 0.1, maximumHoldDuration: 10.0),
                             logs: @escaping (String) -> Void = { _ in })
        -> LimitedAccessHIDBackend {
        LimitedAccessHIDBackend(
            access: access,
            defaults: defaults,
            hotKeyTransport: transport,
            repeatFallback: repeatFallback,
            repeatScheduler: scheduler,
            log: { _, message in logs(message) },
            now: { Date() })
    }

    private func entries(_ kind: MediaKeyKind,
                         _ key: MediaKeyFunctionKey) -> [HIDKeyMappingEntry] {
        HIDMediaKeyUsage.sourceUsages(for: kind).map {
            HIDKeyMappingEntry(src: $0, dst: key.hidUsage)
        }
    }

    func testApplyInstallsMergedMappingAndRegistersHotkeys() {
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]
        let transport = FakeMediaKeyHotKeyTransport()
        let d = defaults()
        let backend = makeBackend(access: access, transport: transport, defaults: d)
        var triggered: [MediaKeyKind] = []
        backend.onTrigger = { triggered.append($0) }

        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp, .volumeUp]))

        let expectedOwned = (entries(.brightnessUp, .f16) + entries(.volumeUp, .f17))
            .sorted { $0.src < $1.src }
        XCTAssertEqual(access.systemMapping, [capsLockToEscape] + expectedOwned)
        XCTAssertEqual(transport.registeredKeyCodeSet, [UInt32(kVK_F16), UInt32(kVK_F17)])

        transport.sendPress(keyCode: UInt32(kVK_F16))
        transport.sendPress(keyCode: UInt32(kVK_F17))
        XCTAssertEqual(triggered, [.brightnessUp, .volumeUp])
    }

    func testAllFiveKeysInstallNineMappingsUsingFiveFunctionKeySlots() throws {
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]
        let transport = FakeMediaKeyHotKeyTransport()
        let d = defaults()
        let backend = makeBackend(access: access, transport: transport, defaults: d)

        backend.apply(plan: MediaKeyCapturePlan(keys: Set(MediaKeyKind.allCases)))

        let owned = Array(access.systemMapping.dropFirst())
        XCTAssertEqual(owned.count, 9, "3 + 3 + 1 + 1 + 1 = 9 条映射")
        XCTAssertEqual(access.systemMapping.first, capsLockToEscape)

        let expectedDestinations: [(MediaKeyKind, MediaKeyFunctionKey, Int)] = [
            (.brightnessUp, .f16, 3),
            (.brightnessDown, .f17, 3),
            (.volumeUp, .f18, 1),
            (.volumeDown, .f19, 1),
            (.mute, .f13, 1),
        ]
        for (kind, key, count) in expectedDestinations {
            let sources = Set(HIDMediaKeyUsage.sourceUsages(for: kind))
            let matching = owned.filter { sources.contains($0.src) }
            XCTAssertEqual(matching.count, count, "\(kind)")
            XCTAssertEqual(Set(matching.map(\.dst)), [key.hidUsage],
                           "\(kind) 的所有源 Usage 必须指向同一个目标 F 键")
        }
        XCTAssertEqual(Set(owned.map(\.dst)).count, 5, "只消耗 5 个 F 键槽位")
        XCTAssertEqual(transport.registeredKeyCodeSet,
                       [UInt32(kVK_F16), UInt32(kVK_F17), UInt32(kVK_F18),
                        UInt32(kVK_F19), UInt32(kVK_F13)])
        XCTAssertEqual(transport.registeredKeyCodes.count, 5)

        let persistedData = try XCTUnwrap(d.data(forKey: AppPreferenceKey.mediaKeyHIDOwnedMappings))
        let persisted = try JSONDecoder().decode([HIDKeyMappingEntry].self, from: persistedData)
        XCTAssertEqual(Set(persisted), Set(owned), "9 条实际写入映射必须全部持久化")
    }

    func testUpdatingPlanReplacesOnlyOwnedEntries() {
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]
        let transport = FakeMediaKeyHotKeyTransport()
        let backend = makeBackend(access: access, transport: transport, defaults: defaults())

        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp, .volumeUp]))
        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp]))

        XCTAssertEqual(access.systemMapping,
                       [capsLockToEscape] + entries(.brightnessUp, .f16))
        XCTAssertEqual(transport.registeredKeyCodeSet, [UInt32(kVK_F16)])
    }

    func testEmptyPlanRemovesOwnedMappingAndUnregistersHotkeys() {
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]
        let transport = FakeMediaKeyHotKeyTransport()
        let backend = makeBackend(access: access, transport: transport, defaults: defaults())

        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp]))
        backend.apply(plan: .empty)

        XCTAssertEqual(access.systemMapping, [capsLockToEscape])
        XCTAssertTrue(transport.registeredKeyCodes.isEmpty)
    }

    func testSuspendUnloadsMappingAndResumeRestoresIt() {
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]
        let transport = FakeMediaKeyHotKeyTransport()
        let backend = makeBackend(access: access, transport: transport, defaults: defaults())

        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp]))
        XCTAssertEqual(access.systemMapping.count, 4)
        XCTAssertFalse(transport.registeredKeyCodes.isEmpty)

        backend.suspendForSystemLock()
        XCTAssertEqual(access.systemMapping, [capsLockToEscape])
        XCTAssertTrue(transport.registeredKeyCodes.isEmpty)

        backend.resumeAfterSystemUnlock()
        XCTAssertEqual(access.systemMapping, [capsLockToEscape],
                       "resume 仅解除挂起标记，不直接 reconcile")
        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp]))
        XCTAssertEqual(access.systemMapping,
                       [capsLockToEscape] + entries(.brightnessUp, .f16))
        XCTAssertEqual(transport.registeredKeyCodeSet, [UInt32(kVK_F16)])
    }

    func testApplyWhileSuspendedDoesNotWriteUntilResume() {
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]
        let transport = FakeMediaKeyHotKeyTransport()
        let backend = makeBackend(access: access, transport: transport, defaults: defaults())

        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp]))
        backend.suspendForSystemLock()
        backend.apply(plan: MediaKeyCapturePlan(keys: [.volumeUp]))
        XCTAssertEqual(access.systemMapping, [capsLockToEscape], "锁屏期间状态变化不得重装映射")

        backend.resumeAfterSystemUnlock()
        XCTAssertEqual(access.systemMapping, [capsLockToEscape])
        backend.apply(plan: MediaKeyCapturePlan(keys: [.volumeUp]))
        XCTAssertEqual(access.systemMapping,
                       [capsLockToEscape] + entries(.volumeUp, .f16))
        XCTAssertEqual(transport.registeredKeyCodeSet, [UInt32(kVK_F16)])
    }

    func testStopRemovesMappingAndStopsObservingDevices() {
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]
        let transport = FakeMediaKeyHotKeyTransport()
        let backend = makeBackend(access: access, transport: transport, defaults: defaults())

        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp]))
        XCTAssertEqual(access.observeStartCount, 1)

        backend.stop()

        XCTAssertEqual(access.systemMapping, [capsLockToEscape])
        XCTAssertTrue(transport.registeredKeyCodes.isEmpty)
        XCTAssertEqual(access.observeStopCount, 1)
        XCTAssertNil(access.arrivalHandler)
    }

    func testDeviceArrivalReappliesActiveMapping() {
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]
        let transport = FakeMediaKeyHotKeyTransport()
        let backend = makeBackend(access: access, transport: transport, defaults: defaults())

        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp]))
        XCTAssertEqual(access.systemMapping.count, 4)

        // 模拟外接键盘重新接入后系统映射丢失本应用条目。
        access.systemMapping = [capsLockToEscape]
        access.simulateDeviceArrival()

        XCTAssertEqual(access.systemMapping,
                       [capsLockToEscape] + entries(.brightnessUp, .f16))
    }

    func testDeviceArrivalIsThrottledWithinWindow() {
        let access = MockHIDUserKeyMappingAccess()
        let transport = FakeMediaKeyHotKeyTransport()
        var now = Date(timeIntervalSince1970: 1000)
        let backend = LimitedAccessHIDBackend(
            access: access,
            defaults: defaults(),
            hotKeyTransport: transport,
            repeatFallback: .init(initialDelay: 0.3, interval: 0.1, maximumHoldDuration: 10),
            repeatScheduler: FakeMediaKeyRepeatScheduler(),
            log: { _, _ in },
            now: { now })
        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp]))
        XCTAssertEqual(access.systemMapping.count, 3)

        access.systemMapping = []
        access.simulateDeviceArrival()
        XCTAssertEqual(access.systemMapping.count, 3, "首次接入事件应立即补写映射")

        access.systemMapping = []
        access.simulateDeviceArrival()
        XCTAssertTrue(access.systemMapping.isEmpty, "节流窗口内的重复接入事件不得反复写入")

        now = now.addingTimeInterval(0.5)
        access.simulateDeviceArrival()
        XCTAssertEqual(access.systemMapping.count, 3, "超过节流窗口后重新补写映射")
    }

    func testPartiallyConflictingSourcesAdoptUserDestinationAndMapRemainingSources() {
        let access = MockHIDUserKeyMappingAccess()
        let foreignBrightness = HIDKeyMappingEntry(src: HIDMediaKeyUsage.brightnessUp,
                                                   dst: MediaKeyFunctionKey.f13.hidUsage)
        let foreignVolume = HIDKeyMappingEntry(src: HIDMediaKeyUsage.volumeUp,
                                               dst: MediaKeyFunctionKey.f14.hidUsage)
        access.systemMapping = [foreignBrightness, foreignVolume]
        let transport = FakeMediaKeyHotKeyTransport()
        var logs: [String] = []
        let backend = makeBackend(access: access, transport: transport, defaults: defaults()) {
            logs.append($0)
        }

        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp, .volumeUp]))

        let expectedBrightness = entries(.brightnessUp, .f13).filter {
            $0.src != HIDMediaKeyUsage.brightnessUp
        }
        XCTAssertEqual(Set(access.systemMapping),
                       Set([foreignBrightness, foreignVolume] + expectedBrightness))
        XCTAssertEqual(transport.registeredKeyCodeSet, [UInt32(kVK_F13)],
                       "亮度沿用用户已指向的 F13；音量指向非候选 F14 且源全部被占用，跳过")
        XCTAssertTrue(logs.contains { $0.contains("冲突") }, "\(logs)")
    }

    func testAllSourcesConflictingWithNonCandidateDestinationSkipsKind() {
        let access = MockHIDUserKeyMappingAccess()
        let foreign = HIDMediaKeyUsage.sourceUsages(for: .brightnessUp).map {
            HIDKeyMappingEntry(src: $0, dst: MediaKeyFunctionKey.f14.hidUsage)
        }
        access.systemMapping = foreign
        let transport = FakeMediaKeyHotKeyTransport()
        let backend = makeBackend(access: access, transport: transport, defaults: defaults())

        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp]))

        XCTAssertEqual(access.systemMapping, foreign)
        XCTAssertTrue(transport.registeredKeyCodes.isEmpty)
    }

    func testAdoptsUserMappedBrightnessSourcesWithoutBreakingBrightnessOrVolume() {
        let access = MockHIDUserKeyMappingAccess()
        let foreignUp = HIDKeyMappingEntry(src: HIDMediaKeyUsage.brightnessUpSources[1],
                                           dst: MediaKeyFunctionKey.f16.hidUsage)
        let foreignDown = HIDKeyMappingEntry(src: HIDMediaKeyUsage.brightnessDownSources[1],
                                             dst: MediaKeyFunctionKey.f17.hidUsage)
        access.systemMapping = [foreignUp, foreignDown]
        let transport = FakeMediaKeyHotKeyTransport()
        let backend = makeBackend(access: access, transport: transport, defaults: defaults())
        var triggered: [MediaKeyKind] = []
        backend.onTrigger = { triggered.append($0) }

        backend.apply(plan: MediaKeyCapturePlan(keys: Set(MediaKeyKind.allCases)))

        // 用户已有 TopCase 亮度源 -> F16/F17 映射必须原样保留，并被沿用为目标键。
        XCTAssertTrue(access.systemMapping.contains(foreignUp))
        XCTAssertTrue(access.systemMapping.contains(foreignDown))
        let owned = access.systemMapping.filter { $0 != foreignUp && $0 != foreignDown }
        XCTAssertEqual(owned.count, 7, "剩余 2 个亮度源 + 2 个亮度降源 + 3 个音量/静音源")
        let upSources = Set(HIDMediaKeyUsage.sourceUsages(for: .brightnessUp))
        let upMapped = access.systemMapping.filter { upSources.contains($0.src) }
        XCTAssertEqual(upMapped.count, 3)
        XCTAssertEqual(Set(upMapped.map(\.dst)), [MediaKeyFunctionKey.f16.hidUsage])
        let downSources = Set(HIDMediaKeyUsage.sourceUsages(for: .brightnessDown))
        let downMapped = access.systemMapping.filter { downSources.contains($0.src) }
        XCTAssertEqual(downMapped.count, 3)
        XCTAssertEqual(Set(downMapped.map(\.dst)), [MediaKeyFunctionKey.f17.hidUsage])
        XCTAssertEqual(transport.registeredKeyCodeSet,
                       [UInt32(kVK_F16), UInt32(kVK_F17), UInt32(kVK_F18),
                        UInt32(kVK_F19), UInt32(kVK_F13)])

        transport.sendPress(keyCode: UInt32(kVK_F16))
        transport.sendPress(keyCode: UInt32(kVK_F17))
        transport.sendPress(keyCode: UInt32(kVK_F18))
        transport.sendPress(keyCode: UInt32(kVK_F19))
        XCTAssertEqual(triggered, [.brightnessUp, .brightnessDown, .volumeUp, .volumeDown])
    }

    func testForeignMappingFromOtherSourceStillOccupiesCandidate() {
        let access = MockHIDUserKeyMappingAccess()
        let foreignCapsToF16 = HIDKeyMappingEntry(src: 0x700000039,
                                                  dst: MediaKeyFunctionKey.f16.hidUsage)
        access.systemMapping = [foreignCapsToF16]
        let transport = FakeMediaKeyHotKeyTransport()
        let backend = makeBackend(access: access, transport: transport, defaults: defaults())

        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp]))

        XCTAssertTrue(access.systemMapping.contains(foreignCapsToF16))
        XCTAssertEqual(transport.registeredKeyCodeSet, [UInt32(kVK_F17)],
                       "非媒体源占用 F16 时仍须避让")
        let owned = access.systemMapping.filter { $0 != foreignCapsToF16 }
        XCTAssertEqual(Set(owned.map(\.dst)), [MediaKeyFunctionKey.f17.hidUsage])
    }

    func testReadFailureNotifiesAvailabilityChangeWithoutTouchingMapping() {
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]
        let transport = FakeMediaKeyHotKeyTransport()
        var logs: [String] = []
        var availabilityChanges = 0
        let backend = makeBackend(access: access, transport: transport, defaults: defaults()) {
            logs.append($0)
        }
        backend.onAvailabilityChanged = { availabilityChanges += 1 }

        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp]))
        XCTAssertEqual(availabilityChanges, 0)

        let before = access.systemMapping
        access.readFailure = true
        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp]))
        XCTAssertEqual(availabilityChanges, 1)
        XCTAssertEqual(access.systemMapping, before)
        XCTAssertTrue(logs.contains { $0.contains("读取") }, "\(logs)")
    }

    func testUnavailableAccessDegradesSafelyAndNotifies() {
        let access = MockHIDUserKeyMappingAccess()
        access.isAvailable = false
        let transport = FakeMediaKeyHotKeyTransport()
        var logs: [String] = []
        var availabilityChanges = 0
        let backend = makeBackend(access: access, transport: transport, defaults: defaults()) {
            logs.append($0)
        }
        backend.onAvailabilityChanged = { availabilityChanges += 1 }

        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp]))

        XCTAssertEqual(availabilityChanges, 1)
        XCTAssertTrue(access.writes.isEmpty)
        XCTAssertTrue(transport.registeredKeyCodes.isEmpty)
        XCTAssertTrue(logs.contains { $0.contains("不可用") }, "\(logs)")
    }

    func testWriteFailureRestoresPreviousHotkeysAndNotifies() {
        let access = MockHIDUserKeyMappingAccess()
        let transport = FakeMediaKeyHotKeyTransport()
        var logs: [String] = []
        var availabilityChanges = 0
        let backend = makeBackend(access: access, transport: transport, defaults: defaults()) {
            logs.append($0)
        }
        backend.onAvailabilityChanged = { availabilityChanges += 1 }
        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp]))
        XCTAssertEqual(transport.registeredKeyCodeSet, [UInt32(kVK_F16)])

        access.writeFailure = true
        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp, .volumeUp]))

        XCTAssertEqual(availabilityChanges, 1)
        XCTAssertEqual(transport.registeredKeyCodeSet, [UInt32(kVK_F16)],
                       "写入失败应恢复上一组热键注册")
        XCTAssertTrue(logs.contains { $0.contains("失败") }, "\(logs)")
    }

    // MARK: - 连发防卡键

    func testSuspendStopsActiveRepeatTimer() {
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]
        let transport = FakeMediaKeyHotKeyTransport()
        let scheduler = FakeMediaKeyRepeatScheduler()
        let backend = makeBackend(access: access, transport: transport,
                                  defaults: defaults(), scheduler: scheduler)
        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp]))
        transport.sendPress(keyCode: UInt32(kVK_F16))
        XCTAssertEqual(scheduler.activeEntries.count, 1)

        backend.suspendForSystemLock()

        XCTAssertTrue(scheduler.activeEntries.isEmpty)
    }

    func testStopStopsActiveRepeatTimer() {
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]
        let transport = FakeMediaKeyHotKeyTransport()
        let scheduler = FakeMediaKeyRepeatScheduler()
        let backend = makeBackend(access: access, transport: transport,
                                  defaults: defaults(), scheduler: scheduler)
        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp]))
        transport.sendPress(keyCode: UInt32(kVK_F16))
        XCTAssertEqual(scheduler.activeEntries.count, 1)

        backend.stop()

        XCTAssertTrue(scheduler.activeEntries.isEmpty)
    }

    func testPlanUpdateRemovingRepeatingKeyStopsRepeatTimer() {
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]
        let transport = FakeMediaKeyHotKeyTransport()
        let scheduler = FakeMediaKeyRepeatScheduler()
        let backend = makeBackend(access: access, transport: transport,
                                  defaults: defaults(), scheduler: scheduler)
        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp, .volumeUp]))
        transport.sendPress(keyCode: UInt32(kVK_F16))
        XCTAssertEqual(scheduler.activeEntries.count, 1)

        backend.apply(plan: MediaKeyCapturePlan(keys: [.volumeUp]))

        XCTAssertTrue(scheduler.activeEntries.isEmpty)
    }

    func testSuspendFailureKeepsHotKeysAndMarksBackendUnavailable() {
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]
        let transport = FakeMediaKeyHotKeyTransport()
        let backend = makeBackend(access: access, transport: transport, defaults: defaults())
        var availabilityChanges = 0
        backend.onAvailabilityChanged = { availabilityChanges += 1 }
        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp]))

        access.writeFailure = true
        backend.suspendForSystemLock()

        XCTAssertEqual(access.systemMapping, [capsLockToEscape] + entries(.brightnessUp, .f16),
                       "移除映射失败时不得释放已有 HID 映射")
        XCTAssertFalse(transport.registeredKeyCodes.isEmpty,
                       "移除映射失败时必须保留热键注册，避免按下变成无响应 F 键")
        XCTAssertFalse(backend.isAvailable)
        XCTAssertEqual(availabilityChanges, 1)
    }

    func testDeviceArrivalWithinThrottleSchedulesTrailingReapply() {
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]
        let transport = FakeMediaKeyHotKeyTransport()
        let backend = LimitedAccessHIDBackend(
            access: access,
            defaults: defaults(),
            hotKeyTransport: transport,
            repeatFallback: .init(initialDelay: 0.3, interval: 0.1, maximumHoldDuration: 10),
            repeatScheduler: FakeMediaKeyRepeatScheduler(),
            log: { _, _ in },
            now: { Date() },
            deviceReapplyMinimumInterval: 0.05)
        backend.apply(plan: MediaKeyCapturePlan(keys: [.brightnessUp]))
        XCTAssertEqual(access.systemMapping.count, 4)

        access.systemMapping = [capsLockToEscape]
        access.simulateDeviceArrival()
        XCTAssertEqual(access.systemMapping.count, 4, "首次接入事件立即补写映射")

        access.systemMapping = [capsLockToEscape]
        access.simulateDeviceArrival()
        XCTAssertEqual(access.systemMapping, [capsLockToEscape], "节流窗口内先不立即写入")

        let deadline = Date().addingTimeInterval(1)
        while access.systemMapping.count != 4 && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(access.systemMapping, [capsLockToEscape] + entries(.brightnessUp, .f16),
                       "节流窗口结束后必须补一次尾随 reconcile")
    }
}
