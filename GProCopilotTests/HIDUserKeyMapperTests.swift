import XCTest
@testable import GProCopilot

final class MockHIDUserKeyMappingAccess: HIDUserKeyMappingAccess {
    struct WriteCall: Equatable {
        let entries: [HIDKeyMappingEntry]
    }

    var isAvailable = true
    var systemMapping: [HIDKeyMappingEntry] = []
    var readFailure = false
    var writeFailure = false
    var writes: [WriteCall] = []
    var arrivalHandler: (() -> Void)?
    private(set) var observeStartCount = 0
    private(set) var observeStopCount = 0

    func readUserKeyMapping() -> [HIDKeyMappingEntry]? {
        readFailure ? nil : systemMapping
    }

    func writeUserKeyMapping(_ entries: [HIDKeyMappingEntry]) -> Bool {
        writes.append(WriteCall(entries: entries))
        if writeFailure { return false }
        systemMapping = entries
        return true
    }

    func startObservingDeviceArrival(_ handler: @escaping () -> Void) {
        observeStartCount += 1
        arrivalHandler = handler
    }

    func stopObservingDeviceArrival() {
        observeStopCount += 1
        arrivalHandler = nil
    }

    func simulateDeviceArrival() {
        arrivalHandler?()
    }
}

final class HIDUserKeyMapperTests: XCTestCase {
    private let capsLockToEscape = HIDKeyMappingEntry(src: 0x700000039, dst: 0x700000029)
    private let brightnessUpToF16 = HIDKeyMappingEntry(
        src: HIDMediaKeyUsage.brightnessUp, dst: MediaKeyFunctionKey.f16.hidUsage)
    private let brightnessUpToF17 = HIDKeyMappingEntry(
        src: HIDMediaKeyUsage.brightnessUp, dst: MediaKeyFunctionKey.f17.hidUsage)
    private let brightnessDownToF18 = HIDKeyMappingEntry(
        src: HIDMediaKeyUsage.brightnessDown, dst: MediaKeyFunctionKey.f18.hidUsage)

    private func defaults() -> UserDefaults {
        let name = "HIDUserKeyMapperTests.\(UUID())"
        let value = UserDefaults(suiteName: name)!
        addTeardownBlock { value.removePersistentDomain(forName: name) }
        return value
    }

    private func seedOwned(_ entries: [HIDKeyMappingEntry], in defaults: UserDefaults) throws {
        defaults.set(try JSONEncoder().encode(entries), forKey: AppPreferenceKey.mediaKeyHIDOwnedMappings)
    }

    private func makeMapper(access: MockHIDUserKeyMappingAccess,
                            defaults: UserDefaults) -> HIDUserKeyMapper {
        HIDUserKeyMapper(access: access, defaults: defaults)
    }

    func testApplyPreservesForeignMappingsAndPersistsOwnedEntries() {
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]
        let d = defaults()
        let mapper = makeMapper(access: access, defaults: d)

        XCTAssertTrue(mapper.apply(entries: [brightnessUpToF16]))
        XCTAssertEqual(access.systemMapping, [capsLockToEscape, brightnessUpToF16])
        XCTAssertEqual(mapper.ownedEntries, [brightnessUpToF16])
        XCTAssertNotNil(d.data(forKey: AppPreferenceKey.mediaKeyHIDOwnedMappings))

