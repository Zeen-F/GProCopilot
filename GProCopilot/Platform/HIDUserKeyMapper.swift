import Foundation

/// HID `UserKeyMapping` 中的单条映射（usage page + usage 组合为 64 位值）。
struct HIDKeyMappingEntry: Codable, Equatable, Hashable {
    let src: UInt64
    let dst: UInt64
}

/// HID 事件系统属性访问抽象，便于单元测试注入 mock，避免测试触碰真实系统 HID。
protocol HIDUserKeyMappingAccess: AnyObject {
    var isAvailable: Bool { get }
    /// 读取系统当前 `UserKeyMapping`；失败返回 nil。空数组表示当前没有映射。
    func readUserKeyMapping() -> [HIDKeyMappingEntry]?
    /// 写入完整 `UserKeyMapping` 列表；返回是否成功。
    func writeUserKeyMapping(_ entries: [HIDKeyMappingEntry]) -> Bool
    func startObservingDeviceArrival(_ handler: @escaping () -> Void)
    func stopObservingDeviceArrival()
}

/// 媒体键可能出现的 HID 源 Usage：亮度键同时覆盖标准 Consumer Page 与 Apple Vendor TopCase 页。
enum HIDMediaKeyUsage {
    static let brightnessUp: UInt64 = 0xC0000_006F
    static let brightnessDown: UInt64 = 0xC0000_0070
    static let volumeUp: UInt64 = 0xC0000_00E9
    static let volumeDown: UInt64 = 0xC0000_00EA
    static let mute: UInt64 = 0xC0000_00E2

    static let brightnessUpSources: [UInt64] = [
        brightnessUp,
        0xFF00_0000_04,
        0xFF01_0000_0020,
    ]
    static let brightnessDownSources: [UInt64] = [
        brightnessDown,
        0xFF00_0000_05,
        0xFF01_0000_0021,
    ]
    static let volumeUpSources: [UInt64] = [volumeUp]
    static let volumeDownSources: [UInt64] = [volumeDown]
    static let muteSources: [UInt64] = [mute]

    /// 每个媒体键的全部候选源 Usage；写入时多源指向同一个目标 F 键。
    static func sourceUsages(for kind: MediaKeyKind) -> [UInt64] {
        switch kind {
        case .brightnessUp: return brightnessUpSources
        case .brightnessDown: return brightnessDownSources
        case .volumeUp: return volumeUpSources
        case .volumeDown: return volumeDownSources
        case .mute: return muteSources
        }
    }
}

/// `UserKeyMapping` 的合并式读写与持久化自愈。
///
/// 写入始终遵循「读取系统当前映射 → 精准剔除本应用旧条目 → 合并新条目 → 写回」，
/// 绝不直接清空整张映射表；本应用实际写入的条目持久化到 `UserDefaults`，供正常退出
/// 与崩溃重启后精准移除。
final class HIDUserKeyMapper {
    private let access: HIDUserKeyMappingAccess
    private let defaults: UserDefaults
    private let preferenceKey: String
    private let log: (LogLevel, String) -> Void

    init(access: HIDUserKeyMappingAccess,
         defaults: UserDefaults = .standard,
         preferenceKey: String = AppPreferenceKey.mediaKeyHIDOwnedMappings,
         log: @escaping (LogLevel, String) -> Void = { _, _ in }) {
        self.access = access
        self.defaults = defaults
        self.preferenceKey = preferenceKey
        self.log = log
    }

    /// 启动自愈入口：必须显式调用，避免构造 mapper 的副作用误删正在使用的映射。
    @discardableResult
    static func reconcileStaleOwnedMappings(access: HIDUserKeyMappingAccess,
                                            defaults: UserDefaults = .standard,
                                            preferenceKey: String = AppPreferenceKey.mediaKeyHIDOwnedMappings,
                                            log: @escaping (LogLevel, String) -> Void = { _, _ in }) -> Bool {
        let mapper = HIDUserKeyMapper(access: access,
                                      defaults: defaults,
                                      preferenceKey: preferenceKey,
                                      log: log)
        return mapper.reconcileStaleOwnedMappings()
    }

    var isAvailable: Bool { access.isAvailable }

    /// 当前持久化的本应用映射条目。
    var ownedEntries: [HIDKeyMappingEntry] { loadOwnedEntries() }

    /// 当前系统映射中剔除本应用条目后的结果；读取失败或符号不可用返回 nil。
    func foreignMappings() -> [HIDKeyMappingEntry]? {
        guard access.isAvailable else {
            log(.error, "HID UserKeyMapping 不可用，无法读取系统映射")
            return nil
        }
        guard let current = access.readUserKeyMapping() else {
            log(.error, "读取 HID UserKeyMapping 失败")
            return nil
        }
        return removingOwned(loadOwnedEntries(), from: current)
    }

