import Foundation

/// Limited Access 媒体键后端：HID `UserKeyMapping` + 独立 Carbon 热键，无需系统权限。
final class LimitedAccessHIDBackend: MediaKeyCaptureBackend {
    var onTrigger: ((MediaKeyKind) -> Void)?
    var onAvailabilityChanged: (() -> Void)?

    private let mapper: HIDUserKeyMapper
    private let registrar: MediaKeyHotKeyRegistrar
    private let log: (LogLevel, String) -> Void
    private let now: () -> Date
    private let deviceReapplyMinimumInterval: TimeInterval

    private var currentPlan: MediaKeyCapturePlan = .empty
    private var isSuspended = false
    private var isObservingDevices = false
    private var lastDeviceReapplyAt: Date?
    private var lastReportedAvailable = true
    private var pendingDeviceReapply: DispatchWorkItem?

    private(set) var isAvailable = true

    init(access: HIDUserKeyMappingAccess = DynamicIOHIDUserKeyMappingAccess(),
         defaults: UserDefaults = .standard,
         hotKeyTransport: MediaKeyHotKeyTransport? = nil,
         repeatFallback: MediaKeyHotKeyRegistrar.RepeatFallback? = .systemDefault(),
         repeatScheduler: MediaKeyRepeatScheduling = RunLoopMediaKeyRepeatScheduler(),
         log: @escaping (LogLevel, String) -> Void = { _, _ in },
         now: @escaping () -> Date = Date.init,
         deviceReapplyMinimumInterval: TimeInterval = 0.25) {
        self.log = log
        self.now = now
        self.deviceReapplyMinimumInterval = deviceReapplyMinimumInterval
        self.mapper = HIDUserKeyMapper(access: access, defaults: defaults, log: log)
        self.registrar = MediaKeyHotKeyRegistrar(
            transport: hotKeyTransport ?? CarbonMediaKeyHotKeyTransport(),
            log: log,
            now: { now().timeIntervalSince1970 },
            repeatFallback: repeatFallback,
            repeatScheduler: repeatScheduler)
        registrar.onTrigger = { [weak self] kind in
            self?.onTrigger?(kind)
        }
    }

    deinit {
        pendingDeviceReapply?.cancel()
        if isObservingDevices {
            mapper.stopObservingDeviceArrival()
        }
    }

    // MARK: - MediaKeyCaptureBackend

    func apply(plan: MediaKeyCapturePlan) {
        currentPlan = plan
        // 计划更新后，正在连发的按键若已不在新计划中必须立即停止定时器。
        registrar.cancelRepeatIfKindNotIn(plan.keys)
        guard !isSuspended else { return }
        startObservingDevicesIfNeeded()
        reconcile()
    }

    func stop() {
        currentPlan = .empty
        isSuspended = false
        cancelPendingDeviceReapply()
        if mapper.removeOwned() {
            registrar.unregisterAll()
        } else {
            log(.error, "Limited Access 退出清理失败，保留热键与持久化记录供下次启动自愈")
            setAvailability(false, reason: "Limited Access 退出清理失败")
        }
        stopObservingDevicesIfNeeded()
    }

    func suspendForSystemLock() {
        guard !isSuspended else { return }
        isSuspended = true
        cancelPendingDeviceReapply()
        if mapper.removeOwned() {
            registrar.unregisterAll()
            log(.info, "系统锁定或休眠：已临时卸载媒体键映射")
        } else {
            // 映射移除失败时保留热键注册，避免物理键变成无响应的 F 键。
            registrar.cancelRepeatIfKindNotIn([])
            log(.error, "系统锁定或休眠：卸载媒体键映射失败")
            setAvailability(false, reason: "系统锁定或休眠：卸载媒体键映射失败")
        }
    }

    func resumeAfterSystemUnlock() {
        isSuspended = false
    }

    // MARK: - 计划应用与状态同步

