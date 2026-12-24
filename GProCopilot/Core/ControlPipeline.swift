import Foundation

/// 需要刷新的数据域。
enum RefreshScope: String, Hashable, Sendable {
    case overview
    case picture
    case game
    case source
    case light
    case audio
}

/// 画面连续滑条枚举。
enum PictureSliderKind: Hashable, Sendable {
    case backlight
    case brightness
    case contrast
    case saturation
    case hue
    case sharpness

    var field: MonitorField {
        switch self {
        case .backlight: return .backlight
        case .brightness: return .brightness
        case .contrast: return .contrast
        case .saturation: return .saturation
        case .hue: return .hue
        case .sharpness: return .sharpness
        }
    }

    var range: ClosedRange<Int> {
        self == .backlight ? 1...100 : 0...100
    }

    var jniKey: String? {
        switch self {
        case .backlight: return "g_disp__disp_back_light"
        case .brightness, .contrast, .saturation, .hue, .sharpness: return nil
        }
    }

    var settingsKeys: [String] {
        switch self {
        case .backlight: return ["picture_backlight", "xiaomi_picture_backlight"]
        case .brightness: return ["picture_brightness"]
        case .contrast: return ["picture_contrast"]
        case .saturation: return ["picture_saturation"]
        case .hue: return ["picture_hue"]
        case .sharpness: return ["picture_sharpness"]
        }
    }

    var displayTitle: String {
        switch self {
        case .backlight: return "背光"
        case .brightness: return "亮度"
        case .contrast: return "对比度"
        case .saturation: return "饱和度"
        case .hue: return "色相"
        case .sharpness: return "锐度"
        }
    }
}

/// 游戏辅助项枚举。
enum GameFeatureKind: Hashable, Sendable {
    case dynamicCrosshair
    case scope
    case scopeNight
    case fpsCounter
    case stopwatch
    case timer

    var field: MonitorField {
        switch self {
        case .dynamicCrosshair: return .dynamicCrosshair
        case .scope: return .scope
        case .scopeNight: return .scopeNight
        case .fpsCounter: return .fpsCounter
        case .stopwatch: return .stopwatch
        case .timer: return .timer
        }
    }

    var settingsKey: String {
        switch self {
        case .dynamicCrosshair: return "mt_game_dynamic_ft"
        case .scope: return "mt_game_scope"
        case .scopeNight: return "mt_game_scope_night"
        case .fpsCounter: return "monitor_menu_fps_counter"
        case .stopwatch: return "monitor_menu_stopwatch"
        case .timer: return "monitor_menu_timer"
        }
    }

    var displayTitle: String {
        switch self {
        case .dynamicCrosshair: return "动态准星"
        case .scope: return "狙击镜"
        case .scopeNight: return "狙击镜夜视"
        case .fpsCounter: return "FPS 计数"
        case .stopwatch: return "秒表"
        case .timer: return "定时器"
        }
    }
}

/// DAP 三个细节参数，顺序与显示器 OSD 一致。
enum SoundDapKind: Int, CaseIterable, Sendable {
    case surround
    case dialogue
    case bass

    var field: MonitorField {
        switch self {
        case .surround: return .dapSurround
        case .dialogue: return .dapDialogueEnhance
        case .bass: return .dapBassEnhance
        }
    }

    var protocolKey: String {
        switch self {
        case .surround: return "dapSurround"
        case .dialogue: return "dapDialogueEnhance"
        case .bass: return "dapBassEnhance"
        }
    }

    var displayTitle: String {
        switch self {
        case .surround: return "声场展宽"
        case .dialogue: return "人声增强"
        case .bass: return "低音增强"
        }
    }
}

/// 统一控制管线的拒绝/失败原因。
enum ControlError: Error, LocalizedError, Equatable {
    case notConnected
    case presetExclusive
    case unknownInputSource
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .notConnected: return "显示器未连接"
        case .presetExclusive: return "预设切换进行中"
        case .unknownInputSource: return "无法确定当前输入源"
        case .writeFailed(let msg): return msg
        }
    }
}

/// 管线向外发出的领域事件（供日志、亮度跟随学习、显式 HDR 控光绑定消费）。
enum PipelineEvent: Equatable, Sendable {
    case log(String)
    case deviceBacklightChanged(Int)
    case pictureModeChanged(old: Int?, new: Int)
    case hdrChanged(isHDR: Bool)
    case pictureEditedByUser
    /// 320Hz / 可变刷新事务的过渡窗口（写入 → 回读确认 → 模式补写 → 最终刷新）。
    /// 过渡期内的画面模式瞬态不属于用户切换，显式控光绑定必须忽略。
    case vrrTransitionChanged(isActive: Bool)
}