        XCTAssertTrue(mapper.removeOwned())
        XCTAssertEqual(access.systemMapping, [capsLockToEscape])
        XCTAssertTrue(mapper.ownedEntries.isEmpty)
        XCTAssertNil(d.data(forKey: AppPreferenceKey.mediaKeyHIDOwnedMappings))
    }

    func testApplyReplacesPreviousOwnedEntriesWithoutTouchingForeignMappings() {
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]
        let d = defaults()
        let mapper = makeMapper(access: access, defaults: d)

        XCTAssertTrue(mapper.apply(entries: [brightnessUpToF16]))
        XCTAssertTrue(mapper.apply(entries: [brightnessUpToF17, brightnessDownToF18]))

        XCTAssertEqual(access.systemMapping, [capsLockToEscape, brightnessUpToF17, brightnessDownToF18])
        XCTAssertEqual(mapper.ownedEntries, [brightnessUpToF17, brightnessDownToF18])
        XCTAssertFalse(access.systemMapping.contains(brightnessUpToF16))
    }

    func testApplySkipsDesiredSourceThatConflictsWithForeignMapping() {
        let access = MockHIDUserKeyMappingAccess()
        let foreignBrightness = HIDKeyMappingEntry(src: HIDMediaKeyUsage.brightnessUp,
                                                   dst: MediaKeyFunctionKey.f13.hidUsage)
        access.systemMapping = [foreignBrightness]
        let d = defaults()
        var logs: [String] = []
        let mapper = HIDUserKeyMapper(access: access, defaults: d, log: { _, message in
            logs.append(message)
        })

        XCTAssertTrue(mapper.apply(entries: [brightnessUpToF16]))
        XCTAssertEqual(access.systemMapping, [foreignBrightness], "不得覆盖用户已占用的媒体键源映射")
        XCTAssertTrue(mapper.ownedEntries.isEmpty)
        XCTAssertTrue(logs.contains { $0.contains("冲突") }, "\(logs)")
    }

    func testStartupReconcilesPersistedResidueWithoutTouchingForeignMappings() throws {
        let d = defaults()
        try seedOwned([brightnessUpToF16], in: d)
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape, brightnessUpToF16]

        XCTAssertTrue(HIDUserKeyMapper.reconcileStaleOwnedMappings(access: access, defaults: d))
        let mapper = makeMapper(access: access, defaults: d)

        XCTAssertEqual(access.systemMapping, [capsLockToEscape])
        XCTAssertTrue(mapper.ownedEntries.isEmpty)
        XCTAssertNil(d.data(forKey: AppPreferenceKey.mediaKeyHIDOwnedMappings))
    }

    func testStartupReconcileSkipsWriteWhenResidueAlreadyAbsent() throws {
        let d = defaults()
        try seedOwned([brightnessUpToF16], in: d)
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]

        XCTAssertTrue(HIDUserKeyMapper.reconcileStaleOwnedMappings(access: access, defaults: d))

        XCTAssertTrue(access.writes.isEmpty, "残留已不存在时不得重写系统映射")
        XCTAssertTrue(makeMapper(access: access, defaults: d).ownedEntries.isEmpty)
    }

    func testStartupReconcileFailureKeepsPersistenceAndLeavesSystemUntouched() throws {
        let d = defaults()
        try seedOwned([brightnessUpToF16], in: d)
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape, brightnessUpToF16]
        access.writeFailure = true
        var logs: [String] = []

        XCTAssertFalse(HIDUserKeyMapper.reconcileStaleOwnedMappings(
            access: access,
            defaults: d,
            log: { _, message in logs.append(message) }))

        XCTAssertEqual(access.systemMapping, [capsLockToEscape, brightnessUpToF16])
        XCTAssertEqual(makeMapper(access: access, defaults: d).ownedEntries,
                       [brightnessUpToF16], "失败后保留持久化记录供下次自愈")
        XCTAssertTrue(logs.contains { !$0.isEmpty })
    }

    func testUnavailableSymbolsDegradeSafely() throws {
        let d = defaults()
        try seedOwned([brightnessUpToF16], in: d)
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape, brightnessUpToF16]
        access.isAvailable = false
        var logs: [String] = []
        let mapper = HIDUserKeyMapper(access: access, defaults: d, log: { _, message in
            logs.append(message)
        })

        XCTAssertFalse(mapper.isAvailable)
        XCTAssertFalse(mapper.apply(entries: [brightnessUpToF17]))
        XCTAssertTrue(access.writes.isEmpty)
        XCTAssertEqual(access.systemMapping, [capsLockToEscape, brightnessUpToF16])
        XCTAssertTrue(logs.contains { $0.contains("不可用") }, "\(logs)")
    }

    func testReadFailureDegradesSafelyWithoutWriting() {
        let access = MockHIDUserKeyMappingAccess()
        access.readFailure = true
        let d = defaults()
        var logs: [String] = []
        let mapper = HIDUserKeyMapper(access: access, defaults: d, log: { _, message in
            logs.append(message)
        })

        XCTAssertFalse(mapper.apply(entries: [brightnessUpToF16]))
        XCTAssertNil(mapper.foreignMappings())
        XCTAssertTrue(access.writes.isEmpty)
        XCTAssertTrue(logs.contains { $0.contains("读取") }, "\(logs)")
    }

    func testWriteFailureKeepsPersistedOwnedEntriesUnchanged() {
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]
        let d = defaults()
        var logs: [String] = []
        let mapper = HIDUserKeyMapper(access: access, defaults: d, log: { _, message in
            logs.append(message)
        })
        XCTAssertTrue(mapper.apply(entries: [brightnessUpToF16]))

        access.writeFailure = true
        XCTAssertFalse(mapper.apply(entries: [brightnessUpToF17]))
        XCTAssertEqual(access.systemMapping, [capsLockToEscape, brightnessUpToF16])
        XCTAssertEqual(mapper.ownedEntries, [brightnessUpToF16])
        XCTAssertTrue(logs.contains { $0.contains("写入") }, "\(logs)")
    }

    func testApplyIsIdempotentAndSkipsRedundantWrite() {
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]
        let d = defaults()
        let mapper = makeMapper(access: access, defaults: d)

        XCTAssertTrue(mapper.apply(entries: [brightnessUpToF16]))
        access.writes.removeAll()
        XCTAssertTrue(mapper.apply(entries: [brightnessUpToF16]))
        XCTAssertTrue(access.writes.isEmpty, "相同映射不应重复写入 HID")
    }

    func testForeignMappingsExcludesOwnedEntries() {
        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]
        let d = defaults()
        let mapper = makeMapper(access: access, defaults: d)
        XCTAssertTrue(mapper.apply(entries: [brightnessUpToF16]))

        XCTAssertEqual(mapper.foreignMappings(), [capsLockToEscape])
    }

    func testDeviceArrivalObservationIsForwardedAndCanStop() {
        let access = MockHIDUserKeyMappingAccess()
        let d = defaults()
        let mapper = makeMapper(access: access, defaults: d)
        var arrivals = 0
        mapper.startObservingDeviceArrival { arrivals += 1 }
        XCTAssertEqual(access.observeStartCount, 1)
        access.simulateDeviceArrival()
        XCTAssertEqual(arrivals, 1)
        mapper.stopObservingDeviceArrival()
        XCTAssertEqual(access.observeStopCount, 1)
        XCTAssertNil(access.arrivalHandler)
    }

    // MARK: - 多源亮度 Usage（9 条映射）

    private func nineEntries(_ mapping: [MediaKeyKind: MediaKeyFunctionKey]) -> [HIDKeyMappingEntry] {
        MediaKeyKind.allCases.flatMap { kind in
            HIDMediaKeyUsage.sourceUsages(for: kind).map {
                HIDKeyMappingEntry(src: $0, dst: mapping[kind]!.hidUsage)
            }
        }
    }

    func testFiveKeysNineMappingsPreserveUserMappingAcrossInstallUpdateRemoveAndRecovery() throws {
        let installedMap: [MediaKeyKind: MediaKeyFunctionKey] = [
            .brightnessUp: .f16,
            .brightnessDown: .f17,
            .volumeUp: .f18,
            .volumeDown: .f14,
            .mute: .f15,
        ]
        let updatedMap: [MediaKeyKind: MediaKeyFunctionKey] = [
            .brightnessUp: .f20,
            .brightnessDown: .f19,
            .volumeUp: .f13,
            .volumeDown: .f14,
            .mute: .f15,
        ]
        let installed = nineEntries(installedMap)
        let updated = nineEntries(updatedMap)
        XCTAssertEqual(installed.count, 9)
        XCTAssertEqual(updated.count, 9)

        let access = MockHIDUserKeyMappingAccess()
        access.systemMapping = [capsLockToEscape]
        let d = defaults()
        let mapper = makeMapper(access: access, defaults: d)

        // 安装：9 条全部写入，Caps Lock -> Esc 保留。
        XCTAssertTrue(mapper.apply(entries: installed))
        XCTAssertEqual(Set(access.systemMapping), Set([capsLockToEscape] + installed))
        XCTAssertEqual(mapper.ownedEntries.count, 9)
        let upSources = Set(HIDMediaKeyUsage.sourceUsages(for: .brightnessUp))
        let upEntries = access.systemMapping.filter { upSources.contains($0.src) }
        XCTAssertEqual(upEntries.count, 3)
        XCTAssertEqual(Set(upEntries.map(\.dst)).count, 1, "三个亮度上调源指向同一个目标 F 键")

        // 更新：旧 9 条精准替换，用户映射仍保留。
        XCTAssertTrue(mapper.apply(entries: updated))
        XCTAssertEqual(Set(access.systemMapping), Set([capsLockToEscape] + updated))
        XCTAssertEqual(mapper.ownedEntries.count, 9)
        for old in installed where !updated.contains(old) {
            XCTAssertFalse(access.systemMapping.contains(old), "旧条目应被精准移除")
        }
        XCTAssertTrue(access.systemMapping.contains(capsLockToEscape))

        // 崩溃自愈：新进程读取残留的 9 条并精准清理。
        let crashDefaults = defaults()
        try seedOwned(updated, in: crashDefaults)
        let crashAccess = MockHIDUserKeyMappingAccess()
        crashAccess.systemMapping = [capsLockToEscape] + updated
        XCTAssertTrue(HIDUserKeyMapper.reconcileStaleOwnedMappings(
            access: crashAccess, defaults: crashDefaults))
        XCTAssertEqual(crashAccess.systemMapping, [capsLockToEscape])
        let recovered = makeMapper(access: crashAccess, defaults: crashDefaults)
        XCTAssertTrue(recovered.ownedEntries.isEmpty)
        XCTAssertNil(crashDefaults.data(forKey: AppPreferenceKey.mediaKeyHIDOwnedMappings))

        // 卸载：正常退出/锁屏后 9 条全部清干净。
        XCTAssertTrue(mapper.removeOwned())
        XCTAssertEqual(access.systemMapping, [capsLockToEscape])
        XCTAssertTrue(mapper.ownedEntries.isEmpty)
    }
}
