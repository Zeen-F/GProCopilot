import Foundation

/// 管理 Agent 连接、设备命令与状态订阅，通过会话代次隔离旧连接的结果和事件。
actor MonitorSession: MonitorSessionProtocol {
    private let onLog: (LogLevel, String) -> Void
    private let factory: AgentClientSessionFactory
    private let ioQueue = DispatchQueue(label: "com.silencelee.gprocopilot.agentsession",
                                        qos: .userInitiated)

    private var currentSession: AgentClientSession?
    private var currentEndpoint: AgentEndpoint?
    private var generation: UInt64 = 0
    private var _state: MonitorSessionState = .disconnected
    private var continuations: [UUID: AsyncStream<MonitorSessionEvent>.Continuation] = [:]

    init(factory: AgentClientSessionFactory = LiveAgentClientSessionFactory(),
         onLog: @escaping (LogLevel, String) -> Void = { AppLogger.shared.log($0, module: "Session", $1) }) {
        self.factory = factory
        self.onLog = onLog
    }

    var state: MonitorSessionState { _state }

    /// 只推送订阅之后的状态变化；初始状态由调用方通过 `state` 读取，
    /// 避免“连接完成后又收到订阅时刻的旧 disconnected”这类竞态。
    func subscribe() -> AsyncStream<MonitorSessionEvent> {
        let id = UUID()
        return AsyncStream { continuation in
            continuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { await self?.removeSubscriber(id) }
            }
        }
    }

    private func removeSubscriber(_ id: UUID) {
        continuations.removeValue(forKey: id)
    }

    private func publish(_ event: MonitorSessionEvent) {
        for continuation in continuations.values {
            continuation.yield(event)
        }
    }

    private func setState(_ newState: MonitorSessionState) {
        guard _state != newState else { return }
        _state = newState
        publish(.stateChanged(newState))
    }

    // MARK: - 连接生命周期

    @discardableResult
    func connect(to endpoint: AgentEndpoint,
                 credentials: AgentCredentials) async throws -> MonitorCapabilities {
        // 先终止旧会话并推进代次
        teardownCurrentSession()
        generation &+= 1
        let myGen = generation
        currentEndpoint = endpoint
        setState(.connecting(endpoint))

        // 客户端内部以锁保护状态，允许 IO/读循环与 close 并发；会话代次仍由本 actor 管理。
        nonisolated(unsafe) let session = factory.makeSession(for: endpoint, credentials: credentials)
        session.setStateEventHandler { [weak self] event in
            Task { await self?.handleDeviceEvent(event, generation: myGen) }
        }
        session.setFailureHandler { [weak self] error in
            Task { await self?.handleSessionFailure(error, generation: myGen) }
        }
        currentSession = session

        do {
            try await runOnIO {
                try session.connect()
            }
        } catch {
            if generation == myGen {
                teardownCurrentSession()
                let message = Self.describeError(error)
                setState(.failed(message))
                throw MonitorSessionError.connectionFailed(message)
            }
            throw MonitorSessionError.connectionFailed("连接已被新会话取代")
        }

        guard generation == myGen, currentSession === session else {
            session.close()
            throw MonitorSessionError.connectionFailed("连接已被取消")
        }

        let caps = MonitorCapabilities.parse(from: session.serverCaps)
        setState(.connected(endpoint, caps))

        // 尽力订阅设备端主动状态事件（不阻塞主连接流程）
        let log = onLog
        ioQueue.async {
            do {
                _ = try session.sendCommand("subscribe", params: ["keys": ["volume", "backlight"]], timeout: 3.0)
            } catch {
                log(.warn, "订阅设备事件失败 \(Self.describeError(error))")
            }
        }
        return caps
    }

    func disconnect() async {
        generation &+= 1
        teardownCurrentSession()
        setState(.disconnected)
    }

    private func teardownCurrentSession() {
        nonisolated(unsafe) let old = currentSession
        currentSession = nil
        currentEndpoint = nil
        old?.setStateEventHandler(nil)
        old?.setFailureHandler(nil)
        if let old {
            nonisolated(unsafe) let closingSession = old
            DispatchQueue.global(qos: .userInitiated).async { closingSession.close() }
        }
    }

    private func handleDeviceEvent(_ event: AgentStateEvent, generation eventGen: UInt64) {
        guard generation == eventGen else { return }
        var state = MonitorDeviceState()
        state.volume = event.volume
        state.muted = event.muted
        state.backlight = event.backlight
        publish(.deviceState(state, source: event.source))
    }

    private func handleSessionFailure(_ error: AgentClientError, generation eventGen: UInt64) {
        guard generation == eventGen else { return }
        onLog(.error, "会话意外断开 \(Self.describeError(error))")
        teardownCurrentSession()
        setState(.failed(Self.describeError(error)))
    }

    // MARK: - 强类型命令

    func ping() async throws -> TimeInterval {
        let start = Date()
        _ = try await send("ping", params: [:], timeout: 3.0)
        return Date().timeIntervalSince(start)
    }

    func fetchState() async throws -> MonitorDeviceState {
        try await fetchState(includeDesktop: false)
    }

    func fetchState(includeDesktop: Bool) async throws -> MonitorDeviceState {
        var params: [String: Any] = [:]
        if includeDesktop { params["desktop"] = true }
        let body = try await sendObject("state", params: params, timeout: 10.0)
        return Self.parseDeviceState(from: body)
    }

    func setVolume(_ value: Int, unmute: Bool) async throws -> MonitorDeviceState {
        let clamped = min(max(value, 0), 100)
        let body = try await sendObject(
            "volume.set",
            params: ["value": clamped, "unmute": unmute],
            timeout: 10.0)
        return Self.parseDeviceState(from: body)
    }

    func setMuted(_ muted: Bool) async throws -> MonitorDeviceState {
        let body = try await sendObject(
            "volume.mute",
            params: ["muted": muted],
            timeout: 10.0)
        return Self.parseDeviceState(from: body)
    }

    func setBacklight(_ value: Int) async throws -> Int {
        let clamped = min(max(value, 1), 100)
        let body = try await sendObject(
            "backlight.set",
            params: ["value": clamped],
            timeout: 10.0)
        if let number = body["backlight"] as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.intValue
        }
        return clamped
    }

    func rampBacklight(to value: Int, durationMs: Int) async throws {
        try requireCapability(\.backlightRamp, name: "backlight.ramp")
        let clamped = min(max(value, 1), 100)
        let duration = min(max(durationMs, 0), 2000)
        _ = try await send(
            "backlight.ramp",
            params: ["value": clamped, "durationMs": duration],
            timeout: 10.0)
    }

    func getSettings(_ keys: [String]) async throws -> [String: String] {
        try await getSettings(keys, namespace: "global")
    }

    func getSettings(_ keys: [String], namespace: String) async throws -> [String: String] {
        guard !keys.isEmpty else { return [:] }
        if namespace == "system" {
            try requireCapability(\.systemSettings, name: "setting.getBatch ns=system")
        }
        let body = try await sendObject(
            "setting.getBatch",
            params: ["keys": keys, "ns": namespace],
            timeout: 10.0)
        return Self.extractStringMap(body["values"] as? [String: Any] ?? [:])
    }

    func getSetting(_ key: String, namespace: String) async throws -> String {
        if namespace == "system" {
            try requireCapability(\.systemSettings, name: "setting.get ns=system")
        }
        let body = try await sendObject(
            "setting.get",
            params: ["key": key, "ns": namespace],
            timeout: 10.0)
        if let text = body["value"] as? String {
            return text
        }
        if let number = body["value"] as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "1" : "0"
            }
            return String(number.intValue)
        }
        return ""
    }

    func setSetting(_ key: String, value: String) async throws {
        try await setSetting(key, value: value, namespace: "global")
    }

    func setSetting(_ key: String, value: String, namespace: String) async throws {
        if namespace == "system" {
            try requireCapability(\.systemSettings, name: "setting.set ns=system")
        }
        _ = try await send(
            "setting.set",
            params: ["key": key, "value": value, "ns": namespace],
            timeout: 10.0)
    }

    func jniBatchGet(_ keys: [String]) async throws -> [String: String] {
        guard !keys.isEmpty else { return [:] }
        try requireCapability(\.jniRead, name: "jni.batchGet")
        let body = try await sendObject(
            "jni.batchGet",
            params: ["keys": keys],
            timeout: 12.0)
        return Self.extractStringMap(body["values"] as? [String: Any] ?? [:])
    }

    func videoSignalInfo() async throws -> VideoSignalInfo {
        try requireCapability(\.videoSignal, name: "video.info")
        let body = try await sendObject("video.info", params: [:], timeout: 5.0)
        guard let number = body["hdrType"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw MonitorSessionError.commandFailed("video.info 缺少 hdrType")
        }
        let isHDR: Bool
        if let flag = body["isHDR"] as? NSNumber {
            isHDR = CFGetTypeID(flag) == CFBooleanGetTypeID() ? flag.boolValue : flag.intValue == 1
        } else {
            isHDR = number.intValue != 0
        }
        return VideoSignalInfo(hdrType: number.intValue, isHDR: isHDR)
    }

    func frontSightRefresh() async throws {
        try requireCapability(\.frontSightRefresh, name: "frontsight.refresh")
        _ = try await send("frontsight.refresh", params: [:], timeout: 5.0)
    }

    func jniSet(_ key: String, value: Int, upd: Int = 3) async throws {
        try requireCapability(\.jniWrite, name: "jni.set")
        let result = try await send(
            "jni.set",
            params: ["key": key, "value": value, "upd": upd],
            timeout: 12.0)
        try Self.requireUnderlyingSuccess(result.body, command: "jni.set", key: key)
    }

    /// Agent 会把 MtkDaemon 的底层返回码放在 `raw` 里；非 0 说明固件拒绝写入。
    private static func requireUnderlyingSuccess(_ body: [String: Any],
                                                 command: String,
                                                 key: String) throws {
        let code: Int
        if let number = body["raw"] as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID() {
            code = number.intValue
        } else if let text = body["raw"] as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, trimmed != "null", let parsed = Int(trimmed) else {
                return
            }
            code = parsed
        } else {
            return
        }
        if code != 0 {
            throw MonitorSessionError.commandFailed("设备拒绝写入 \(key)（\(command) 返回 \(code)）")
        }
    }

    func jniColorGains(red: Int, green: Int, blue: Int) async throws {
        try requireCapability(\.jniWrite, name: "jni.colorGains")
        _ = try await send(
            "jni.colorGains",
            params: ["red": red, "green": green, "blue": blue],
            timeout: 12.0)
    }

    func jniHdrToneMapping(_ value: Int, upd: Int = 3) async throws {
        try requireCapability(\.jniWrite, name: "jni.hdrToneMapping")
        _ = try await send(
            "jni.hdrToneMapping",
            params: ["value": value, "upd": upd],
            timeout: 12.0)
    }

    func setColorfulLed(mode: String, illumination: Int?, colorTemp: Int?, colorValue: Int?) async throws {
        try requireCapability(\.colorfulLed, name: "light.set")
        var params: [String: Any] = ["mode": mode]
        if let illumination { params["illumination"] = illumination }
        if let colorTemp { params["colorTemp"] = colorTemp }
        if let colorValue { params["colorValue"] = colorValue }
        _ = try await send("light.set", params: params, timeout: 12.0)
    }

    func refreshPq() async throws {
        try requireCapability(\.pqRefresh, name: "pq.refresh")
        _ = try await send("pq.refresh", params: [:], timeout: 10.0)
    }

    func switchSource(_ input: Int) async throws {
        try requireCapability(\.sourceSwitch, name: "source.switch")
        _ = try await send("source.switch", params: ["input": input], timeout: 4.0)
    }

    func soundEffectGet() async throws -> SoundEffectState {
        try requireCapability(\.soundEffect, name: "soundEffectGet")
        let body = try await sendObject("soundEffectGet", params: [:], timeout: 10.0)
        guard let state = SoundEffectState(json: body) else {
            throw MonitorSessionError.invalidResponse
        }
        return state
    }

    func soundEffectSet(_ params: [String: Any]) async throws -> SoundEffectState {
        try requireCapability(\.soundEffect, name: "soundEffectSet")
        let body = try await sendObject("soundEffectSet", params: params, timeout: 12.0)
        guard let state = SoundEffectState(json: body) else {
            throw MonitorSessionError.invalidResponse
        }
        return state
    }

    func usbCSet(usbCType: Int?, usbPowerSupply: Int?) async throws {
        try requireCapability(\.usbCControl, name: "usbCSet")
        var params: [String: Any] = [:]
        if let usbCType { params["usbCType"] = usbCType }
        if let usbPowerSupply { params["usbPowerSupply"] = usbPowerSupply }
        guard !params.isEmpty else {
            throw MonitorSessionError.commandFailed("usbCSet 缺少参数")
        }
        _ = try await send("usbCSet", params: params, timeout: 15.0)
    }

    // MARK: - 内部请求桥接

    private func requireCapability(_ keyPath: KeyPath<MonitorCapabilities, Bool>,
                                   name: String) throws {
        guard case .connected(_, let caps) = _state else {
            throw MonitorSessionError.notConnected
        }
        guard caps[keyPath: keyPath] else {
            throw MonitorSessionError.unsupportedCapability(name)
        }
    }

    private func sendObject(_ cmd: String,
                            params: [String: Any],
                            timeout: TimeInterval) async throws -> [String: Any] {
        let result = try await send(cmd, params: params, timeout: timeout)
        return result.body
    }

    private func send(_ cmd: String,
                      params: [String: Any],
                      timeout: TimeInterval) async throws -> AgentCommandResult {
        guard let session = currentSession, case .connected = _state else {
            throw MonitorSessionError.notConnected
        }
        let myGen = generation
        let result: AgentCommandResult
        do {
            result = try await runOnIO {
                try session.sendCommand(cmd, params: params, timeout: timeout)
            }
        } catch {
            if let clientError = error as? AgentClientError, case .requestTimeout = clientError {
                onLog(.error, "命令 \(cmd) 响应超时")
            }
            if generation == myGen, Self.isFatalConnectionError(error) {
                onLog(.error, "命令 \(cmd) 触发断链 \(Self.describeError(error))")
                teardownCurrentSession()
                setState(.failed(Self.describeError(error)))
            }
            throw MonitorSessionError.commandFailed(Self.describeError(error))
        }
        guard generation == myGen, currentSession === session else {
            throw MonitorSessionError.notConnected
        }
        // TvService 没能真正执行（transact=false）时，即使 ok=true 也视为失败。
        if Self.boolValue(result.body["transact"]) == false {
            let note = result.body["note"] as? String ?? ""
            throw MonitorSessionError.commandFailed(
                note.isEmpty ? "设备端未执行 \(cmd)" : note)
        }
        return result
    }

    private func runOnIO<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            ioQueue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - 解析工具

    /// JSON 布尔与 0/1 都接受；字段缺失返回 nil。
    private static func boolValue(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue }
        return number.intValue != 0
    }

    private static func parseDeviceState(from map: [String: Any]) -> MonitorDeviceState {
        var state = MonitorDeviceState()
        if let number = map["volume"] as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID() {
            state.volume = number.intValue
        }
        if let muted = map["muted"] as? Bool { state.muted = muted }
        if let number = map["backlight"] as? NSNumber,
           CFGetTypeID(number) != CFBooleanGetTypeID() {
            state.backlight = number.intValue
        }
        if let desktop = map["desktopActive"] as? Bool {
            state.desktopActive = desktop
        }
        return state
    }

    private static func extractStringMap(_ map: [String: Any]) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in map {
            if let number = value as? NSNumber,
               CFGetTypeID(number) == CFBooleanGetTypeID() {
                result[key] = number.boolValue ? "1" : "0"
            } else if let number = value as? NSNumber {
                result[key] = String(number.intValue)
            } else if let text = value as? String {
                result[key] = text
            }
        }
        return result
    }

    private static func isFatalConnectionError(_ error: Error) -> Bool {
        guard let clientError = error as? AgentClientError else { return false }
        switch clientError {
        case .connectionClosed, .notAuthenticated, .malformedResponse,
             .transportFailed, .deviceIdentityChanged:
            return true
        default:
            return false
        }
    }

    private static func describeError(_ error: Error) -> String {
        if let sessionError = error as? MonitorSessionError {
            return sessionError.localizedDescription
        }
        if let clientError = error as? AgentClientError {
            switch clientError {
            case .requestTimeout: return "设备响应超时"
            case .connectTimeout: return "连接显示器超时"
            case .handshakeTimeout: return "握手认证超时"
            case .connectionClosed: return "与显示器的连接已断开"
            case .notAuthenticated: return "显示器尚未完成认证"
            case .credentialsNotFound, .credentialsCorrupt: return "配对凭据缺失或已损坏"
            case .authenticationFailed: return "设备身份认证失败"
            case .serverUnpaired: return "显示器端未完成配对"
            case .deviceIdentityChanged: return "显示器身份发生变化，请重新配对"
            case .malformedResponse, .malformedServerHello: return "协议校验失败"
            case .requestRejected(let message):
                return message.isEmpty ? "设备端拒绝了请求" : message
            default: return "连接异常（\(clientError)）"
            }
        }
        return error.localizedDescription
    }
}