/// 管理显示器状态、写入闸门与连续控制合并。
/// 字段版本号用于丢弃过期回读，并将失败回滚限定到未被后续写入更新的字段。
actor ControlPipeline {
    let session: MonitorSessionProtocol

    private var _snapshot = MonitorSnapshot.empty
    private var fieldVersions: [MonitorField: UInt64] = [:]
    private var nextVersion: UInt64 = 0
    private var sessionEpoch: UInt64 = 0
    private var isPresetExclusive = false
    private var inFlightRefreshes: Set<RefreshScope> = []

    // 连续控制合并槽与待写保护
    private var coalescedTasks: [MonitorField: Task<Void, Never>] = [:]
    private var coalescedBaselines: [MonitorField: [MonitorField: MonitorValue?]] = [:]
    private var pendingWriteVersions: [MonitorField: UInt64] = [:]
    private var sessionListenerTask: Task<Void, Never>?
    private static let lightFields: Set<MonitorField> = [.lightMode, .lightIllumination, .lightColorTemp, .lightColorValue]
    /// 5 段均衡按 OSD 顺序排列，发送时始终整组下发。
    private static let eqFields: [MonitorField] = [
        .eqBand120, .eqBand500, .eqBand1500, .eqBand4500, .eqBand10000,
    ]
    private static let soundFields: Set<MonitorField> = Set([
        .soundMode, .audioOutputDevice, .dapSurround, .dapDialogueEnhance, .dapBassEnhance,
    ] + eqFields)
    private var confirmedLightValues: [MonitorField: MonitorValue] = [:]
    private var _confirmedControlState = SavedDeviceControlState()
    private var lightWriteInProgress = false
    private var lightWriteWaiters: [CheckedContinuation<Void, Never>] = []
    /// 最近一次背光写入完成时间；用于丢弃松手后迟到的设备广播回声。
    private var lastBacklightWriteAt: Date?
    private let backlightEchoCooldown: TimeInterval
    /// 最近一次音量写入完成时间；用于丢弃拖动/松手瞬间迟到的设备广播回声。
    private var lastVolumeWriteAt: Date?
    private let volumeEchoCooldown: TimeInterval
    /// 音量连续写入的 latest-wins 槽位：同一时刻最多一个在途请求，新值覆盖待发值。
    private var pendingVolumeRequest: VolumeWriteRequest?
    private var nextVolumeRequestID: UInt64 = 0
    /// 音量排空循环代次：旧任务只能清理自己代次的槽位，不能影响新代次的待发请求。
    private var volumeDrainGeneration: UInt64 = 0
    /// `session.setVolume` 的串行闸门：旧的被取消任务仍可能在途，新任务必须等待其返回。
    private var volumeCommitInFlight = false
    private var volumeCommitWaiters: [CheckedContinuation<Void, Never>] = []
    /// 取消静音后的延迟回读任务：固件/Agent 可能异步恢复音量，而 Agent 回声被屏蔽时靠它同步 UI。
    private var unmuteReadbackTask: Task<Void, Never>?
    private var unmuteReadbackToken: UInt64 = 0
    private var unmuteReadbackDelayNanoseconds: UInt64 = 250_000_000

    private struct VolumeWriteRequest {
        let id: UInt64
        let generation: UInt64
        let value: Int
        var unmute: Bool
        let version: UInt64
        let previous: [MonitorField: MonitorValue?]
        let debounceMs: UInt64
    }

    // 硬件写入确认窗口（实测链路重协商约 2–6 秒）。
    private var vrrReadbackTimeoutNanoseconds: UInt64 = 8_000_000_000
    private var vrrPollIntervalNanoseconds: UInt64 = 500_000_000
    private var presetRefreshDelayNanoseconds: UInt64 = 900_000_000
    private var pictureRefreshDelayNanoseconds: UInt64 = 900_000_000
    private var crosshairRetriggerDelayNanoseconds: UInt64 = 450_000_000
    private var vrrPictureRestoreRetryNanoseconds: UInt64 = 2_500_000_000
    private var vrrPictureRestoreTask: Task<Void, Never>?
    /// VRR 过渡期令牌：写入开始到模式补写与最终刷新结束。旧任务只能按 token 关闭自己那一轮。
    private var vrrTransitionToken: UInt64 = 0
    private var nextVRRTransitionToken: UInt64 = 0
    private var isVRRTransitionActive = false
    /// 以最后通知的稳定域为基线，避免过渡中的快照刷新吃掉最终 hdrChanged。
    private var lastNotifiedHDR: Bool?
    /// `lastNotifiedHDR` 是否来自 `video.info` 真实回读；picture_mode 推断值需要二次确认。
    private var lastNotifiedHDRWasConfirmed = false

    func configureVRRReadback(timeoutNanoseconds: UInt64, intervalNanoseconds: UInt64) {
        vrrReadbackTimeoutNanoseconds = timeoutNanoseconds
        vrrPollIntervalNanoseconds = max(intervalNanoseconds, 1_000_000)
    }

    func configurePresetRefreshDelay(_ nanoseconds: UInt64) {
        presetRefreshDelayNanoseconds = nanoseconds
    }

    func configurePictureRefreshDelay(_ nanoseconds: UInt64) {
        pictureRefreshDelayNanoseconds = nanoseconds
    }

    func configureCrosshairRetriggerDelay(_ nanoseconds: UInt64) {
        crosshairRetriggerDelayNanoseconds = nanoseconds
    }

    func configureVRRPictureRestoreRetry(_ nanoseconds: UInt64) {
        vrrPictureRestoreRetryNanoseconds = nanoseconds
    }

    /// 配置取消静音后的延迟回读窗口；单元测试可缩短以覆盖异步回读路径。
    func configureUnmuteReadbackDelay(_ nanoseconds: UInt64) {
        unmuteReadbackDelayNanoseconds = nanoseconds
    }

    private var snapshotSubscribers: [UUID: AsyncStream<MonitorSnapshot>.Continuation] = [:]
    private var eventSubscribers: [UUID: AsyncStream<PipelineEvent>.Continuation] = [:]
    private var confirmedStateSubscribers: [UUID: AsyncStream<SavedDeviceControlState>.Continuation] = [:]

    init(session: MonitorSessionProtocol,
         backlightEchoCooldown: TimeInterval = 0.35,
         volumeEchoCooldown: TimeInterval = 0.35) {
        self.session = session
        self.backlightEchoCooldown = backlightEchoCooldown
        self.volumeEchoCooldown = volumeEchoCooldown
    }

    deinit {
        sessionListenerTask?.cancel()
        vrrPictureRestoreTask?.cancel()
        unmuteReadbackTask?.cancel()
        for task in coalescedTasks.values { task.cancel() }
    }

    private func cancelVRRPictureRestore() {
        vrrPictureRestoreTask?.cancel()
        vrrPictureRestoreTask = nil
    }

    /// 结束任意进行中的 VRR 过渡（新写入接管、断链、切源等路径）。
    private func invalidateVRRTransition() {
        nextVRRTransitionToken &+= 1
        vrrTransitionToken = nextVRRTransitionToken
        guard isVRRTransitionActive else { return }
        isVRRTransitionActive = false
        emit(.vrrTransitionChanged(isActive: false))
    }

    private func beginVRRTransition() -> UInt64 {
        nextVRRTransitionToken &+= 1
        vrrTransitionToken = nextVRRTransitionToken
        isVRRTransitionActive = true
        emit(.vrrTransitionChanged(isActive: true))
        return vrrTransitionToken
    }

    /// 只结束自己那一轮过渡；被新事务接管的旧任务不得关闭新事务的过渡态。
    private func endVRRTransition(_ token: UInt64) {
        guard isVRRTransitionActive, vrrTransitionToken == token else { return }
        isVRRTransitionActive = false
        emit(.vrrTransitionChanged(isActive: false))
    }

    /// 启动对底层会话状态与推送事件的监听。
    func start() async {
        guard sessionListenerTask == nil else { return }
        let stream = await session.subscribe()
        sessionListenerTask = Task { [weak self] in
            for await event in stream {
                guard let self else { break }
                await self.handleSessionEvent(event)
            }
        }
    }

    var snapshot: MonitorSnapshot { _snapshot }
    var confirmedControlState: SavedDeviceControlState { _confirmedControlState }

    func subscribeSnapshots() -> AsyncStream<MonitorSnapshot> {
        let id = UUID()
        let current = _snapshot
        return AsyncStream { continuation in
            snapshotSubscribers[id] = continuation
            continuation.yield(current)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSnapshotSubscriber(id) }
            }
        }
    }

    func subscribeEvents() -> AsyncStream<PipelineEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            eventSubscribers[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeEventSubscriber(id) }
            }
        }
    }

    func subscribeConfirmedControlState() -> AsyncStream<SavedDeviceControlState> {
        let id = UUID()
        let current = _confirmedControlState
        return AsyncStream { continuation in
            confirmedStateSubscribers[id] = continuation
            continuation.yield(current)
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeConfirmedStateSubscriber(id) }
            }
        }
    }

    private func removeSnapshotSubscriber(_ id: UUID) {
        snapshotSubscribers.removeValue(forKey: id)
    }

    private func removeEventSubscriber(_ id: UUID) {
        eventSubscribers.removeValue(forKey: id)
    }

    private func removeConfirmedStateSubscriber(_ id: UUID) {
        confirmedStateSubscribers.removeValue(forKey: id)
    }

    private func emitConfirmedStateIfChanged(_ previous: SavedDeviceControlState) {
        guard _confirmedControlState != previous else { return }
        let current = _confirmedControlState
        for sub in confirmedStateSubscribers.values {
            sub.yield(current)
        }
    }

    private func emitSnapshotIfChanged(_ previous: MonitorSnapshot,
                                       signalDomainRefreshed: Bool = false) {
        let current = _snapshot
        if current != previous {
            for sub in snapshotSubscribers.values {
                sub.yield(current)
            }
        }
        // 过渡快照只更新 UI；最终刷新即使值未变化，也要与最后通知的稳定域比较。
        guard !isVRRTransitionActive else { return }
        // 新 Agent 必须等本轮真实信号回读，不能在最终 PQ 刷新时重放过渡缓存域。
        if (signalDomainRefreshed || current.signalIsHDR == nil),
           (current.signalIsHDR != nil || current.pictureMode != nil) {
            let confirmed = current.signalIsHDR != nil
            // 由 picture_mode 推断的域只是临时值；真实 video.info 回读确认同一域时
            // 仍要再通知一次，否则监听方会漏掉这次确认（绑定写入不会发生）。
            if lastNotifiedHDR != current.isHDR || (confirmed && !lastNotifiedHDRWasConfirmed) {
                lastNotifiedHDR = current.isHDR
                lastNotifiedHDRWasConfirmed = confirmed
                emit(.hdrChanged(isHDR: current.isHDR))
            }
        }
        if previous.pictureMode != current.pictureMode, let newMode = current.pictureMode {
            emit(.pictureModeChanged(old: previous.pictureMode, new: newMode))
        }
    }

    private func emit(_ event: PipelineEvent) {
        for sub in eventSubscribers.values {
            sub.yield(event)
        }
    }

    // MARK: - 会话事件处理

    private func handleSessionEvent(_ event: MonitorSessionEvent) async {
        switch event {
        case .stateChanged(let state):
            switch state {
            case .disconnected, .failed:
                sessionEpoch &+= 1
                cancelVRRPictureRestore()
                invalidateVRRTransition()
                fieldVersions.removeAll()
                cancelAllCoalesced()
                confirmedLightValues.removeAll()
                lastBacklightWriteAt = nil
                lastVolumeWriteAt = nil
                let previousConfirmed = _confirmedControlState
                _confirmedControlState = SavedDeviceControlState()
                emitConfirmedStateIfChanged(previousConfirmed)
                let prev = _snapshot
                _snapshot = .empty
                lastNotifiedHDR = nil
                lastNotifiedHDRWasConfirmed = false
                emitSnapshotIfChanged(prev)
            case .connecting, .connected:
                break
            }
        case .deviceState(let deviceState, let source):
            let capturedVersions = fieldVersions
            let epoch = sessionEpoch
            // 背光写入后短时间内（或 Agent 自身回声）不采纳广播值，
            // 避免拖动中间态的迟到数据包把已确认的背光顶回旧值。
            let backlightEchoSuppressed: Bool = {
                if source == "agent" { return true }
                guard let lastBacklightWriteAt else { return false }
                return Date().timeIntervalSince(lastBacklightWriteAt) < backlightEchoCooldown
            }()
            let volumeEchoSuppressed: Bool = {
                if source == "agent" { return true }
                guard let lastVolumeWriteAt else { return false }
                return Date().timeIntervalSince(lastVolumeWriteAt) < volumeEchoCooldown
            }()
            var updates: [MonitorField: MonitorValue] = [:]
            if !volumeEchoSuppressed, let v = deviceState.volume {
                updates[.volume] = .int(v)
            }
            if let m = deviceState.muted { updates[.muted] = .bool(m) }
            if !backlightEchoSuppressed,
               let b = deviceState.backlight, (1...100).contains(b) {
                updates[.backlight] = .int(b)
            }
            applyReadback(updates, expectedVersions: capturedVersions, epoch: epoch)
            if !backlightEchoSuppressed,
               let b = deviceState.backlight, source == "device",
               pendingWriteVersions[.backlight] == nil {
                emit(.deviceBacklightChanged(b))
            }
        }
    }

    // MARK: - 统一写闸门 & 版本号机制

    /// 纯网络控制：只要 TCP 会话已连接就允许写入，不要求显示器通过线缆挂载到本机。
    /// 线缆挂载状态仅用于内建屏亮度跟随、系统 HDR 与媒体键屏幕匹配。
    func validateWriteGate(bypassPresetLock: Bool = false) async throws {
        guard await session.state.isConnected else {
            throw ControlError.notConnected
        }
        if isPresetExclusive && !bypassPresetLock {
            throw ControlError.presetExclusive
        }
    }

    private func bumpVersion(for fields: [MonitorField]) -> (UInt64, [MonitorField: MonitorValue?]) {
        nextVersion &+= 1
        let ver = nextVersion
        var previous: [MonitorField: MonitorValue?] = [:]
        for field in fields {
            previous[field] = _snapshot[field]
            fieldVersions[field] = ver
        }
        return (ver, previous)
    }

    private func applyOptimistic(_ updates: [MonitorField: MonitorValue], notify: Bool = true) {
        let prev = _snapshot
        for (field, value) in updates {
            _snapshot[field] = value
        }
        if notify {
            emitSnapshotIfChanged(prev, signalDomainRefreshed: updates[.signalIsHDR] != nil)
        }
    }

    private func rollback(_ previous: [MonitorField: MonitorValue?], version: UInt64) {
        let prev = _snapshot
        for (field, oldVal) in previous {
            guard fieldVersions[field] == version else { continue }
            _snapshot[field] = oldVal
        }
        emitSnapshotIfChanged(prev)
    }

    private func beginCoalesced(key: MonitorField,
                                fields: [MonitorField]) -> (UInt64, [MonitorField: MonitorValue?]) {
        nextVersion &+= 1
        let ver = nextVersion
        let baseline: [MonitorField: MonitorValue?]
        if let existing = coalescedBaselines[key] {
            baseline = existing
        } else {
            var captured: [MonitorField: MonitorValue?] = [:]
            for field in fields {
                captured[field] = _snapshot[field]
            }
            coalescedBaselines[key] = captured
            baseline = captured
        }
        for field in fields {
            fieldVersions[field] = ver
            pendingWriteVersions[field] = ver
        }
        return (ver, baseline)
    }

    private func finishCoalesced(key: MonitorField, fields: [MonitorField], version: UInt64) {
        for field in fields {
            if pendingWriteVersions[field] == version {
                pendingWriteVersions.removeValue(forKey: field)
            }
        }
        if fieldVersions[key] == version {
            coalescedBaselines.removeValue(forKey: key)
            coalescedTasks.removeValue(forKey: key)
        }
    }

    private func applyReadback(_ updates: [MonitorField: MonitorValue],
                               expectedVersions: [MonitorField: UInt64],
                               epoch: UInt64? = nil,
                               allowPendingForVersion: UInt64? = nil) {
        if let epoch, epoch != sessionEpoch { return }
        let prev = _snapshot
        let prevConfirmed = _confirmedControlState
        var signalDomainRefreshed = false
        for (field, value) in updates {
            guard fieldVersions[field] == expectedVersions[field] else { continue }
            if let pendingVer = pendingWriteVersions[field], pendingVer != allowPendingForVersion {
                continue
            }
            _snapshot[field] = value
            if field == .signalIsHDR { signalDomainRefreshed = true }
            if Self.lightFields.contains(field) { confirmedLightValues[field] = value }
            recordConfirmedControlField(field, value: value)
        }
        emitSnapshotIfChanged(prev, signalDomainRefreshed: signalDomainRefreshed)
        emitConfirmedStateIfChanged(prevConfirmed)
    }

    private func soundUpdates(_ state: SoundEffectState) -> [MonitorField: MonitorValue] {
        var updates: [MonitorField: MonitorValue] = [
            .soundMode: .int(state.activeModeId),
            .audioOutputDevice: .int(state.outputDevice),
            .dapSurround: .int(state.dapSurround),
            .dapDialogueEnhance: .int(state.dapDialogueEnhance),
            .dapBassEnhance: .int(state.dapBassEnhance),
        ]
        for (index, field) in Self.eqFields.enumerated() where index < state.eqLevels.count {
            updates[field] = .int(state.eqLevels[index])
        }
        return updates
    }

    private func recordConfirmedControlField(_ field: MonitorField, value: MonitorValue) {        switch field {
        case .backlight:
            if let v = value.intValue, (1...100).contains(v) { _confirmedControlState.backlight = v }
        case .volume:
            if let v = value.intValue, (0...100).contains(v) { _confirmedControlState.volume = v }
        case .muted:
            if let m = value.boolValue { _confirmedControlState.muted = m }
        default:
            break
        }
    }

    private func cancelUnmuteReadback() {
        unmuteReadbackToken &+= 1
        unmuteReadbackTask?.cancel()
        unmuteReadbackTask = nil
    }

    private func cancelAllCoalesced() {
        volumeDrainGeneration &+= 1
        cancelUnmuteReadback()
        for task in coalescedTasks.values { task.cancel() }
        coalescedTasks.removeAll()
        coalescedBaselines.removeAll()
        pendingWriteVersions.removeAll()
        pendingVolumeRequest = nil
    }

    // MARK: - 刷新读取

    func refresh(_ scope: RefreshScope) async {
        guard await session.state.isConnected else { return }
        guard !inFlightRefreshes.contains(scope) else { return }
        inFlightRefreshes.insert(scope)
        defer { inFlightRefreshes.remove(scope) }

        let startVersions = fieldVersions
        let startEpoch = sessionEpoch
        let caps = await session.state.capabilities

        do {
            switch scope {
            case .audio:
                if caps.soundEffect {
                    async let stateFetch = session.fetchState()
                    async let soundFetch = session.soundEffectGet()
                    let st = try await stateFetch
                    var updates: [MonitorField: MonitorValue] = [:]
                    if let v = st.volume { updates[.volume] = .int(v) }
                    if let m = st.muted { updates[.muted] = .bool(m) }
                    if let b = st.backlight { updates[.backlight] = .int(b) }
                    applyReadback(updates, expectedVersions: startVersions, epoch: startEpoch)
                    let sound = try await soundFetch
                    applyReadback(soundUpdates(sound),
                                  expectedVersions: startVersions, epoch: startEpoch)
                } else {
                    let st = try await session.fetchState()
                    var updates: [MonitorField: MonitorValue] = [:]
                    if let v = st.volume { updates[.volume] = .int(v) }
                    if let m = st.muted { updates[.muted] = .bool(m) }
                    if let b = st.backlight { updates[.backlight] = .int(b) }
                    applyReadback(updates, expectedVersions: startVersions, epoch: startEpoch)
                }

            case .overview:
                let raw = try await session.getSettings(MonitorHardwareSpec.settingsKeys(for: .overview))
                applyReadback(MonitorCodec.decodeSettings(raw),
                              expectedVersions: startVersions, epoch: startEpoch)
                if caps.jniRead {
                    let rawJni = try await session.jniBatchGet(MonitorHardwareSpec.jniKeys(for: .overview))
                    applyReadback(MonitorCodec.decodeJni(rawJni, source: _snapshot.inputSource),
                                  expectedVersions: startVersions, epoch: startEpoch)
                }
                if let st = try? await session.fetchState() {
                    var updates: [MonitorField: MonitorValue] = [:]
                    if let v = st.volume { updates[.volume] = .int(v) }
                    if let m = st.muted { updates[.muted] = .bool(m) }
                    if let b = st.backlight { updates[.backlight] = .int(b) }
                    applyReadback(updates, expectedVersions: startVersions, epoch: startEpoch)
                }
                await refreshSignalDomain(caps, startVersions: startVersions, epoch: startEpoch)

            case .picture:
                // USB-C 控件位于显示页；System 回读独立于后续 Global/JNI 画质读取。
                if caps.systemSettings {
                    do {
                        let systemRaw = try await session.getSettings(
                            MonitorHardwareSpec.sourceSystemSettingsKeys, namespace: "system")
                        applyReadback(MonitorCodec.decodeSystemSettings(systemRaw),
                                      expectedVersions: startVersions, epoch: startEpoch)
                    } catch {
                        emit(.log("刷新 USB-C 设置失败：\(error.localizedDescription)"))
                    }
                }
                let rawSettings = try await session.getSettings(MonitorHardwareSpec.settingsKeys(for: .picture))
                applyReadback(MonitorCodec.decodeSettings(rawSettings),
                              expectedVersions: startVersions, epoch: startEpoch)
                if caps.jniRead {
                    let rawJni = try await session.jniBatchGet(MonitorHardwareSpec.jniKeys(for: .picture))
                    applyReadback(MonitorCodec.decodeJni(rawJni, source: _snapshot.inputSource),
                                  expectedVersions: startVersions, epoch: startEpoch)
                }
                await refreshSignalDomain(caps, startVersions: startVersions, epoch: startEpoch)

            case .game:
                let rawSettings = try await session.getSettings(MonitorHardwareSpec.settingsKeys(for: .game))
                let decoded = MonitorCodec.decodeSettings(rawSettings)
                applyReadback(decoded, expectedVersions: startVersions, epoch: startEpoch)
                let sourceInt = decoded[.inputSource]?.intValue ?? _snapshot.inputSource
                if caps.jniRead, let sourceInt {
                    let sourceStr = String(sourceInt)
                    let jniKeys = [
                        MonitorInputPlan.mode320Key(source: sourceStr),
                        MonitorInputPlan.freesyncKey(source: sourceStr),
                        "g_video__preset_picture_mode",
                    ].compactMap { $0 }
                    if !jniKeys.isEmpty {
                        let rawJni = try await session.jniBatchGet(jniKeys)
                        applyReadback(MonitorCodec.decodeJni(rawJni, source: sourceInt),
                                      expectedVersions: startVersions, epoch: startEpoch)
                    }
                }
                await refreshSignalDomain(caps, startVersions: startVersions, epoch: startEpoch)

            case .source:
                let raw = try await session.getSettings(MonitorHardwareSpec.settingsKeys(for: .source))
                applyReadback(MonitorCodec.decodeSettings(raw),
                              expectedVersions: startVersions, epoch: startEpoch)
                if caps.systemSettings {
                    let systemRaw = try await session.getSettings(
                        MonitorHardwareSpec.sourceSystemSettingsKeys, namespace: "system")
                    applyReadback(MonitorCodec.decodeSystemSettings(systemRaw),
                                  expectedVersions: startVersions, epoch: startEpoch)
                }
                if let state = try? await session.fetchState(includeDesktop: true),
                   let desktop = state.desktopActive {
                    applyReadback([.isDesktopSource: .bool(desktop)],
                                  expectedVersions: startVersions, epoch: startEpoch)
                }

            case .light:
                let raw = try await session.getSettings(MonitorHardwareSpec.settingsKeys(for: .light))
                applyReadback(MonitorCodec.decodeSettings(raw),
                              expectedVersions: startVersions, epoch: startEpoch)
            }
        } catch {
            emit(.log("刷新 \(scope.rawValue) 失败：\(error.localizedDescription)"))
        }
    }

    /// 同步输入信号真实 HDR 域。只有声明了 videoSignal 的 Agent 才查询；
    /// 失败时只记日志，不影响同一次刷新里的其它字段。
    private func refreshSignalDomain(_ caps: MonitorCapabilities,
                                     startVersions: [MonitorField: UInt64],
                                     epoch: UInt64) async {
        guard caps.videoSignal else { return }
        do {
            let info = try await session.videoSignalInfo()
            applyReadback([.signalIsHDR: .bool(info.isHDR)],
                          expectedVersions: startVersions, epoch: epoch)
        } catch {
            emit(.log("刷新 信号域失败：\(error.localizedDescription)"))
        }
    }

    // MARK: - 音量 / 静音（支持 Coalescing）

    func setVolume(_ value: Int, debounceMs: UInt64 = 0,
                   notifySnapshot: Bool = true) async throws {
        try await validateWriteGate()
        cancelUnmuteReadback()
        let clamped = min(max(value, 0), 100)
        // 合并窗口内后续写入看不到首次的静音状态：乐观更新已把 muted 置为 false，
        // 必须沿用基线，否则最终提交会丢掉“拖动音量即取消静音”的意图。
        var wasMuted = _snapshot.muted == true
        if let baseline = coalescedBaselines[.volume],
           let baselineMuted = baseline[.muted] ?? nil {
            wasMuted = baselineMuted.boolValue == true
        }
        let (ver, prev) = beginCoalesced(key: .volume, fields: [.volume, .muted])
        applyOptimistic([.volume: .int(clamped), .muted: .bool(false)],
                        notify: notifySnapshot)

        let task: Task<Void, Never>
        let generation: UInt64
        if let existing = coalescedTasks[.volume] {
            generation = volumeDrainGeneration
            task = existing
        } else {
            volumeDrainGeneration &+= 1
            generation = volumeDrainGeneration
            let drain = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.drainVolumeRequests(generation: generation)
            }
            coalescedTasks[.volume] = drain
            task = drain
        }
        nextVolumeRequestID &+= 1
        pendingVolumeRequest = VolumeWriteRequest(
            id: nextVolumeRequestID,
            generation: generation,
            value: clamped,
            unmute: wasMuted,
            version: ver,
            previous: prev,
            debounceMs: debounceMs)
        if debounceMs == 0 {
            await task.value
        }
    }

    /// latest-wins 排空循环：同一时刻只保留一个在途 `volume.set`，
    /// 期间到达的新值覆盖待发槽位；松手提交（debounce 40ms）作为最新槽位必定最后发出。
    private func drainVolumeRequests(generation: UInt64) async {
        while !Task.isCancelled {
            guard let request = pendingVolumeRequest, request.generation == generation else { break }
            if request.debounceMs > 0 {
                try? await Task.sleep(nanoseconds: request.debounceMs * 1_000_000)
                if Task.isCancelled { break }
                // 等待期间有新值覆盖槽位时，按最新请求重新计算防抖窗口。
                guard let latest = pendingVolumeRequest,
                      latest.id == request.id,
                      latest.generation == generation else { continue }
            }
            // 等待在途写入完成后才从槽位取最新值，保证等待期间的更新可以 latest-wins 覆盖。
            await acquireVolumeCommitSlot()
            if Task.isCancelled {
                releaseVolumeCommitSlot()
                break
            }
            guard let current = pendingVolumeRequest,
                  current.generation == generation else {
                releaseVolumeCommitSlot()
                break
            }
            pendingVolumeRequest = nil
            await commitVolume(current.value, unmute: current.unmute,
                               version: current.version, previous: current.previous,
                               generation: generation)
            releaseVolumeCommitSlot()
        }
        if Task.isCancelled, pendingVolumeRequest?.generation == generation {
            pendingVolumeRequest = nil
        }
        // 只有当前代次的排空任务才能移除表项，旧任务不得清掉新代次任务。
        if volumeDrainGeneration == generation {
            coalescedTasks.removeValue(forKey: .volume)
        }
    }

    private func acquireVolumeCommitSlot() async {
        if !volumeCommitInFlight {
            volumeCommitInFlight = true
            return
        }
        await withCheckedContinuation { continuation in
            volumeCommitWaiters.append(continuation)
        }
    }

    private func releaseVolumeCommitSlot() {
        if volumeCommitWaiters.isEmpty {
            volumeCommitInFlight = false
        } else {
            let next = volumeCommitWaiters.removeFirst()
            next.resume()
        }
    }

    private func commitVolume(_ value: Int, unmute: Bool,
                              version: UInt64, previous: [MonitorField: MonitorValue?],
                              generation: UInt64) async {
        defer { finishCoalesced(key: .volume, fields: [.volume, .muted], version: version) }
        do {
            try await validateWriteGate()
            let confirmed = try await session.setVolume(value, unmute: unmute)
            lastVolumeWriteAt = Date()
            // 首次写入已取消静音后，同批待发与后续连续拖动只需更新音量值。
            // 仅同代次请求可以继承 unmute 结果；setMuted/断连后的新代次不得被旧写入改写。
            if unmute, pendingVolumeRequest?.generation == generation {
                if var pending = pendingVolumeRequest {
                    pending.unmute = false
                    pendingVolumeRequest = pending
                }
                if var baseline = coalescedBaselines[.volume] {
                    baseline[.muted] = .bool(false)
                    coalescedBaselines[.volume] = baseline
                }
            }
            var updates: [MonitorField: MonitorValue] = [.volume: .int(confirmed.volume ?? value)]
            if let m = confirmed.muted { updates[.muted] = .bool(m) }
            applyReadback(updates,
                          expectedVersions: [.volume: version, .muted: version],
                          allowPendingForVersion: version)
        } catch {
            rollback(previous, version: version)
            emit(.log("音量写入失败：\(error.localizedDescription)"))
        }
    }

    func setMuted(_ muted: Bool) async throws {
        try await validateWriteGate()
        cancelUnmuteReadback()
        // 同步递增 muted 与 volume 版本：既让确认体/延迟回读可以更新音量，
        // 又让取消静音之前发起的慢 refresh(.audio) 因版本过期而被丢弃。
        let capturedEpoch = sessionEpoch
        volumeDrainGeneration &+= 1
        coalescedTasks[.volume]?.cancel()
        coalescedTasks.removeValue(forKey: .volume)
        coalescedBaselines.removeValue(forKey: .volume)
        pendingWriteVersions.removeValue(forKey: .volume)
        pendingWriteVersions.removeValue(forKey: .muted)
        pendingVolumeRequest = nil
        let (ver, prev) = bumpVersion(for: [.muted, .volume])
        // 取消静音且当前音量为 0：跳过乐观写入，避免在 Agent 首包返回前
        // 发出 (muted: false, volume: 0) 的中间态闪烁。
        if muted || (_snapshot.volume ?? 0) > 0 {
            applyOptimistic([.muted: .bool(muted)])
        }
        do {
            let confirmed = try await session.setMuted(muted)
            var updates: [MonitorField: MonitorValue] = [:]
            if let m = confirmed.muted { updates[.muted] = .bool(m) }
            if let v = confirmed.volume { updates[.volume] = .int(v) }
            if !updates.isEmpty {
                applyReadback(updates,
                              expectedVersions: [.muted: ver, .volume: ver],
                              epoch: capturedEpoch)
            }
            if muted == false {
                scheduleUnmuteReadback(epoch: capturedEpoch,
                                       mutedVersion: ver,
                                       volumeVersion: ver)
            }
        } catch {
            rollback(prev, version: ver)
            emit(.log("静音写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    private func scheduleUnmuteReadback(epoch: UInt64,
                                        mutedVersion: UInt64,
                                        volumeVersion: UInt64) {
        let delay = unmuteReadbackDelayNanoseconds
        unmuteReadbackToken &+= 1
        let token = unmuteReadbackToken
        unmuteReadbackTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard let self else { return }
            await self.runUnmuteReadback(epoch: epoch,
                                         mutedVersion: mutedVersion,
                                         volumeVersion: volumeVersion)
            await self.finishUnmuteReadback(token: token)
        }
    }

    private func finishUnmuteReadback(token: UInt64) {
        guard unmuteReadbackToken == token else { return }
        unmuteReadbackTask = nil
    }

    private func isUnmuteReadbackCurrent(epoch: UInt64,
                                         mutedVersion: UInt64,
                                         volumeVersion: UInt64) -> Bool {
        !Task.isCancelled
            && sessionEpoch == epoch
            && fieldVersions[.muted] == mutedVersion
            && fieldVersions[.volume] == volumeVersion
    }

    private func runUnmuteReadback(epoch: UInt64,
                                   mutedVersion: UInt64,
                                   volumeVersion: UInt64) async {
        guard isUnmuteReadbackCurrent(epoch: epoch,
                                      mutedVersion: mutedVersion,
                                      volumeVersion: volumeVersion) else { return }
        guard let state = try? await session.fetchState() else { return }
        guard isUnmuteReadbackCurrent(epoch: epoch,
                                      mutedVersion: mutedVersion,
                                      volumeVersion: volumeVersion) else { return }
        var updates: [MonitorField: MonitorValue] = [:]
        if let volume = state.volume { updates[.volume] = .int(volume) }
        if let muted = state.muted { updates[.muted] = .bool(muted) }
        guard !updates.isEmpty else { return }
        applyReadback(updates,
                      expectedVersions: [.muted: mutedVersion, .volume: volumeVersion],
                      epoch: epoch)
    }

    // MARK: - 声音与 USB-C

    func setSoundMode(_ modeId: Int) async throws {
        try await validateWriteGate()
        guard [0, 1, 2, 3, 4, 100].contains(modeId) else {
            throw ControlError.writeFailed("不支持的声音模式")
        }
        let (ver, prev) = bumpVersion(for: [.soundMode])
        applyOptimistic([.soundMode: .int(modeId)])
        let captured = fieldVersions
        do {
            let state = try await session.soundEffectSet(["modeId": modeId])
            applyReadback(soundUpdates(state), expectedVersions: captured, epoch: sessionEpoch)
        } catch {
            rollback(prev, version: ver)
            emit(.log("音效模式写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    func setAudioOutputDevice(_ device: Int) async throws {
        try await validateWriteGate()
        guard [0, 5, 8].contains(device) else {
            throw ControlError.writeFailed("不支持的音频输出设备")
        }
        let (ver, prev) = bumpVersion(for: [.audioOutputDevice])
        applyOptimistic([.audioOutputDevice: .int(device)])
        let captured = fieldVersions
        do {
            let state = try await session.soundEffectSet(["outputDevice": device])
            applyReadback(soundUpdates(state), expectedVersions: captured, epoch: sessionEpoch)
        } catch {
            rollback(prev, version: ver)
            emit(.log("音频输出写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    func setDapParam(_ kind: SoundDapKind, value: Int, debounceMs: UInt64 = 120) async throws {
        try await validateWriteGate()
        let clamped = min(max(value, 0), 10)
        let field = kind.field
        let (ver, prev) = beginCoalesced(key: field, fields: [field])
        applyOptimistic([field: .int(clamped)])

        coalescedTasks[field]?.cancel()
        let task = Task { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(nanoseconds: debounceMs * 1_000_000)
            }
            guard !Task.isCancelled, let self else { return }
            await self.commitDap(kind, value: clamped, version: ver, previous: prev)
        }
        coalescedTasks[field] = task
        if debounceMs == 0 {
            await task.value
        }
    }

    private func commitDap(_ kind: SoundDapKind, value: Int, version: UInt64,
                           previous: [MonitorField: MonitorValue?]) async {
        let field = kind.field
        defer { finishCoalesced(key: field, fields: [field], version: version) }
        do {
            try await validateWriteGate()
            let captured = fieldVersions
            let state = try await session.soundEffectSet([kind.protocolKey: value])
            applyReadback(soundUpdates(state), expectedVersions: captured,
                          epoch: sessionEpoch, allowPendingForVersion: version)
        } catch {
            rollback(previous, version: version)
            emit(.log("\(kind.displayTitle)写入失败：\(error.localizedDescription)"))
        }
    }

    func setEqualizerBand(index: Int, value: Int, debounceMs: UInt64 = 150) async throws {
        guard Self.eqFields.indices.contains(index) else {
            throw ControlError.writeFailed("均衡器频段超出范围")
        }
        try await validateWriteGate()
        let clamped = min(max(value, -10), 10)
        let field = Self.eqFields[index]
        let (ver, prev) = beginCoalesced(key: .eqBand120, fields: Self.eqFields)
        applyOptimistic([field: .int(clamped)])

        coalescedTasks[.eqBand120]?.cancel()
        let task = Task { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(nanoseconds: debounceMs * 1_000_000)
            }
            guard !Task.isCancelled, let self else { return }
            await self.commitEqualizer(version: ver, previous: prev)
        }
        coalescedTasks[.eqBand120] = task
        if debounceMs == 0 {
            await task.value
        }
    }

    func resetEqualizer() async throws {
        try await validateWriteGate()
        let (ver, prev) = beginCoalesced(key: .eqBand120, fields: Self.eqFields)
        var zeros: [MonitorField: MonitorValue] = [:]
        for field in Self.eqFields { zeros[field] = .int(0) }
        applyOptimistic(zeros)
        coalescedTasks[.eqBand120]?.cancel()
        coalescedTasks[.eqBand120] = nil
        await commitEqualizer(version: ver, previous: prev)
    }

    private func commitEqualizer(version: UInt64, previous: [MonitorField: MonitorValue?]) async {
        defer { finishCoalesced(key: .eqBand120, fields: Self.eqFields, version: version) }
        do {
            try await validateWriteGate()
            let levels = Self.eqFields.map { max(-10, min(10, _snapshot[$0]?.intValue ?? 0)) }
            let captured = fieldVersions
            let state = try await session.soundEffectSet(["eqLevels": levels])
            applyReadback(soundUpdates(state), expectedVersions: captured,
                          epoch: sessionEpoch, allowPendingForVersion: version)
        } catch {
            rollback(previous, version: version)
            emit(.log("均衡器写入失败：\(error.localizedDescription)"))
        }
    }

    func setUsbCType(_ value: Int) async throws {
        try await validateWriteGate()
        guard [3, 4].contains(value) else {
            throw ControlError.writeFailed("不支持的 USB-C 传输速率")
        }
        let (ver, prev) = bumpVersion(for: [.usbCType])
        applyOptimistic([.usbCType: .int(value)])
        do {
            try await session.usbCSet(usbCType: value, usbPowerSupply: nil)
            await refresh(.source)
        } catch {
            rollback(prev, version: ver)
            emit(.log("USB-C 传输速率写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    func setUsbPowerSupply(_ value: Int) async throws {
        try await validateWriteGate()
        guard [5, 6, 7].contains(value) else {
            throw ControlError.writeFailed("不支持的 USB-C 充电设置")
        }
        let (ver, prev) = bumpVersion(for: [.usbPowerSupply])
        applyOptimistic([.usbPowerSupply: .int(value)])
        do {
            try await session.usbCSet(usbCType: nil, usbPowerSupply: value)
            await refresh(.source)
        } catch {
            rollback(prev, version: ver)
            emit(.log("USB-C 充电设置写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    // MARK: - 画质扩展

    private func commitPictureExtension(_ field: MonitorField, jniKey: String,
                                        settingsKey: String, value: Int,
                                        optimisticValue: Int? = nil,
                                        label: String) async throws {
        try await validateWriteGate()
        let (ver, prev) = bumpVersion(for: [field])
        applyOptimistic([field: .int(optimisticValue ?? value)])
        do {
            try await session.jniSet(jniKey, value: value, upd: 3)
            try? await session.setSetting(settingsKey, value: String(value))
            try? await session.refreshPq()
            emit(.pictureEditedByUser)
        } catch {
            rollback(prev, version: ver)
            emit(.log("\(label)写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    func setLowBlueLight(_ value: Int) async throws {
        try await commitPictureExtension(
            .lowBlueLight,
            jniKey: "g_video__vid_blue_light",
            settingsKey: "picture_blue_light",
            value: min(max(value, 0), 100),
            label: "低蓝光")
    }

    func setGamma(_ value: Int) async throws {
        try await commitPictureExtension(
            .gamma,
            jniKey: "g_video__vid_gamma_mode",
            settingsKey: "picture_gamma_mode",
            value: min(max(value, 0), 1),
            label: "Gamma")
    }

    func setGammaOffset(_ value: Int) async throws {
        let clamped = min(max(value, -4), 4)
        guard let raw = MonitorHardwareSpec.gammaOffsetToMtk[clamped] else {
            throw ControlError.writeFailed("不支持的 Gamma 偏移值")
        }
        try await commitPictureExtension(
            .gammaOffset,
            jniKey: "g_disp__disp_gamma",
            settingsKey: "picture_gamma",
            value: raw,
            optimisticValue: clamped,
            label: "Gamma 偏移")
    }

    func setBlackStretch(_ value: Int) async throws {
        try await commitPictureExtension(
            .blackStretch,
            jniKey: "g_video__vid_black_stretch",
            settingsKey: "picture_black_stretch",
            value: min(max(value, 0), 3),
            label: "黑色延伸")
    }

    func setHdmiRgbRange(_ value: Int) async throws {
        try await commitPictureExtension(
            .hdmiRgbRange,
            jniKey: "g_fusion_picture__hdmi_rgb_range",
            settingsKey: "tv_picture_video_hdmi_rgb_range",
            value: min(max(value, 0), 1),
            label: "HDMI RGB 范围")
    }

    // MARK: - 背光与画面滑条（统一 Coalescing）

    func setBacklight(_ value: Int, rampDurationMs: Int? = nil, debounceMs: UInt64 = 0,
                      userInitiated: Bool = true,
                      notifySnapshot: Bool = true) async throws {
        try await validateWriteGate()
        let clamped = min(max(value, 1), 100)
        let (ver, prev) = beginCoalesced(key: .backlight, fields: [.backlight])
        applyOptimistic([.backlight: .int(clamped)], notify: notifySnapshot)

        coalescedTasks[.backlight]?.cancel()
        if debounceMs == 0 {
            coalescedTasks.removeValue(forKey: .backlight)
            try await commitBacklight(clamped, rampDurationMs: rampDurationMs,
                                      version: ver, previous: prev, userInitiated: userInitiated)
            return
        }
        let task = Task { [weak self] in
            try? await Task.sleep(nanoseconds: debounceMs * 1_000_000)
            guard !Task.isCancelled, let self else { return }
            try? await self.commitBacklight(clamped, rampDurationMs: rampDurationMs,
                                           version: ver, previous: prev, userInitiated: userInitiated)
        }
        coalescedTasks[.backlight] = task
    }

    private func commitBacklight(_ value: Int, rampDurationMs: Int?,
                                 version: UInt64, previous: [MonitorField: MonitorValue?],
                                 userInitiated: Bool) async throws {
        defer { finishCoalesced(key: .backlight, fields: [.backlight], version: version) }
        do {
            try await validateWriteGate()
            let caps = await session.state.capabilities
            if let ms = rampDurationMs, ms > 0, caps.backlightRamp {
                try await session.rampBacklight(to: value, durationMs: ms)
            } else {
                _ = try await session.setBacklight(value)
            }
            lastBacklightWriteAt = Date()
            if fieldVersions[.backlight] == version {
                let previousConfirmed = _confirmedControlState
                _confirmedControlState.backlight = value
                emitConfirmedStateIfChanged(previousConfirmed)
            }
            if userInitiated { emit(.pictureEditedByUser) }
        } catch {
            rollback(previous, version: version)
            emit(.log("背光写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    func setSlider(_ kind: PictureSliderKind, value: Int,
                   rampDurationMs: Int? = nil, debounceMs: UInt64 = 0,
                   notifySnapshot: Bool = true) async throws {
        if kind == .backlight {
            try await setBacklight(value, rampDurationMs: rampDurationMs,
                                   debounceMs: debounceMs, userInitiated: true,
                                   notifySnapshot: notifySnapshot)
            return
        }
        try await validateWriteGate()
        let clamped = min(max(value, kind.range.lowerBound), kind.range.upperBound)
        let field = kind.field
        let (ver, prev) = beginCoalesced(key: field, fields: [field])
        applyOptimistic([field: .int(clamped)], notify: notifySnapshot)

        coalescedTasks[field]?.cancel()
        let task = Task { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(nanoseconds: debounceMs * 1_000_000)
            }
            guard !Task.isCancelled, let self else { return }
            await self.commitSlider(kind, value: clamped, version: ver, previous: prev)
        }
        coalescedTasks[field] = task
        if debounceMs == 0 {
            await task.value
        }
    }

    private func commitSlider(_ kind: PictureSliderKind, value: Int,
                              version: UInt64, previous: [MonitorField: MonitorValue?]) async {
        let field = kind.field
        defer { finishCoalesced(key: field, fields: [field], version: version) }
        do {
            try await validateWriteGate()
            if let jniKey = kind.jniKey {
                try await session.jniSet(jniKey, value: value, upd: 3)
                for key in kind.settingsKeys {
                    try? await session.setSetting(key, value: String(value))
                }
                try? await session.refreshPq()
            } else {
                for key in kind.settingsKeys {
                    try await session.setSetting(key, value: String(value))
                }
            }
            emit(.pictureEditedByUser)
        } catch {
            rollback(previous, version: version)
            emit(.log("\(kind.displayTitle)写入失败：\(error.localizedDescription)"))
        }
    }

    // MARK: - 画面离散选项

    func setPictureMode(_ mode: Int) async throws {
        cancelVRRPictureRestore()
        invalidateVRRTransition()
        let request = pictureControlContext(token: vrrTransitionToken)
        try await validateWriteGate()
        guard isPictureControlContextValid(request) else { return }
        guard let mtk = MonitorHardwareSpec.pictureModeToMtk[mode] else {
            throw ControlError.writeFailed("不支持的画面模式：\(mode)")
        }
        // 画面模式属于 HDR / SDR 两个独立域；信号域已变化时禁止跨域写入。
        let actualHDR = await currentSignalIsHDR()
        guard isPictureControlContextValid(request) else { return }
        if let actualHDR {
            syncSignalDomainReadback(actualHDR)
            let targetHDR = MonitorHardwareSpec.isHDRPictureMode(mode)
            if actualHDR != targetHDR {
                throw ControlError.writeFailed(
                    "当前输入信号为 \(actualHDR ? "HDR" : "SDR")，不能切换到 \(targetHDR ? "HDR" : "SDR") 画面模式")
            }
        }
        let (ver, prev) = bumpVersion(for: [.pictureMode])
        let context = pictureControlContext(token: vrrTransitionToken)
        applyOptimistic([.pictureMode: .int(mode)])
        do {
            try await session.jniSet("g_video__picture_mode", value: mtk, upd: 3)
            guard isPictureControlContextValid(context) else { return }
            try? await session.setSetting("picture_mode", value: String(mtk))
            guard isPictureControlContextValid(context) else { return }
            try? await session.refreshPq()
            guard isPictureControlContextValid(context) else { return }
            emit(.pictureEditedByUser)
            schedulePictureRefresh()
        } catch {
            guard isPictureControlContextValid(context) else { return }
            rollback(prev, version: ver)
            emit(.log("模式写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    /// picture_mode 会触发固件整套重置联动参数，稍后回读一次把背光/锐度/饱和度同步回来。
    private func schedulePictureRefresh() {
        Task { [weak self] in
            if let delay = await self?.pictureRefreshDelayNanoseconds, delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard !Task.isCancelled, let self else { return }
            await self.refresh(.picture)
        }
    }

    func setColorTemp(_ uiValue: Int) async throws {
        try await validateWriteGate()
        let mtk = MonitorHardwareSpec.colorTempToMtk[uiValue] ?? uiValue
        let (ver, prev) = bumpVersion(for: [.colorTemp])
        applyOptimistic([.colorTemp: .int(uiValue)])
        do {
            try await session.jniSet("g_video__clr_temp", value: mtk, upd: 3)
            try? await session.setSetting("picture_color_temperature", value: String(mtk))
            try? await session.refreshPq()
            emit(.pictureEditedByUser)
        } catch {
            rollback(prev, version: ver)
            emit(.log("色温写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    func setColorGains(red: Int, green: Int, blue: Int, debounceMs: UInt64 = 0) async throws {
        try await validateWriteGate()
        let r = min(max(red, 524), 1524)
        let g = min(max(green, 524), 1524)
        let b = min(max(blue, 524), 1524)
        // 与音量相同：合并窗口内后续调用已经看到乐观的 colorTemp=3，
        // 必须沿用基线判断首次是否需要切换自定义色温。
        var needsColorTempSwitch = _snapshot.colorTemp != 3
        if let baseline = coalescedBaselines[.redGain],
           let baselineTemp = baseline[.colorTemp] ?? nil {
            needsColorTempSwitch = baselineTemp.intValue != 3
        }
        let fields: [MonitorField] = [.colorTemp, .redGain, .greenGain, .blueGain]
        let (ver, prev) = beginCoalesced(key: .redGain, fields: fields)
        applyOptimistic([
            .colorTemp: .int(3),
            .redGain: .int(r),
            .greenGain: .int(g),
            .blueGain: .int(b),
        ])

        coalescedTasks[.redGain]?.cancel()
        let task = Task { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(nanoseconds: debounceMs * 1_000_000)
            }
            guard !Task.isCancelled, let self else { return }
            await self.commitColorGains(
                red: r, green: g, blue: b,
                needsColorTempSwitch: needsColorTempSwitch,
                version: ver, previous: prev)
        }
        coalescedTasks[.redGain] = task
        if debounceMs == 0 {
            await task.value
        }
    }

    private func commitColorGains(red: Int, green: Int, blue: Int,
                                  needsColorTempSwitch: Bool,
                                  version: UInt64,
                                  previous: [MonitorField: MonitorValue?]) async {
        let fields: [MonitorField] = [.colorTemp, .redGain, .greenGain, .blueGain]
        defer { finishCoalesced(key: .redGain, fields: fields, version: version) }
        do {
            try await validateWriteGate()
            if needsColorTempSwitch {
                let customMtk = MonitorHardwareSpec.colorTempToMtk[3] ?? 0
                try await session.jniSet("g_video__clr_temp", value: customMtk, upd: 3)
                try? await session.setSetting("picture_color_temperature", value: String(customMtk))
            }
            try await session.jniColorGains(red: red, green: green, blue: blue)
            try? await session.setSetting("picture_red_gain", value: String(red))
            try? await session.setSetting("picture_green_gain", value: String(green))
            try? await session.setSetting("picture_blue_gain", value: String(blue))
            try? await session.refreshPq()
            emit(.pictureEditedByUser)
        } catch {
            rollback(previous, version: version)
            emit(.log("RGB 增益写入失败：\(error.localizedDescription)"))
        }
    }

    func setLocalDimming(_ value: Int, bypassPresetLock: Bool = false,
                         followingSignalHDR: Bool? = nil) async throws {
        try await validateWriteGate(bypassPresetLock: bypassPresetLock)
        let clamped = min(max(value, 0), 3)
        // 自动联动在执行点复核，不能仅依赖主线程收到事件时的事务/域快照。
        if let followingSignalHDR {
            guard !isPresetExclusive, !isVRRTransitionActive,
                  _snapshot.signalIsHDR == followingSignalHDR,
                  _snapshot.localDimming != clamped else { return }
        }
        let (ver, prev) = bumpVersion(for: [.localDimming])
        applyOptimistic([.localDimming: .int(clamped)])
        do {
            try await session.jniSet("g_video__vid_local_dimming", value: clamped, upd: 3)
            try? await session.setSetting("picture_local_dimming", value: String(clamped))
            try? await session.setSetting("tv_picture_video_local_dimming", value: String(clamped))
            try? await session.refreshPq()
            if !bypassPresetLock, followingSignalHDR == nil { emit(.pictureEditedByUser) }
        } catch {
            rollback(prev, version: ver)
            emit(.log("分区控光写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    func setHdrToneMapping(_ uiValue: Int) async throws {
        try await validateWriteGate()
        let mtk = MonitorHardwareSpec.hdrToneMappingToMtk[uiValue] ?? uiValue
        let (ver, prev) = bumpVersion(for: [.hdrToneMapping])
        applyOptimistic([.hdrToneMapping: .int(uiValue)])
        do {
            try await session.jniHdrToneMapping(mtk, upd: 3)
            try? await session.setSetting("settings_display_hdr_color_tone", value: String(uiValue))
            try? await session.setSetting("picture_hdr_tone_mapping", value: String(mtk))
            try? await session.refreshPq()
            emit(.pictureEditedByUser)
        } catch {
            rollback(prev, version: ver)
            emit(.log("HDR 色调映射写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    func setDynamicDefinition(_ value: Int) async throws {
        try await validateWriteGate()
        let clamped = min(max(value, 0), 3)
        let (ver, prev) = bumpVersion(for: [.dynamicDefinition])
        applyOptimistic([.dynamicDefinition: .int(clamped)])
        do {
            try await session.setSetting("picture_dynamic_definition", value: String(clamped))
            try? await session.refreshPq()
            emit(.pictureEditedByUser)
        } catch {
            rollback(prev, version: ver)
            emit(.log("动态清晰度写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    func setResponseTime(_ value: Int) async throws {
        try await validateWriteGate()
        let clamped = min(max(value, 1), 3)
        let (ver, prev) = bumpVersion(for: [.responseTime])
        applyOptimistic([.responseTime: .int(clamped)])
        do {
            try await session.jniSet("g_video__vid_od_response_time", value: clamped, upd: 3)
            try? await session.setSetting("picture_response_time", value: String(clamped))
            try? await session.refreshPq()
            emit(.pictureEditedByUser)
        } catch {
            rollback(prev, version: ver)
            emit(.log("响应时间写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    func setColorSpace(_ value: Int) async throws {
        try await validateWriteGate()
        let (ver, prev) = bumpVersion(for: [.colorSpace])
        applyOptimistic([.colorSpace: .int(value)])
        do {
            try await session.jniSet("g_video__vid_gamut_mapping_mode", value: value, upd: 3)
            try? await session.setSetting("tv_picture_advanced_video_color_space", value: String(value))
            try? await session.setSetting("tv_picture_video_color_space", value: String(value))
            try? await session.refreshPq()
            emit(.pictureEditedByUser)
        } catch {
            rollback(prev, version: ver)
            emit(.log("色域写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    func setLightSensor(_ enabled: Bool) async throws {
        try await validateWriteGate()
        let (ver, prev) = bumpVersion(for: [.lightSensor])
        applyOptimistic([.lightSensor: .bool(enabled)])
        do {
            let v = enabled ? 1 : 0
            try await session.jniSet("g_video__light_sensor_switch", value: v, upd: 3)
            try? await session.setSetting("tv_picture_light_sensor", value: String(v))
            emit(.pictureEditedByUser)
        } catch {
            rollback(prev, version: ver)
            emit(.log("光感开关写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    // MARK: - 氛围灯（HIDL 成功后才镜像 OSD Settings）

    private static func lightProtocolMode(_ uiMode: Int) throws -> String {
        switch uiMode {
        case 0: return "lighting"
        case 1: return "ambient"
        case 2: return "solid"
        case 3: return "cycle"
        case 4: return "off"
        default: throw ControlError.writeFailed("不支持的氛围灯模式")
        }
    }

    // HIDL 每次写的是整套 mode/color，不可让不同字段的事务交错。
    private func acquireLightWrite() async {
        if !lightWriteInProgress {
            lightWriteInProgress = true
            return
        }
        await withCheckedContinuation { lightWriteWaiters.append($0) }
    }

    private func releaseLightWrite() {
        if lightWriteWaiters.isEmpty { lightWriteInProgress = false }
        else { lightWriteWaiters.removeFirst().resume() }
    }

    /// 只读已确认值供快捷键恢复记忆使用，不能把发布给 UI 的乐观值当作成功写入。
    var confirmedLightMode: Int? { confirmedLightValues[.lightMode]?.intValue }

    private func confirmedLightInt(_ field: MonitorField, fallback: Int) -> Int {
        confirmedLightValues[field]?.intValue ?? fallback
    }

    private func finishLightWrite(_ field: MonitorField, version: UInt64) {
        guard fieldVersions[field] == version else { return }
        pendingWriteVersions.removeValue(forKey: field)
        // 让事务期间发起、镜像完成之后才返回的 Settings 读取也失效。
        nextVersion &+= 1
        fieldVersions[field] = nextVersion
    }

    func setLightMode(_ uiMode: Int) async throws {
        let epoch = sessionEpoch
        await acquireLightWrite()
        defer { releaseLightWrite() }
        try await validateWriteGate()
        guard sessionEpoch == epoch else { throw ControlError.notConnected }
        let mode = try Self.lightProtocolMode(uiMode)
        let (ver, prev) = bumpVersion(for: [.lightMode])
        pendingWriteVersions[.lightMode] = ver
        defer { finishLightWrite(.lightMode, version: ver) }
        applyOptimistic([.lightMode: .int(uiMode)])
        do {
            try await session.setColorfulLed(mode: mode,
                                            illumination: confirmedLightInt(.lightIllumination, fallback: 9),
                                            colorTemp: confirmedLightInt(.lightColorTemp, fallback: 1),
                                            colorValue: confirmedLightInt(.lightColorValue, fallback: 0))
            guard sessionEpoch == epoch else { throw ControlError.notConnected }
            confirmedLightValues[.lightMode] = .int(uiMode)
            try? await session.setSetting("atmosphere_light_switcher_pm2", value: String(uiMode))
        } catch {
            if sessionEpoch == epoch { rollback(prev, version: ver) }
            emit(.log("氛围灯模式写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    func setLightIllumination(_ rawValue: Int, debounceMs: UInt64 = 0) async throws {
        try await validateWriteGate()
        let clamped = min(max(rawValue, 0), 14)
        let (ver, _) = beginCoalesced(key: .lightIllumination, fields: [.lightIllumination])
        applyOptimistic([.lightIllumination: .int(clamped)])
        coalescedTasks[.lightIllumination]?.cancel()
        let task = Task { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(nanoseconds: debounceMs * 1_000_000)
            }
            guard !Task.isCancelled, let self else { return }
            await self.commitLightIllumination(clamped, version: ver)
        }
        coalescedTasks[.lightIllumination] = task
        if debounceMs == 0 { await task.value }
    }

    private func commitLightIllumination(_ value: Int, version: UInt64) async {
        let epoch = sessionEpoch
        await acquireLightWrite()
        defer {
            finishCoalesced(key: .lightIllumination, fields: [.lightIllumination], version: version)
            finishLightWrite(.lightIllumination, version: version)
            releaseLightWrite()
        }
        do {
            try await validateWriteGate()
            guard sessionEpoch == epoch, !Task.isCancelled,
                  fieldVersions[.lightIllumination] == version else { return }
            guard let uiMode = _snapshot.lightMode, uiMode == 0 || uiMode == 2 else {
                rollback([.lightIllumination: confirmedLightValues[.lightIllumination]], version: version)
                return
            }
            try await session.setColorfulLed(mode: Self.lightProtocolMode(uiMode), illumination: value,
                                            colorTemp: confirmedLightInt(.lightColorTemp, fallback: 1),
                                            colorValue: confirmedLightInt(.lightColorValue, fallback: 0))
            guard sessionEpoch == epoch else { return }
            confirmedLightValues[.lightIllumination] = .int(value)
            try? await session.setSetting("atmosphere_light_illumination", value: String(value))
        } catch {
            if sessionEpoch == epoch {
                rollback([.lightIllumination: confirmedLightValues[.lightIllumination]], version: version)
            }
            emit(.log("氛围灯亮度写入失败：\(error.localizedDescription)"))
        }
    }

    func setLightColorTemp(_ value: Int) async throws {
        let epoch = sessionEpoch
        await acquireLightWrite()
        defer { releaseLightWrite() }
        try await validateWriteGate()
        guard sessionEpoch == epoch else { throw ControlError.notConnected }
        guard _snapshot.lightMode == 0 else { return }
        let clamped = min(max(value, 0), 2)
        let (ver, prev) = bumpVersion(for: [.lightColorTemp])
        pendingWriteVersions[.lightColorTemp] = ver
        defer { finishLightWrite(.lightColorTemp, version: ver) }
        applyOptimistic([.lightColorTemp: .int(clamped)])
        do {
            try await session.setColorfulLed(mode: "lighting", illumination: confirmedLightInt(.lightIllumination, fallback: 9),
                                            colorTemp: clamped, colorValue: nil)
            guard sessionEpoch == epoch else { throw ControlError.notConnected }
            confirmedLightValues[.lightColorTemp] = .int(clamped)
            try? await session.setSetting("atmosphere_light_color_temp", value: String(clamped))
        } catch {
            if sessionEpoch == epoch { rollback(prev, version: ver) }
            emit(.log("氛围灯色温写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    func setLightColorValue(_ value: Int) async throws {
        let epoch = sessionEpoch
        await acquireLightWrite()
        defer { releaseLightWrite() }
        try await validateWriteGate()
        guard sessionEpoch == epoch else { throw ControlError.notConnected }
        guard _snapshot.lightMode == 2 else { return }
        let clamped = min(max(value, 0), 4)
        let (ver, prev) = bumpVersion(for: [.lightColorValue])
        pendingWriteVersions[.lightColorValue] = ver
        defer { finishLightWrite(.lightColorValue, version: ver) }
        applyOptimistic([.lightColorValue: .int(clamped)])
        do {
            try await session.setColorfulLed(mode: "solid", illumination: confirmedLightInt(.lightIllumination, fallback: 9),
                                            colorTemp: nil, colorValue: clamped)
            guard sessionEpoch == epoch else { throw ControlError.notConnected }
            confirmedLightValues[.lightColorValue] = .int(clamped)
            try? await session.setSetting("atmosphere_light_color_value", value: String(clamped))
        } catch {
            if sessionEpoch == epoch { rollback(prev, version: ver) }
            emit(.log("氛围灯颜色写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    // MARK: - 游戏与信号源

    func setGameFeature(_ kind: GameFeatureKind, value: Int) async throws {
        try await validateWriteGate()
        let (ver, prev) = bumpVersion(for: [kind.field])
        applyOptimistic([kind.field: .int(value)])
        do {
            try await session.setSetting(kind.settingsKey, value: String(value))
            try? await session.refreshPq()
        } catch {
            rollback(prev, version: ver)
            emit(.log("\(kind.displayTitle)写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    private func isCrosshairRequestValid(_ context: PictureControlContext, version: UInt64) -> Bool {
        isPictureControlContextValid(context) && fieldVersions[.crosshair] == version && !isPresetExclusive
    }

    func setCrosshair(_ value: Int, retriggerGameMode: Bool = true) async throws {
        let (ver, prev) = bumpVersion(for: [.crosshair])
        let context = pictureControlContext(token: vrrTransitionToken)
        try await validateWriteGate()
        guard isCrosshairRequestValid(context, version: ver) else { return }
        applyOptimistic([.crosshair: .int(value)])
        do {
            try await session.setSetting("front_sight_index", value: String(value))
            guard isCrosshairRequestValid(context, version: ver) else { return }
            let caps = await session.state.capabilities
            guard isCrosshairRequestValid(context, version: ver) else { return }
            if caps.frontSightRefresh {
                // 原生等价路径：准星悬浮层由 tvplayer 进程内维护，写 Settings 后
                // 用固定广播让它重读 index。绝不经过 picture_mode，因此不会黑屏。
                try? await session.frontSightRefresh()
                return
            }
            // 旧 Agent 兼容：固件只能靠“标准 → 游戏”强制刷新 OSD 准星。
            let signalHDR = await currentSignalIsHDR()
            guard isCrosshairRequestValid(context, version: ver) else { return }
            let domainMatches = signalHDR == nil || signalHDR == _snapshot.isHDR
            if retriggerGameMode, _snapshot.isGameMode, domainMatches, !isVRRTransitionActive {
                // 固件用“标准 → 游戏”强制刷新 OSD 准星；两个值都必须留在当前信号域。
                let standardRaw = (signalHDR ?? _snapshot.isHDR) ? 18 : 14
                try? await session.setSetting("picture_mode", value: String(standardRaw))
                guard isCrosshairRequestValid(context, version: ver) else { return }
                if crosshairRetriggerDelayNanoseconds > 0 {
                    try? await Task.sleep(nanoseconds: crosshairRetriggerDelayNanoseconds)
                }
                guard isCrosshairRequestValid(context, version: ver) else { return }
                // 刷新期间主机可能已切换 HDR 域；恢复时以最新信号域为准。
                let restoreHDR = await currentSignalIsHDR() ?? signalHDR ?? _snapshot.isHDR
                guard isCrosshairRequestValid(context, version: ver) else { return }
                if let preset = _snapshot.gamePreset {
                    // 不能覆盖回普通游戏 10：必须恢复当前活跃子场景。
                    let raw = preset.rawMTK(isHDR: restoreHDR)
                    try? await session.jniSet(
                        "g_video__preset_picture_mode", value: raw, upd: 3)
                    guard isCrosshairRequestValid(context, version: ver) else { return }
                    try? await session.setSetting(
                        "picture_preset_scenario", value: String(raw))
                    guard isCrosshairRequestValid(context, version: ver) else { return }
                    try? await session.setSetting("picture_mode", value: String(raw))
                } else {
                    let gameMtk = restoreHDR
                        ? (MonitorHardwareSpec.pictureModeToMtk[15] ?? 16)
                        : (MonitorHardwareSpec.pictureModeToMtk[4] ?? 10)
                    try? await session.setSetting("picture_mode", value: String(gameMtk))
                    guard isCrosshairRequestValid(context, version: ver) else { return }
                    try? await session.jniSet("g_video__picture_mode", value: gameMtk, upd: 3)
                }
            } else {
                try? await session.refreshPq()
            }
        } catch {
            guard isCrosshairRequestValid(context, version: ver) else { return }
            rollback(prev, version: ver)
            emit(.log("准星写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    // MARK: - 游戏子场景

    /// 当前输入信号真实的 HDR 域。Agent 不支持或读取失败时返回 nil；
    /// 调用方不得把 nil 当成任一确定域去写跨域原始值。
    private func currentSignalIsHDR() async -> Bool? {
        guard let info = try? await session.videoSignalInfo() else { return nil }
        return info.isHDR
    }

    /// 把刚查到的真实信号域同步进快照，让 UI 立即离开旧域（跨域拒绝前尤其重要）。
    private func syncSignalDomainReadback(_ isHDR: Bool) {
        guard _snapshot.signalIsHDR != isHDR else { return }
        _ = bumpVersion(for: [.signalIsHDR])
        applyOptimistic([.signalIsHDR: .bool(isHDR)])
    }

    /// 一个将被写回的 MTK 画面值所属的信号域。
    private func restoreTargetIsHDR(pictureRaw: Int?, presetRaw: Int?) -> Bool? {
        let canRestorePreset = GamePreset.isPresetRaw(presetRaw)
            && (pictureRaw == nil || GamePreset.isPresetRaw(pictureRaw))
        if canRestorePreset, let presetRaw {
            return GamePreset.isHDRRaw(presetRaw)
        }
        if let pictureRaw {
            return MonitorHardwareSpec.isHDRPictureMode(
                MonitorHardwareSpec.uiPictureMode(fromMtk: pictureRaw))
        }
        return nil
    }

    func setGamePreset(_ preset: GamePreset, isHDR: Bool) async throws {
        cancelVRRPictureRestore()
        invalidateVRRTransition()
        let request = pictureControlContext(token: vrrTransitionToken)
        try await validateWriteGate()
        guard isPictureControlContextValid(request) else { return }
        // 以设备端信号域为准；缓存值只在无法读取信号域时兜底。
        let actualHDR = await currentSignalIsHDR()
        guard isPictureControlContextValid(request) else { return }
        if let actualHDR { syncSignalDomainReadback(actualHDR) }
        let hdr = actualHDR ?? isHDR
        let raw = preset.rawMTK(isHDR: hdr)
        let uiMode = hdr ? 15 : 4
        let fields: [MonitorField] = [.gamePreset, .presetScenario, .pictureMode]
        let (ver, prev) = bumpVersion(for: fields)
        let context = pictureControlContext(token: vrrTransitionToken)
        applyOptimistic([
            .gamePreset: .int(raw),
            .presetScenario: .int(raw),
            .pictureMode: .int(uiMode),
        ])
        do {
            // 子场景只写 preset 键；固件会同步主模式与整套联动参数。
            try await session.jniSet("g_video__preset_picture_mode", value: raw, upd: 3)
            guard isPictureControlContextValid(context) else { return }
            try? await session.setSetting("picture_preset_scenario", value: String(raw))
            guard isPictureControlContextValid(context) else { return }
            try? await session.setSetting("picture_mode", value: String(raw))
            guard isPictureControlContextValid(context) else { return }
            try? await session.refreshPq()
            guard isPictureControlContextValid(context) else { return }

            var confirmed = false
            for _ in 0..<8 {
                guard isPictureControlContextValid(context) else { return }
                let values = try? await session.jniBatchGet(["g_video__preset_picture_mode"])
                guard isPictureControlContextValid(context) else { return }
                if Int(values?["g_video__preset_picture_mode"] ?? "") == raw {
                    confirmed = true
                    break
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard isPictureControlContextValid(context) else { return }
            if !confirmed {
                throw ControlError.writeFailed("显示器未确认游戏子场景切换")
            }
            emit(.pictureEditedByUser)
            schedulePresetRefresh()
        } catch {
            guard isPictureControlContextValid(context) else { return }
            if fieldVersions[.gamePreset] == ver {
                // 失败时以硬件读数为准；读不到才回滚乐观值。
                let raw = try? await session.jniBatchGet(
                    ["g_video__preset_picture_mode", "g_video__picture_mode"])
                guard isPictureControlContextValid(context) else { return }
                if let raw {
                    let expected: [MonitorField: UInt64] = [
                        .gamePreset: ver, .presetScenario: ver, .pictureMode: ver,
                    ]
                    applyReadback(MonitorCodec.decodeJni(raw, source: _snapshot.inputSource),
                                  expectedVersions: expected)
                } else {
                    rollback(prev, version: ver)
                }
            }
            emit(.log("游戏子场景写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }
    }

    /// 子场景会带动背光/响应时间/色温等固件记忆，稍后回读一次同步真实值。
    private func schedulePresetRefresh() {
        Task { [weak self] in
            if let delay = await self?.presetRefreshDelayNanoseconds, delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard !Task.isCancelled, let self else { return }
            await self.refresh(.picture)
        }
    }

    // MARK: - 320Hz / 可变刷新（事务级回读）

    private func activeSource() async throws -> (text: String, value: Int) {
        let map = try await session.getSettings(["mitv.tvplayer.hdmi.last.source"])
        guard let raw = map["mitv.tvplayer.hdmi.last.source"],
              let value = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw ControlError.unknownInputSource
        }
        return (String(value), value)
    }

    /// 读到的原始状态。raw 值用于「只写变化的键」，语义值用于判断目标是否已达成。
    private struct VRRState {
        let mode320: Bool
        let freesync: Bool
        let edidRaw: Int
        let freesyncRaw: Int
        let pictureRaw: Int?
        let presetRaw: Int?
    }

    /// 从准备阶段到延迟补写共享同一份版本快照；任何 await 返回后都必须复核。
    private struct PictureControlContext {
        let token: UInt64
        let epoch: UInt64
        let versions: [MonitorField: UInt64?]
    }

    private func pictureControlContext(token: UInt64) -> PictureControlContext {
        PictureControlContext(token: token, epoch: sessionEpoch, versions: Dictionary(
            uniqueKeysWithValues: [MonitorField.pictureMode, .gamePreset, .presetScenario,
                                   .inputSource, .mode320Hz, .freesync].map { ($0, fieldVersions[$0]) }))
    }

    private func isPictureControlContextValid(_ context: PictureControlContext) -> Bool {
        !Task.isCancelled && sessionEpoch == context.epoch && vrrTransitionToken == context.token
            && context.versions.allSatisfy { fieldVersions[$0.key] == $0.value }
    }

    private func currentVRRState(source: String) async throws -> VRRState {
        guard let edidKey = MonitorInputPlan.mode320Key(source: source),
              let freesyncKey = MonitorInputPlan.freesyncKey(source: source) else {
            throw ControlError.unknownInputSource
        }
        let raw = try await session.jniBatchGet(
            [edidKey, freesyncKey, "g_video__picture_mode", "g_video__preset_picture_mode"])
        guard let edidRaw = Int(raw[edidKey] ?? ""),
              let freesyncRaw = Int(raw[freesyncKey] ?? ""),
              let mode320 = MonitorInputPlan.mode320IsOn(raw: edidRaw, source: source),
              let freesync = MonitorInputPlan.freesyncIsOn(raw: freesyncRaw, source: source) else {
            throw ControlError.writeFailed("无法读取当前 320Hz / 可变刷新状态")
        }
        return VRRState(mode320: mode320,
                        freesync: freesync,
                        edidRaw: edidRaw,
                        freesyncRaw: freesyncRaw,
                        pictureRaw: Int(raw["g_video__picture_mode"] ?? ""),
                        presetRaw: Int(raw["g_video__preset_picture_mode"] ?? ""))
    }

    func setMode320Hz(_ enabled: Bool) async throws {
        try await setVRRTarget(mode320: enabled, freesync: nil)
    }

    /// 两个开关共享一个目标、一次版本更新和一次 VRR 过渡，不拆成两个独立请求。
    func setVRR(mode320: Bool, freesync: Bool) async throws {
        try await setVRRTarget(mode320: mode320, freesync: freesync)
    }

    func setFreesync(_ enabled: Bool) async throws {
        try await setVRRTarget(mode320: nil, freesync: enabled)
    }

    private func setVRRTarget(mode320: Bool?, freesync: Bool?) async throws {
        // 在第一次跨 actor 等待之前预留请求代次，避免较早的准备流程迟到接管新操作。
        cancelVRRPictureRestore()
        invalidateVRRTransition()
        let request = pictureControlContext(token: vrrTransitionToken)
        try await validateWriteGate()
        guard isPictureControlContextValid(request) else { return }
        let (source, sourceValue) = try await activeSource()
        guard isPictureControlContextValid(request) else { return }
        let current = try await currentVRRState(source: source)
        guard isPictureControlContextValid(request) else { return }
        try await applyVRR(mode320: mode320 ?? current.mode320,
                           freesync: freesync ?? current.freesync,
                           source: source, sourceValue: sourceValue, current: current,
                           request: request)
    }

    private func applyVRR(mode320: Bool,
                          freesync: Bool,
                          source: String,
                          sourceValue: Int,
                          current: VRRState,
                          request: PictureControlContext) async throws {
        guard isPictureControlContextValid(request) else { return }
        guard let edidKey = MonitorInputPlan.mode320Key(source: source),
              let freesyncKey = MonitorInputPlan.freesyncKey(source: source),
              let target = MonitorInputPlan.vrrTarget(
                  mode320: mode320, freesync: freesync, source: source) else {
            throw ControlError.unknownInputSource
        }
        // 已达到语义目标且 EDID 不是 HDR 破坏值时，不做任何写入：
        // 多余的 EDID/FS 下发会触发额外一次热插拔重协商。
        if MonitorInputPlan.isVRRTargetSatisfied(
            mode320: mode320, freesync: freesync,
            edidRaw: current.edidRaw, freesyncRaw: current.freesyncRaw, source: source) {
            return
        }

        let token = beginVRRTransition()
        let fields: [MonitorField] = [.mode320Hz, .freesync]
        let (ver, prev) = bumpVersion(for: fields)
        let expected: [MonitorField: UInt64] = [.mode320Hz: ver, .freesync: ver]
        let context = pictureControlContext(token: token)
        var restoreScheduled = false
        defer { if !restoreScheduled { endVRRTransition(token) } }
        applyOptimistic([.mode320Hz: .bool(mode320), .freesync: .bool(freesync)])
        do {
            if MonitorInputPlan.kind(source: source) == .hdmi {
                // HDMI 实测（HDR 开启）：
                // - 写 FS 会让固件按组合语义同步 EDID：FS 1 → 3、FS 3 → 5、FS 0 → 1；
                //   FS 2 会落到 EDID 6，源端随即关闭 HDR，因此目标不使用 FS 2。
                // - 「320Hz 开、FreeSync 关」= FS 0 + EDID 5 = (5,0)：先关 FS，再补写 EDID 5。
                // - 先写 EDID、后写 FS 2 会得到 (6,2)（HDR 关闭），所以 FS 必须在前。
                if current.freesyncRaw != target.freesync {
                    try await session.jniSet(freesyncKey, value: target.freesync, upd: 3)
                    guard isPictureControlContextValid(context) else { return }
                }
                var edidRaw = current.edidRaw
                if current.freesyncRaw != target.freesync,
                   let raw = try? await session.jniBatchGet([edidKey]),
                   let refreshed = Int(raw[edidKey] ?? "") {
                    edidRaw = refreshed
                }
                guard isPictureControlContextValid(context) else { return }
                if edidRaw != target.mode320 {
                    try await session.jniSet(edidKey, value: target.mode320, upd: 3)
                    guard isPictureControlContextValid(context) else { return }
                }
            } else {
                // DP / USB-C：先 EDID、后 Adaptive-Sync，只写变化的键。
                if current.edidRaw != target.mode320 {
                    try await session.jniSet(edidKey, value: target.mode320, upd: 3)
                    guard isPictureControlContextValid(context) else { return }
                }
                if current.freesyncRaw != target.freesync {
                    try await session.jniSet(freesyncKey, value: target.freesync, upd: 3)
                    guard isPictureControlContextValid(context) else { return }
                }
            }
            try? await session.refreshPq()
            guard isPictureControlContextValid(context) else { return }
        } catch {
            guard isPictureControlContextValid(context) else { return }
            if fieldVersions[.mode320Hz] == ver && fieldVersions[.freesync] == ver {
                // 可能已写了一半：优先同步回真实读数，读不到才回滚乐观值。
                let raw = try? await session.jniBatchGet([edidKey, freesyncKey])
                guard isPictureControlContextValid(context) else { return }
                if let raw {
                    applyReadback(MonitorCodec.decodeJni(raw, source: sourceValue),
                                  expectedVersions: expected)
                } else {
                    rollback(prev, version: ver)
                }
            }
            endVRRTransition(token)
            emit(.log("320Hz / 可变刷新写入失败：\(error.localizedDescription)"))
            throw ControlError.writeFailed(error.localizedDescription)
        }

        let started = DispatchTime.now().uptimeNanoseconds
        var lastRaw: [String: String]?
        while DispatchTime.now().uptimeNanoseconds - started < vrrReadbackTimeoutNanoseconds {
            // 等待期间模式、输入源、会话或新 VRR 请求接管，旧事务整体作废。
            guard isPictureControlContextValid(context) else { return }
            let result = try? await session.jniBatchGet([edidKey, freesyncKey])
            guard isPictureControlContextValid(context) else { return }
            if let raw = result {
                lastRaw = raw
                let edidRaw = Int(raw[edidKey] ?? "")
                let freesyncRaw = Int(raw[freesyncKey] ?? "")
                if MonitorInputPlan.isVRRTargetSatisfied(
                    mode320: mode320, freesync: freesync,
                    edidRaw: edidRaw, freesyncRaw: freesyncRaw, source: source) {
                    applyReadback(MonitorCodec.decodeJni(raw, source: sourceValue),
                                  expectedVersions: expected)
                    // 延迟补写沿用事务开始时的版本，不能在等待后重新捕获并认可新模式。
                    restoreScheduled = await restorePictureAfterVRR(current: current, context: context)
                    return
                }
            }
            try? await Task.sleep(nanoseconds: vrrPollIntervalNanoseconds)
        }

        guard isPictureControlContextValid(context) else { return }
        // 超时：以硬件真实读数覆盖乐观状态，再报错。
        if let raw = lastRaw {
            applyReadback(MonitorCodec.decodeJni(raw, source: sourceValue),
                          expectedVersions: expected)
        } else {
            rollback(prev, version: ver)
        }
        endVRRTransition(token)
        emit(.log("320Hz / 可变刷新写入未在确认窗口内生效"))
        throw ControlError.writeFailed("显示器未确认 320Hz 与可变刷新目标组合")
    }

    /// EDID/FS 重协商会触发固件 smart switch 重置主模式；原生 OSD 会写回当前模式。
    /// 子场景用 preset 键写回（固件会同步主模式），普通模式直接写 picture_mode。
    ///
    /// **信号域安全**：HDR 由输出端设备控制，EDID 变化时主机可能自行切到 SDR。
    /// 写回前必须读一次真实信号域；与待写值的域不一致时放弃恢复，只刷新真实状态。
    /// 无法读取信号域（旧 Agent）时同样放弃，绝不把旧域原始值写回去。
    ///
    /// 过渡期覆盖到补写完成；最终 `refresh(.picture)` 前解除抑制，让稳定后的真实模式
    /// 正常参与显式控光绑定判断。若重试窗口为 0，则直接延迟刷新并立即解除。
    private func restorePictureAfterVRR(current: VRRState, context: PictureControlContext) async -> Bool {
        guard isPictureControlContextValid(context) else { return false }
        guard let expectedHDR = restoreTargetIsHDR(
            pictureRaw: current.pictureRaw, presetRaw: current.presetRaw) else {
            schedulePictureRefresh()
            return false
        }
        await restorePictureIfDomainUnchanged(current, expectedHDR: expectedHDR, context: context)
        guard isPictureControlContextValid(context) else { return false }
        guard vrrPictureRestoreRetryNanoseconds > 0 else {
            schedulePictureRefresh()
            return false
        }
        // 固件 smart switch 可能再次回落；旧请求无权取消新事务已安排的补写。
        let delay = vrrPictureRestoreRetryNanoseconds
        vrrPictureRestoreTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self else { return }
            await self.finishVRRPictureRestore(current, expectedHDR: expectedHDR, context: context)
        }
        return true
    }

    private func finishVRRPictureRestore(_ current: VRRState, expectedHDR: Bool,
                                          context: PictureControlContext) async {
        guard isPictureControlContextValid(context) else { return }
        await restorePictureIfDomainUnchanged(current, expectedHDR: expectedHDR, context: context)
        guard isPictureControlContextValid(context) else { return }
        vrrPictureRestoreTask = nil
        endVRRTransition(context.token)
        await refresh(.picture)
    }

    /// 信号查询也会挂起；返回后同时复核事务代次、会话和模式字段版本。
    private func canRestoreVRRPicture(_ context: PictureControlContext, expectedHDR: Bool) async -> Bool {
        guard isPictureControlContextValid(context) else { return false }
        let actualHDR = await currentSignalIsHDR()
        return isPictureControlContextValid(context) && actualHDR == expectedHDR
    }

    private func restorePictureIfDomainUnchanged(_ current: VRRState,
                                                 expectedHDR: Bool,
                                                 context: PictureControlContext) async {
        guard await canRestoreVRRPicture(context, expectedHDR: expectedHDR) else { return }
        // 标准/电影主模式优先于陈旧 preset；每次写入与 Settings 镜像之间都可能有新请求接管。
        let canRestorePreset = GamePreset.isPresetRaw(current.presetRaw)
            && (current.pictureRaw == nil || GamePreset.isPresetRaw(current.pictureRaw))
        if canRestorePreset, let presetRaw = current.presetRaw {
            try? await session.jniSet("g_video__preset_picture_mode", value: presetRaw, upd: 3)
            guard await canRestoreVRRPicture(context, expectedHDR: expectedHDR) else { return }
            try? await session.setSetting("picture_preset_scenario", value: String(presetRaw))
            guard await canRestoreVRRPicture(context, expectedHDR: expectedHDR) else { return }
            try? await session.setSetting("picture_mode", value: String(presetRaw))
        } else if let pictureRaw = current.pictureRaw {
            try? await session.jniSet("g_video__picture_mode", value: pictureRaw, upd: 3)
            guard await canRestoreVRRPicture(context, expectedHDR: expectedHDR) else { return }
            try? await session.setSetting("picture_mode", value: String(pictureRaw))
        }
    }

    func switchSource(_ input: Int) async throws {
        try await validateWriteGate()
        cancelVRRPictureRestore()
        invalidateVRRTransition()
        try await session.switchSource(input)
        // 切源需要显示器响应后再回读确认，不盲目乐观改写 activeSource
        try? await Task.sleep(nanoseconds: 800_000_000)
        await refresh(.source)
    }

    // MARK: - 预设独占事务

    func performExclusiveTransaction<T>(_ work: (MonitorSessionProtocol) async throws -> T) async throws -> T {
        try await validateWriteGate(bypassPresetLock: false)
        cancelVRRPictureRestore()
        invalidateVRRTransition()
        isPresetExclusive = true
        cancelAllCoalesced()
        defer { isPresetExclusive = false }
        let result = try await work(session)
        await refresh(.picture)
        return result
    }
}