    private func reconcile() {
        let desiredKinds = currentPlan.keys
        guard !desiredKinds.isEmpty else {
            if mapper.removeOwned() {
                registrar.unregisterAll()
                setAvailability(true)
            } else {
                registrar.cancelRepeatIfKindNotIn([])
                setAvailability(false, reason: "Limited Access 后端卸载映射失败")
            }
            return
        }

        guard mapper.isAvailable else {
            log(.error, "Limited Access 后端不可用：IOHIDEventSystemClient 符号加载或客户端创建失败")
            if mapper.removeOwned() {
                registrar.unregisterAll()
            } else {
                registrar.cancelRepeatIfKindNotIn([])
            }
            setAvailability(false, reason: "Limited Access 后端不可用")
            return
        }

        guard let foreign = mapper.foreignMappings() else {
            log(.error, "Limited Access 后端读取系统映射失败，保持现有状态")
            setAvailability(false, reason: "Limited Access 后端读取系统映射失败")
            return
        }

        let foreignSources = Set(foreign.map(\.src))
        let occupiedDestinations = Set(foreign.map(\.dst))
        var candidateKinds: Set<MediaKeyKind> = []
        var preferredCandidates: [MediaKeyKind: MediaKeyFunctionKey] = [:]
        var adoptedDestinations: Set<UInt64> = []
        for kind in desiredKinds {
            let sources = HIDMediaKeyUsage.sourceUsages(for: kind)
            let sourceSet = Set(sources)
            let availableSources = sources.filter { !foreignSources.contains($0) }

            // 如果用户已把该媒体键的某个源映射到候选 F 键（例如手动 hidutil 测试），
            // 沿用该目标键而不是因为“目标被占用”跳到别的键，否则物理键仍发旧 F 键而完全失效。
            let foreignForKind = foreign.filter { sourceSet.contains($0.src) }
            let otherSourcesDestinations = Set(
                foreign.filter { !sourceSet.contains($0.src) }.map(\.dst))
            var adopted: MediaKeyFunctionKey?
            if !foreignForKind.isEmpty {
                for candidate in MediaKeyFunctionKey.probeOrder {
                    guard foreignForKind.contains(where: { $0.dst == candidate.hidUsage }) else { continue }
                    if otherSourcesDestinations.contains(candidate.hidUsage) {
                        log(.warn, "媒体键 \(kind) 的候选目标 \(candidate.name) 被其他用户映射占用，无法沿用")
                        continue
                    }
                    if adoptedDestinations.contains(candidate.hidUsage) { continue }
                    adopted = candidate
                    adoptedDestinations.insert(candidate.hidUsage)
                    break
                }
            }

            if availableSources.isEmpty && adopted == nil {
                log(.warn, "媒体键 \(kind) 的全部源 Usage 已被用户映射占用且无法沿用目标键，跳过接管以保留用户设置")
                continue
            }
            if availableSources.count != sources.count {
                log(.warn, "媒体键 \(kind) 的部分源 Usage 已被用户映射占用，仅映射剩余源以保留用户设置")
            }
            if let adopted {
                preferredCandidates[kind] = adopted
                log(.info, "媒体键 \(kind) 沿用用户已映射的目标功能键 \(adopted.name)")
            }
            candidateKinds.insert(kind)
        }

        let previousAssignments = registrar.assignments
        let assignments = registrar.configure(kinds: candidateKinds,
                                              occupiedUsages: occupiedDestinations,
                                              preferredCandidates: preferredCandidates)
        let targetEntries = makeEntries(from: assignments)
        if targetEntries.isEmpty {
            if mapper.removeOwned() {
                registrar.unregisterAll()
                setAvailability(true)
            } else {
                registrar.cancelRepeatIfKindNotIn([])
                setAvailability(false, reason: "Limited Access 后端无可用扩展功能键且卸载旧映射失败")
            }
            return
        }

        guard mapper.apply(entries: targetEntries) else {
            log(.error, "Limited Access 后端应用 HID 映射失败，回滚热键注册")
            if !registrar.restore(assignments: previousAssignments) {
                log(.warn, "Limited Access 后端回滚热键注册未完全成功")
            }
            setAvailability(false, reason: "Limited Access 后端应用 HID 映射失败")
            return
        }
        setAvailability(true)
    }

    private func makeEntries(from assignments: [MediaKeyKind: MediaKeyFunctionKey]) -> [HIDKeyMappingEntry] {
        assignments.flatMap { kind, candidate -> [HIDKeyMappingEntry] in
            HIDMediaKeyUsage.sourceUsages(for: kind).map {
                HIDKeyMappingEntry(src: $0, dst: candidate.hidUsage)
            }
        }.sorted { $0.src < $1.src }
    }

    private func setAvailability(_ available: Bool, reason: String? = nil) {
        isAvailable = available
        guard available != lastReportedAvailable else { return }
        lastReportedAvailable = available
        if let reason {
            log(available ? .info : .warn, reason)
        }
        onAvailabilityChanged?()
    }

    // MARK: - 设备热插拔同步

    private func startObservingDevicesIfNeeded() {
        guard !isObservingDevices else { return }
        isObservingDevices = true
        mapper.startObservingDeviceArrival { [weak self] in
            guard let self else { return }
            if Thread.isMainThread {
                self.handleDeviceArrival()
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.handleDeviceArrival()
                }
            }
        }
    }

    private func stopObservingDevicesIfNeeded() {
        guard isObservingDevices else { return }
        isObservingDevices = false
        mapper.stopObservingDeviceArrival()
    }

    private func handleDeviceArrival() {
        let timestamp = now()
        if let lastDeviceReapplyAt {
            let elapsed = timestamp.timeIntervalSince(lastDeviceReapplyAt)
            if elapsed < deviceReapplyMinimumInterval {
                log(.info, "节流窗口内的 HID 设备接入事件，安排尾随重应用")
                scheduleTrailingDeviceReapply(after: deviceReapplyMinimumInterval - elapsed)
                return
            }
        }
        performDeviceReapply(at: timestamp)
    }

    private func scheduleTrailingDeviceReapply(after delay: TimeInterval) {
        guard pendingDeviceReapply == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingDeviceReapply = nil
            self.performDeviceReapply(at: self.now())
        }
        pendingDeviceReapply = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(delay, 0), execute: work)
    }

    private func performDeviceReapply(at timestamp: Date) {
        cancelPendingDeviceReapply()
        lastDeviceReapplyAt = timestamp
        log(.info, "检测到 HID 设备接入，重新应用媒体键映射")
        guard !isSuspended else { return }
        reconcile()
    }

    private func cancelPendingDeviceReapply() {
        pendingDeviceReapply?.cancel()
        pendingDeviceReapply = nil
    }
}