    /// 应用目标映射：保留全部用户自定义映射，精准替换本应用旧条目。
    @discardableResult
    func apply(entries: [HIDKeyMappingEntry]) -> Bool {
        guard access.isAvailable else {
            log(.error, "HID UserKeyMapping 不可用，跳过媒体键映射写入")
            return false
        }
        guard let current = access.readUserKeyMapping() else {
            log(.error, "读取 HID UserKeyMapping 失败，放弃写入以避免覆盖用户映射")
            return false
        }
        let oldOwned = loadOwnedEntries()
        let foreign = removingOwned(oldOwned, from: current)
        let foreignSources = Set(foreign.map(\.src))
        var accepted: [HIDKeyMappingEntry] = []
        var acceptedSources: Set<UInt64> = []
        for entry in entries {
            if foreignSources.contains(entry.src) {
                log(.warn, "媒体键源 Usage \(String(entry.src, radix: 16)) 与用户映射冲突，保留用户映射")
                continue
            }
            guard acceptedSources.insert(entry.src).inserted else { continue }
            accepted.append(entry)
        }

        let target = foreign + accepted
        let mergedOwned = oldOwned + accepted.filter { !oldOwned.contains($0) }
        if canonicalized(target) != canonicalized(current) {
            // 先持久化 oldOwned ∪ newOwned 作为崩溃日志，再写系统映射；
            // 写入成功后收敛为 newOwned，失败则恢复 oldOwned。
            saveOwnedEntries(mergedOwned)
            guard access.writeUserKeyMapping(target) else {
                saveOwnedEntries(oldOwned)
                log(.error, "写入 HID UserKeyMapping 失败，保持原有系统映射与持久化记录")
                return false
            }
        }
        saveOwnedEntries(accepted)
        if accepted.isEmpty {
            log(.info, "已卸载 GPro Copilot 的媒体键 HID 映射")
        } else {
            log(.info, "已应用媒体键 HID 映射 \(accepted.count) 条（保留用户映射 \(foreign.count) 条）")
        }
        return true
    }

    /// 仅移除持久化的本应用条目；不触碰其他映射。
    @discardableResult
    func removeOwned() -> Bool {
        let owned = loadOwnedEntries()
        guard !owned.isEmpty else { return true }
        guard access.isAvailable else {
            log(.error, "HID UserKeyMapping 不可用，无法卸载本应用映射")
            return false
        }
        guard let current = access.readUserKeyMapping() else {
            log(.error, "读取 HID UserKeyMapping 失败，无法精准卸载本应用映射")
            return false
        }
        let remaining = removingOwned(owned, from: current)
        if canonicalized(remaining) != canonicalized(current) {
            guard access.writeUserKeyMapping(remaining) else {
                log(.error, "写入 HID UserKeyMapping 失败，卸载未完成")
                return false
            }
        }
        clearOwnedEntries()
        log(.info, "已精准移除 GPro Copilot 的媒体键 HID 映射")
        return true
    }

    /// 启动自愈：按持久化记录清理上次异常退出残留的本应用条目。
    @discardableResult
    func reconcileStaleOwnedMappings() -> Bool {
        let owned = loadOwnedEntries()
        guard !owned.isEmpty else { return true }
        guard access.isAvailable else {
            log(.warn, "HID UserKeyMapping 不可用，跳过启动残留清理")
            return false
        }
        guard let current = access.readUserKeyMapping() else {
            log(.error, "读取 HID UserKeyMapping 失败，跳过启动残留清理")
            return false
        }
        let remaining = removingOwned(owned, from: current)
        if canonicalized(remaining) != canonicalized(current) {
            guard access.writeUserKeyMapping(remaining) else {
                log(.error, "写入 HID UserKeyMapping 失败，启动残留清理未完成")
                return false
            }
        }
        clearOwnedEntries()
        log(.info, "启动自愈：已清理残留的 GPro Copilot 媒体键 HID 映射")
        return true
    }

    func startObservingDeviceArrival(_ handler: @escaping () -> Void) {
        access.startObservingDeviceArrival(handler)
    }

    func stopObservingDeviceArrival() {
        access.stopObservingDeviceArrival()
    }

    // MARK: - 持久化与集合运算

    private func loadOwnedEntries() -> [HIDKeyMappingEntry] {
        guard let data = defaults.data(forKey: preferenceKey),
              let entries = try? JSONDecoder().decode([HIDKeyMappingEntry].self, from: data)
        else { return [] }
        return entries
    }

    private func saveOwnedEntries(_ entries: [HIDKeyMappingEntry]) {
        guard !entries.isEmpty else {
            clearOwnedEntries()
            return
        }
        if let data = try? JSONEncoder().encode(entries) {
            defaults.set(data, forKey: preferenceKey)
        }
    }

    private func clearOwnedEntries() {
        defaults.removeObject(forKey: preferenceKey)
    }

    private func removingOwned(_ owned: [HIDKeyMappingEntry],
                               from current: [HIDKeyMappingEntry]) -> [HIDKeyMappingEntry] {
        var remaining = current
        for entry in owned {
            if let index = remaining.firstIndex(of: entry) {
                remaining.remove(at: index)
            }
        }
        return remaining
    }

    private func canonicalized(_ entries: [HIDKeyMappingEntry]) -> [HIDKeyMappingEntry] {
        entries.sorted {
            if $0.src != $1.src { return $0.src < $1.src }
            return $0.dst < $1.dst
        }
    }
}
