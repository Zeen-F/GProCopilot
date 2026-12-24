import Foundation
@testable import GProCopilot

actor RecordingMonitorSession: MonitorSessionProtocol {
    var state: MonitorSessionState = .disconnected
    var settings: [String: String] = [:]
    var systemSettings: [String: String] = [:]
    var writes: [String] = []
    var reads: [[String]] = []
    var stateReads = 0
    var failWrites = false
    var deviceState = MonitorDeviceState(volume: 40, muted: false, backlight: 60)
    var muteResponse: MonitorDeviceState?
    func setMuteResponse(_ value: MonitorDeviceState?) { muteResponse = value }
    var jniValues: [String: String] = [:]
    var applyJniWrites = true
    func setJniValues(_ values: [String: String]) { jniValues = values }
    func setApplyJniWrites(_ value: Bool) { applyJniWrites = value }
    var sound = SoundEffectState(activeModeId: 0, dapSurround: 0, dapDialogueEnhance: 0,
                                 dapBassEnhance: 0, eqLevels: [0, 0, 0, 0, 0], outputDevice: 0)
    func setSound(_ value: SoundEffectState) { sound = value }
    func soundEffectGet() async throws -> SoundEffectState { sound }
    private var subscribers: [UUID: AsyncStream<MonitorSessionEvent>.Continuation] = [:]
    private var holdLight = false
    private var lightWaiter: CheckedContinuation<Void, Never>?
    private var holdReads = false
    private var readWaiter: CheckedContinuation<Void, Never>?
    private var holdVolume = false
    private var volumeWaiter: CheckedContinuation<Void, Error>?
    private var volumeObserver: CheckedContinuation<Void, Never>?
    private var holdConnection = false
    private var connectionWaiter: CheckedContinuation<Void, Error>?
    private var holdFetchState = false
    private var fetchStateWaiters: [CheckedContinuation<Void, Never>] = []

    func holdFetchStateResponses() { holdFetchState = true }
    func releaseFetchStateResponses() {
        holdFetchState = false
        let waiters = fetchStateWaiters
        fetchStateWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func holdConnectionAttempts() { holdConnection = true }
    func completeConnectionAttempt(fail: Bool = false, message: String = "显示器暂时无法连接，请检查网络") {
        holdConnection = false
        let waiter = connectionWaiter
        connectionWaiter = nil
        if fail { waiter?.resume(throwing: MonitorConnectionError(message)) }
        else { waiter?.resume() }
    }

    func holdLightWrites() { holdLight = true }
    func releaseLightWrites() { holdLight = false; lightWaiter?.resume(); lightWaiter = nil }
    func holdSettingsReads() { holdReads = true }
    func releaseSettingsReads() { holdReads = false; readWaiter?.resume(); readWaiter = nil }
    func holdVolumeWrites() { holdVolume = true }
    func waitForVolumeWrite() async {
        if volumeWaiter != nil { return }
        await withCheckedContinuation { volumeObserver = $0 }
    }
    func completeVolumeWrite(fail: Bool = false) {
        let waiter = volumeWaiter
        volumeWaiter = nil
        if fail { waiter?.resume(throwing: MonitorSessionError.commandFailed("write failed")) }
        else { waiter?.resume() }
    }

    func setConnected(_ connected: Bool = true,
                      capabilities: MonitorCapabilities = .full) {
        state = connected
            ? .connected(try! AgentEndpoint(host: "127.0.0.1", port: 39877), capabilities)
            : .disconnected
        for c in subscribers.values { c.yield(.stateChanged(state)) }
    }
    var videoSignalResponse: VideoSignalInfo?
    var videoSignalCalls = 0
    func setVideoSignal(_ value: VideoSignalInfo?) { videoSignalResponse = value }
    func videoSignalInfo() async throws -> VideoSignalInfo {
        videoSignalCalls += 1
        guard let videoSignalResponse else {
            throw MonitorSessionError.unsupportedCapability("video.info")
        }
        return videoSignalResponse
    }
    func setSettings(_ values: [String: String]) { settings = values }
    func setSystemSettings(_ values: [String: String]) { systemSettings = values }
    func setDeviceState(_ value: MonitorDeviceState) { deviceState = value }
    func emitDeviceState(_ state: MonitorDeviceState, source: String = "device") {
        for c in subscribers.values { c.yield(.deviceState(state, source: source)) }
    }
    func setFailWrites(_ value: Bool) { failWrites = value }
    func subscribe() async -> AsyncStream<MonitorSessionEvent> {
        let id = UUID()
        return AsyncStream { c in
            subscribers[id] = c
            c.onTermination = { _ in Task { await self.remove(id) } }
        }
    }
    private func remove(_ id: UUID) { subscribers[id] = nil }
    func connect(to endpoint: AgentEndpoint, credentials: AgentCredentials) async throws -> MonitorCapabilities {
        if holdConnection {
            try await withCheckedThrowingContinuation { connectionWaiter = $0 }
        }
        setConnected()
        return .full
    }
    func disconnect() async { setConnected(false) }
    func ping() async throws -> TimeInterval {
        return 0.012
    }
    func fetchState() async throws -> MonitorDeviceState {
        stateReads += 1
        if holdFetchState {
            await withCheckedContinuation { continuation in
                fetchStateWaiters.append(continuation)
            }
        }
        return deviceState
    }
    func setVolume(_ value: Int, unmute: Bool) async throws -> MonitorDeviceState {
        if holdVolume {
            try await withCheckedThrowingContinuation { continuation in
                volumeWaiter = continuation
                volumeObserver?.resume()
                volumeObserver = nil
            }
        }
        try record("volume=\(value)")
        return MonitorDeviceState(volume: value, muted: false, backlight: nil)
    }
    func setMuted(_ muted: Bool) async throws -> MonitorDeviceState {
        try record("mute=\(muted)")
        if let muteResponse { return muteResponse }
        return MonitorDeviceState(volume: nil, muted: muted, backlight: nil)
    }
    func setBacklight(_ value: Int) async throws -> Int { try record("backlight=\(value)"); return value }
    func rampBacklight(to value: Int, durationMs: Int) async throws { try record("ramp=\(value)") }
    func getSettings(_ keys: [String]) async throws -> [String: String] {
        reads.append(keys)
        let result = settings.filter { keys.contains($0.key) }
        if holdReads { await withCheckedContinuation { readWaiter = $0 } }
        return result
    }
    func getSettings(_ keys: [String], namespace: String) async throws -> [String: String] {
        if namespace == "system" { return systemSettings.filter { keys.contains($0.key) } }
        return try await getSettings(keys)
    }
    func setSetting(_ key: String, value: String) async throws { try record("\(key)=\(value)"); settings[key] = value }
    func jniBatchGet(_ keys: [String]) async throws -> [String: String] {
        jniValues.filter { keys.contains($0.key) }
    }
    func jniSet(_ key: String, value: Int, upd: Int) async throws {
        try record("\(key)=\(value)")
        if applyJniWrites { jniValues[key] = String(value) }
    }
    func jniColorGains(red: Int, green: Int, blue: Int) async throws {}
    func jniHdrToneMapping(_ value: Int, upd: Int) async throws {}
    func setColorfulLed(mode: String, illumination: Int?, colorTemp: Int?, colorValue: Int?) async throws {
        if holdLight { await withCheckedContinuation { lightWaiter = $0 } }
        try record("light=\(mode)")
    }
    func refreshPq() async throws {}
    func switchSource(_ input: Int) async throws { try record("source=\(input)") }
    private func record(_ value: String) throws {
        if failWrites { throw MonitorSessionError.commandFailed("write failed") }
        writes.append(value)
    }
}
