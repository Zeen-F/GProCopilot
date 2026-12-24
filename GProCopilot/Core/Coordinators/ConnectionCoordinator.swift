import AppKit
import Foundation
import Network

/// 显示器端 Agent 卸载流程的 UI 状态。
enum AgentUninstallState: Equatable {
    case idle
    case running
    case succeeded
    case failed(String)
}

/// 已保存显示器恢复的结果；只有会话连接失败才继续自动退避。
enum SavedRestoreOutcome: Equatable {
    case connected
    case failed
    case aborted
}

/// 负责显示器的发现、首次 ADB 配置与原生配对、日常无 ADB 重连、设备身份校验、
/// EDID 机型档案绑定与本机挂载检测。
@MainActor
final class ConnectionCoordinator: ObservableObject {
    typealias DiscoverHandler = @Sendable () async -> [MonitorCandidate]
    typealias ProvisionHandler = @Sendable (_ host: String, _ package: String,
                                            _ progress: @escaping (String) -> Void) -> Result<String, Error>
    typealias PairingHandler = @Sendable (_ host: String,
                                          _ package: String) -> Result<AgentCredentials, Error>
    typealias EDIDReader = @Sendable () -> MonitorEDIDReadResult
    typealias UninstallHandler = @Sendable (_ host: String, _ package: String) -> Result<Void, Error>
    typealias BundledVersionProvider = @Sendable () -> Int?
    typealias UpgradeConnectHandler = @Sendable (_ host: String) -> AdbConnectRetryResult
    typealias UpgradeAgentHandler = @Sendable (_ host: String, _ package: String) -> Result<Void, Error>
    typealias RestoreAdbDisabledHandler = @Sendable (_ host: String) -> Bool

    @Published private(set) var savedMonitor: SavedMonitor?
    @Published private(set) var candidates: [MonitorCandidate] = []
    @Published private(set) var isDiscovering = false
    @Published private(set) var isSetupInProgress = false
    @Published private(set) var setupMessage: String?
    @Published private(set) var setupError: String?
    @Published private(set) var sessionState: MonitorSessionState = .disconnected
    @Published private(set) var activeMonitorModel: MonitorModel = MonitorModelRegistry.unidentified
    @Published private(set) var monitorEDIDIdentifier: String?
    /// 无线识别到的销售名称（清洗后）；仅在无有效 EDID 档案时用于界面展示。
    @Published private(set) var activeSaleModelName: String?
    @Published private(set) var isMonitorAttachedToMac = false
    @Published private(set) var agentUninstallState: AgentUninstallState = .idle
    /// 卸载成功但清理不完整（例如未能恢复关闭显示器网络调试）时的轻量提示。
    @Published private(set) var agentUninstallWarning: String?
    @Published private(set) var agentUpgradeState: AgentUpgradeState = .idle

    let session: MonitorSessionProtocol
    let defaultPort: Int
    var onLog: ((LogLevel, String) -> Void)?
    var onAttachmentChanged: ((Bool) -> Void)?
    var onConnected: (() -> Void)?

    private let credentialsStore: AgentCredentialsStore
    private let defaults: UserDefaults
    private let discoverHandler: DiscoverHandler
    private let provisionHandler: ProvisionHandler
    private let pairingHandler: PairingHandler
    private let edidReader: EDIDReader
    private let uninstallHandler: UninstallHandler
    private let bundledVersionProvider: BundledVersionProvider
    private let upgradeConnectHandler: UpgradeConnectHandler
    private let upgradeAgentHandler: UpgradeAgentHandler
    private let restoreAdbDisabledHandler: RestoreAdbDisabledHandler
    private let networkMonitorEnabled: Bool
    private let networkReconnectDebounce: Duration
    private let reconnectBackoff: [Duration]
    private let pathMonitor = NWPathMonitor()
    private let pathQueue = DispatchQueue(label: "com.silencelee.gprocopilot.networkpath")
    private var isMonitoringNetwork = false
    private var hasReceivedInitialPath = false
    private var sessionTask: Task<Void, Never>?
    private var screenObserver: NSObjectProtocol?
    /// 自动/网络恢复共用同一个待执行任务与退避计数，避免两条路径互相打断。
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttempt = 0
    private var isAttemptingAutomaticReconnect = false
    private var workflowGeneration: UInt64 = 0
    /// 同一时间最多执行一个自动升级流程；失败过的目标/版本在手动重试或重启前不再重复触发。
    private var isAgentUpgradeInProgress = false
    private var failedUpgradeKeys: Set<String> = []
    private let pendingAdbRestoreStore: PendingAdbRestoreStore
    /// 最近一次 EDID 读取结果。媒体键每次按下都要匹配设备，不能每次都枚举 IOKit。
    private var lastEDIDResult: MonitorEDIDReadResult = .unavailable
    // Wired control is independent of Agent pairing and persistent profiles.
    private let cableDiscoveryEnabled: Bool
    @Published private(set) var cableDisplays: [CableMonitor] = []
    @Published private(set) var cableDisplay: CableMonitor?
    @Published private(set) var cableValues: CableValues?
    @Published private(set) var cableBusy = false
    @Published private(set) var cableModeBusy = false
    private let cableHDRController = DisplayHDRController()
    @Published private(set) var cableHDR = SystemHDRState.unsupported
    @Published private(set) var cableHDRTarget: Bool?
    private var readTask: Task<Void, Never>?
    private var cableGeneration = 0
    @Published private(set) var cableTargets: [CableParameter: Int] = [:]
    @Published private(set) var cableError: String?
    private var cableWriter: Task<Void, Never>?
    private var cableHUD: Set<CableParameter> = []

    var wiredControlAvailable: Bool {
        cableDisplay != nil && !isConnected && savedMonitor == nil && !isSetupInProgress
    }

    func cableValue(_ key: CableParameter) -> Int? {
        cableTargets[key] ?? cableValues?[key]
    }

    func adjustCable(_ key: CableParameter, direction: Int, media: Bool = false) {
        guard key == .brightness || key == .contrast, let value = cableValue(key),
              let scale = cableValues?.readings[key], wiredControlAvailable else { return }
        let target = media && scale.maximum >= 16
            ? MediaKeyLevels.target(current: value, direction: direction, range: 1...100)
            : scale.shortcut(from: value, direction: direction)
        setCable(key, target: target, hud: true)
    }

    // Only user actions enqueue writes. Repeated changes replace the queued value
    // for that parameter, never the other slider or a verified hardware reading.
    func setCable(_ key: CableParameter, target: Int, hud: Bool = false) {
        guard wiredControlAvailable, !cableModeBusy, let monitor = cableDisplay, key != .preset,
              cableValues?.allows(key, target: target) == true, target != cableValue(key) else { return }
        guard let current = cableValues?.readings[key], let level = current.at(target) else { return }
        let target = level.percent
        guard target != cableValue(key) else { return }
        cableError = nil
        cableTargets[key] = target
        if hud {
            cableHUD.insert(key)
            TopCapsuleHUD.shared.showLevel(symbol: key.icon, title: key.title,
                fraction: MediaKeyLevels.fraction(target), valueText: "\(target)%")
        }
        guard cableWriter == nil else { return }
        let generation = cableGeneration
        cableWriter = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(70))
            guard let self, !Task.isCancelled, generation == self.cableGeneration else { return }
            var needsRefresh = false
            defer {
                if generation == self.cableGeneration {
                    self.cableWriter = nil
                    self.cableTargets = [:]
                    self.cableHUD = []
                    if needsRefresh { self.readCableValues(force: true, clearError: false) }
                }
            }
            var last: CableParameter?
            while !Task.isCancelled, self.wiredControlAvailable, self.cableDisplay == monitor,
                  let parameter = (self.cableTargets.keys.first { $0 != last } ?? self.cableTargets.keys.first),
                  let wanted = self.cableTargets[parameter],
                  let current = self.cableValues?.readings[parameter] {
                last = parameter
                let reading = await CableReader.shared.change(parameter, to: wanted, expected: current,
                                                               preset: self.cableValues?.color, on: monitor)
                let actual = reading?.percent
                guard !Task.isCancelled, generation == self.cableGeneration,
                      self.wiredControlAvailable, self.cableDisplay == monitor else { return }
                self.cableValues?.readings[parameter] = reading
                if actual != nil { self.cableValues?.measuredAt = Date() }
                if actual != wanted {
                    if actual == nil { needsRefresh = true }
                    self.cableError = actual.map { "\(parameter.title)未调到目标值，屏幕当前为 \($0)%。" }
                        ?? "未能确认\(parameter.title)，请刷新后重试。"
                    if self.cableHUD.contains(parameter) {
                        TopCapsuleHUD.shared.showStatus(title: parameter.title, value: "未确认")
                    }
                }
                if actual != wanted || self.cableTargets[parameter] == wanted {
                    self.cableTargets[parameter] = nil
                    self.cableHUD.remove(parameter)
                }
            }
        }
    }

    // Changing a preset may change all three gain levels. Keep discrete changes
    // separate from coalesced sliders and refresh every reading before editing again.
    func setCableColor(_ target: CableColor) {
        guard let current = cableValues?.readings[.preset], current.raw != target.rawValue,
              cableValues?.allows(.preset, target: target.rawValue) == true else { return }
        changeCableMode { monitor in
            let actual = await CableReader.shared.change(.preset, to: target.rawValue,
                                                         expected: current, on: monitor)
            return actual?.raw == target.rawValue ? nil : "显示器未确认色温更改，请核对屏幕菜单。"
        }
    }

    func switchCableInput(to target: CableInput, from current: CableInput, on display: CableMonitor) {
        guard cableDisplay == display, current != target, cableValues?.input == current,
              cableValues?.options.inputs.contains(target) == true else { return }
        changeCableMode { monitor in
            switch await CableReader.shared.switchInput(to: target, expected: current, on: monitor) {
            case .confirmed: return nil
            case .unavailable: return "输入源已变化或暂不可用，未发送切换指令。"
            case .unverified: return "未能确认切换结果。如需切回，请用显示器按键选择原输入源。"
            }
        }
    }

    // System HDR belongs to the selected CG display. Never send a monitor picture-mode command.
    func setCableHDR(_ enabled: Bool, on display: CableMonitor) {
        guard cableDisplay == display, cableHDR.isSupported, cableHDR.isEnabled != enabled else { return }
        changeCableMode { [weak self] monitor in
            guard let self, !Task.isCancelled, self.wiredControlAvailable, display == monitor,
                  self.cableDisplay == monitor, CableMonitor.online().contains(monitor) else {
                return "显示器连接已变化，请重新选择显示器。"
            }
            let controller = self.cableHDRController
            self.cableHDRTarget = enabled
            guard controller.setEnabled(enabled, for: monitor.displayID) else {
                return "macOS 未接受 HDR 切换，请在系统显示器设置中检查。"
            }
            // A successful setter call only starts link renegotiation. Verify the same display.
            for delay in [900, 600, 900, 1000] {
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled, self.cableDisplay == monitor else { return nil }
                guard CableMonitor.online().contains(monitor) else { continue }
                let actual = controller.queryState(for: monitor.displayID)
                if actual.isSupported, actual.isEnabled == enabled {
                    self.cableHDR = actual
                    return nil
                }
            }
            return "未能确认 HDR 状态，请在系统显示器设置中检查。"
        }
    }

    private func refreshCableHDR(_ monitor: CableMonitor) {
        let current = cableHDRController.queryState(for: monitor.displayID)
        if current != cableHDR { cableHDR = current }
    }

    private func changeCableMode(_ action: @escaping @MainActor @Sendable (CableMonitor) async -> String?) {
        guard wiredControlAvailable, let monitor = cableDisplay, !cableBusy, !cableModeBusy,
              cableTargets.isEmpty, cableWriter == nil else { return }
        let generation = cableGeneration
        cableModeBusy = true
        cableError = nil
        cableWriter = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let error = await action(monitor)
            guard let self, !Task.isCancelled, self.cableGeneration == generation else { return }
            defer {
                if self.cableGeneration == generation {
                    self.cableWriter = nil
                    self.cableHDRTarget = nil
                    self.cableModeBusy = false
                }
            }
            guard self.wiredControlAvailable, self.cableDisplay == monitor else { return }
            let values = await CableReader.shared.measure(monitor)
            guard !Task.isCancelled, self.cableGeneration == generation,
                  self.wiredControlAvailable, self.cableDisplay == monitor else { return }
            self.refreshCableHDR(monitor)
            self.cableValues = values
            self.cableError = error
        }
    }

    private func cancelCableWrites() {
        cableHDRTarget = nil
        cableModeBusy = false
        cableWriter?.cancel()
        cableWriter = nil
        cableTargets = [:]
        cableHUD = []
        cableError = nil
    }

    func readCableValues(force: Bool = false, clearError: Bool = true) {
        guard let display = cableDisplay, wiredControlAvailable, !cableBusy, !cableModeBusy, cableTargets.isEmpty else { return }
        refreshCableHDR(display)
        if force && clearError { cableError = nil }
        if !force, let previous = cableValues, Date().timeIntervalSince(previous.measuredAt) < 3 { return }
        let generation = cableGeneration
        cableBusy = true
        readTask = Task { [weak self] in
            let values = await CableReader.shared.measure(display, refreshOptions: force)
            guard let self, !Task.isCancelled, self.cableGeneration == generation else { return }
            self.cableBusy = false
            guard !self.isConnected, self.cableDisplay == display else { return }
            if self.cableTargets.isEmpty { self.cableValues = values }
        }
    }

    func selectCableDisplay(_ monitor: CableMonitor) {
        guard wiredControlAvailable, !cableModeBusy, cableTargets.isEmpty,
              cableDisplays.contains(monitor), CableMonitor.online().contains(monitor) else { return }
        updateCableDisplay(monitor)
    }

    private func refreshCableDisplays() {
        guard cableDiscoveryEnabled else { return }
        let candidates = CableMonitor.online()
        if cableDisplays != candidates { cableDisplays = candidates }
        updateCableDisplay(CableMonitor.choose(candidates, keeping: cableDisplay, main: CGMainDisplayID()))
    }

    private func updateCableDisplay(_ current: CableMonitor?) {
        if current != cableDisplay {
            cableGeneration &+= 1
            cancelCableWrites()
            readTask?.cancel()
            cableBusy = false
            cableValues = nil
            cableHDR = .unsupported
            cableDisplay = current
        }
        readCableValues()
    }
    private var saleNameRefreshTask: Task<Void, Never>?
    private var saleNameRefreshKey: String?

    init(session: MonitorSessionProtocol,
         provisioner: AdbProvisioner? = nil,
         credentialsStore: AgentCredentialsStore = FileAgentCredentialsStore(),
         defaults: UserDefaults = .standard,
         defaultPort: Int = Int(AgentIdentity.port),
         discoverHandler: DiscoverHandler? = nil,
         provisionHandler: ProvisionHandler? = nil,
         pairingHandler: PairingHandler? = nil,
         uninstallHandler: UninstallHandler? = nil,
         edidReader: EDIDReader? = nil,
         bundledVersionProvider: BundledVersionProvider? = nil,
         upgradeConnectHandler: UpgradeConnectHandler? = nil,
         upgradeAgentHandler: UpgradeAgentHandler? = nil,
         restoreAdbDisabledHandler: RestoreAdbDisabledHandler? = nil,
         networkMonitorEnabled: Bool = true,
         networkReconnectDebounce: Duration = .milliseconds(1500),
         reconnectBackoff: [Duration] = [.seconds(3), .seconds(8), .seconds(20)]) {
        self.session = session
        self.credentialsStore = credentialsStore
        self.defaults = defaults
        self.pendingAdbRestoreStore = PendingAdbRestoreStore(defaults: defaults)
        self.defaultPort = defaultPort
        self.networkMonitorEnabled = networkMonitorEnabled
        self.networkReconnectDebounce = networkReconnectDebounce
        self.reconnectBackoff = reconnectBackoff

        let activeProvisioner = provisioner ?? AdbProvisioner()
        self.discoverHandler = discoverHandler ?? {
            let hosts = await LanMonitorScanner.scan(port: 5555)
            return hosts
                .compactMap { activeProvisioner.probeMonitor(at: $0) }
                .filter(\.isLikelyMonitor)
        }
        self.provisionHandler = provisionHandler ?? { host, package, progress in
            activeProvisioner.provisionMonitor(host: host, package: package, progress: progress)
        }
        self.pairingHandler = pairingHandler ?? { host, package in
            activeProvisioner.pairMonitor(host: host, package: package)
        }
        self.uninstallHandler = uninstallHandler ?? { host, package in
            activeProvisioner.uninstallAgent(host: host, package: package)
        }
        self.cableDiscoveryEnabled = edidReader == nil && NSClassFromString("XCTestCase") == nil
        self.edidReader = edidReader ?? { MonitorEDIDReader.readCurrentMonitor() }
        self.bundledVersionProvider = bundledVersionProvider ?? {
            AdbProvisioner.bundledAgentVersionCode()
        }
        self.upgradeConnectHandler = upgradeConnectHandler ?? { host in
            activeProvisioner.connectWithRetry(host: host)
        }
        self.upgradeAgentHandler = upgradeAgentHandler ?? { host, package in
            activeProvisioner.upgradeAgentInPlace(host: host, package: package)
        }
        self.restoreAdbDisabledHandler = restoreAdbDisabledHandler ?? { host in
            activeProvisioner.setAdbEnabledViaShell(host: host, enabled: false)
        }

        self.savedMonitor = MonitorConnectionPreferences.load(from: defaults)
        refreshAttachmentState()
        rebuildActiveMonitorProfileCache()
    }

    deinit {
        readTask?.cancel()
        cableWriter?.cancel()
        sessionTask?.cancel()
        reconnectTask?.cancel()
        saleNameRefreshTask?.cancel()
        if isMonitoringNetwork {
            pathMonitor.cancel()
        }
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    /// 启动对底层会话状态与 macOS 显示器插拔事件的监听。
    func start() async {
        if sessionTask == nil {
            let stream = await session.subscribe()
            // 先同步应用当前状态，再开始消费后续变化；顺序确定，不受调度影响。
            handleSessionStateChanged(await session.state)
            sessionTask = Task { [weak self] in
                for await event in stream {
                    guard let self else { break }
                    if case .stateChanged(let state) = event {
                        self.handleSessionStateChanged(state)
                    }
                }
            }
        }
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshAttachmentState()
                    self?.refreshActiveMonitorProfileIfPossible()
                }
            }
        }
        startNetworkMonitorIfNeeded()
    }

    /// 监听网络路径变化：回到显示器所在局域网后，防抖自动恢复已保存的连接。
    private func startNetworkMonitorIfNeeded() {
        guard networkMonitorEnabled, !isMonitoringNetwork else { return }
        isMonitoringNetwork = true
        hasReceivedInitialPath = false
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                // 启动时的首个回调只是当前基线；启动恢复已由 AppState 发起。
                guard self.hasReceivedInitialPath else {
                    self.hasReceivedInitialPath = true
                    return
                }
                self.handleNetworkPathUpdate(isSatisfied: satisfied)
            }
        }
        pathMonitor.start(queue: pathQueue)
    }

    /// 网络路径变化的内部入口（测试可直接调用）。
    func handleNetworkPathUpdate(isSatisfied: Bool) {
        guard isSatisfied else {
            reconnectTask?.cancel()
            reconnectTask = nil
            return
        }
        guard savedMonitor != nil,
              !isConnected,
              !isSetupInProgress,
              !isAttemptingAutomaticReconnect else { return }

        // 网络变化是新的连接机会：重新开始退避链，并防抖恢复一次。
        reconnectAttempt = 0
        scheduleReconnect(delay: networkReconnectDebounce,
                          logMessage: "网络已恢复，自动重连已保存的显示器")
    }

    var isConnected: Bool { sessionState.isConnected }
    var capabilities: MonitorCapabilities { sessionState.capabilities }
    var authenticatedEndpoint: AgentEndpoint? { sessionState.endpoint }

    /// 当前已验证显示器的稳定身份（用于预设与记忆归属）。
    var currentMonitorIdentity: String? {
        if let deviceId = savedMonitor?.deviceId, !deviceId.isEmpty {
            return deviceId
        }
        return savedMonitor?.host
    }

    /// 用于屏幕与音频输出名称匹配的 EDID 产品名、机型名和注册表产品名。
    var autoMatchKeywords: [String] {
        MonitorAutoMatch.keywords(
            edidProductName: lastEDIDResult.identity?.productName,
            modelName: activeMonitorModel.isIdentified ? activeMonitorModel.displayName : nil,
            registryProductName: MonitorModelRegistry.edidProductName)
    }

    // MARK: - 发现

    func discoverMonitors() async {
        guard !isDiscovering, !isAgentUpgradeInProgress else { return }
        agentUninstallState = .idle
        isDiscovering = true
        setupError = nil
        let saved = savedMonitor
        let handler = discoverHandler
        let found = await Task.detached(priority: .userInitiated) {
            let discovered = await handler()
            return Self.rankCandidates(discovered, matching: saved)
        }.value
        candidates = found
        isDiscovering = false
        if found.isEmpty {
            onLog?(.info, "未发现局域网内开启网络调试的 Redmi 显示器")
        } else {
            onLog?(.info, "发现 \(found.count) 台候选显示器")
        }
    }

    // MARK: - 首次配置与配对

    func setupMonitor(_ candidate: MonitorCandidate) async {
        guard !isAgentUpgradeInProgress else { return }
        workflowGeneration &+= 1
        let gen = workflowGeneration
        cancelAutomaticReconnect()
        resetSaleNameRefresh()
        agentUninstallState = .idle
        cancelCableWrites()
        isSetupInProgress = true
        setupError = nil
        setupMessage = "正在配置显示器 Agent..."

        if sessionState != .disconnected {
            await session.disconnect()
            guard workflowGeneration == gen else { return }
            sessionState = .disconnected
            rebuildActiveMonitorProfileCache()
        }

        let host = candidate.host
        let port = defaultPort
        let package = AgentIdentity.package
        let provision = provisionHandler
        let pair = pairingHandler

        defer {
            if workflowGeneration == gen {
                isSetupInProgress = false
            }
        }

        // ADB 部署并启动 Agent。
        let provisionResult = await Task.detached(priority: .userInitiated) { [weak self] in
            provision(host, package) { [weak self] msg in
                Task { @MainActor [weak self] in
                    guard let self, self.workflowGeneration == gen else { return }
                    self.setupMessage = msg
                }
            }
        }.value

        guard workflowGeneration == gen else { return }
        switch provisionResult {
        case .success:
            break
        case .failure(let error):
            setupMessage = nil
            setupError = error.localizedDescription
            onLog?(.error, "配置失败：\(error.localizedDescription)")
            return
        }

        let endpoint: AgentEndpoint
        do {
            endpoint = try AgentEndpoint(host: host, port: port)
        } catch {
            setupMessage = nil
            setupError = "显示器地址无效：\(host):\(port)"
            return
        }

        // 2. 原生配对：Mac 生成 Token → 设备端确认 → 同步拿回 deviceId
        setupMessage = "正在配对并生成凭据..."
        let pairResult = await Task.detached(priority: .userInitiated) {
            pair(host, package)
        }.value
        guard workflowGeneration == gen else { return }
        let credentials: AgentCredentials
        switch pairResult {
        case .success(let value):
            credentials = value
        case .failure(let error):
            setupMessage = nil
            setupError = error.localizedDescription
            onLog?(.error, "配对失败：\(error.localizedDescription)")
            return
        }

        do {
            try credentialsStore.save(credentials)
        } catch {
            setupMessage = nil
            setupError = "凭据保存失败：\(error.localizedDescription)"
            onLog?(.error, "凭据保存失败")
            return
        }

        // 3. 建立 v3 会话认证（挑战-响应 + deviceId 强校验）
        setupMessage = "正在连接并验证设备身份..."
        let caps: MonitorCapabilities
        do {
            caps = try await session.connect(to: endpoint, credentials: credentials)
        } catch {
            try? credentialsStore.delete(deviceId: credentials.deviceId)
            guard workflowGeneration == gen else { return }
            setupMessage = nil
            setupError = error.localizedDescription
            onLog?(.warn, "连接失败：\(error.localizedDescription)")
            return
        }

        guard workflowGeneration == gen else { return }
        sessionState = .connected(endpoint, caps)

        // 4. 持久化 SavedMonitor + EDID 档案
        let edidResult = edidReader()
        let newProfile = MonitorProfile.make(from: edidResult)
        // 同一 deviceId 重配且本次无 EDID 时，不得用 nil 覆盖既有档案/Sale 名称。
        let previousSameDevice = savedMonitor?.deviceId == credentials.deviceId
            ? savedMonitor : nil
        let profile = newProfile ?? previousSameDevice?.profile

        let record = SavedMonitor(
            host: endpoint.canonicalHost,
            port: Int(endpoint.port),
            deviceId: credentials.deviceId,
            model: candidate.model,
            adbSerial: candidate.serial,
            packageName: package,
            profile: profile,
            saleModelName: previousSameDevice?.saleModelName)
        savedMonitor = record
        MonitorConnectionPreferences.save(record, to: defaults)
        candidates = []
        setupMessage = nil
        setupError = nil
        agentUpgradeState = .idle
        failedUpgradeKeys.removeAll()
        refreshAttachmentState()
        rebuildActiveMonitorProfileCache()
        scheduleSaleNameRefresh()
        onLog?(.info, "已配置并连接显示器 \(record.host)")
        cancelAutomaticReconnect()
        onConnected?()
    }

    // MARK: - 日常无 ADB 重连

    @discardableResult
    func restoreSavedMonitor(forceUpgradeAttempt: Bool = false) async -> SavedRestoreOutcome {
        guard !isAgentUpgradeInProgress, !isSetupInProgress else { return .aborted }
        guard let saved = savedMonitor else { return .aborted }
        workflowGeneration &+= 1
        let gen = workflowGeneration
        resetSaleNameRefresh()
        agentUninstallState = .idle
        isSetupInProgress = true
        setupError = nil
        setupMessage = "正在连接已保存的显示器..."

        defer {
            if workflowGeneration == gen {
                isSetupInProgress = false
                setupMessage = nil
            }
        }

        let endpoint: AgentEndpoint
        do {
            endpoint = try AgentEndpoint(host: saved.host, port: saved.port)
        } catch {
            setupError = "已保存的显示器地址无效"
            onLog?(.warn, "已保存的显示器地址无效")
            return .aborted
        }

        guard let deviceId = saved.deviceId, !deviceId.isEmpty else {
            setupError = "缺少配对凭据，请重新配置显示器"
            onLog?(.warn, "缺少配对凭据，请重新配置显示器")
            return .aborted
        }
        let credentials: AgentCredentials
        do {
            guard let loaded = try credentialsStore.load(deviceId: deviceId) else {
                setupError = "缺少配对凭据，请重新配置显示器"
                onLog?(.warn, "缺少配对凭据，请重新配置显示器")
                return .aborted
            }
            credentials = loaded
        } catch {
            setupError = "配对凭据已损坏，请重新配置显示器"
            onLog?(.error, "配对凭据已损坏，请重新配置显示器")
            return .aborted
        }

        let caps: MonitorCapabilities
        do {
            caps = try await session.connect(to: endpoint, credentials: credentials)
        } catch {
            guard workflowGeneration == gen else { return .aborted }
            setupError = error.localizedDescription
            onLog?(.warn, "重连显示器失败：\(error.localizedDescription)")
            return .failed
        }

        guard workflowGeneration == gen else { return .aborted }

        if pendingAdbRestoreStore.hasPending(deviceId: deviceId, host: saved.host) {
            let restored = await makeUpgradeCoordinator().restorePendingAdbDisabled(
                workflowGeneration: gen,
                deviceId: deviceId,
                host: saved.host,
                endpoint: endpoint,
                credentials: credentials)
            guard workflowGeneration == gen else { return .aborted }
            if restored {
                pendingAdbRestoreStore.clear(deviceId: deviceId, host: saved.host)
                if case .failed = agentUpgradeState {
                    agentUpgradeState = .idle
                }
                onLog?(.info, "已恢复此前未完成的显示器 ADB 关闭设置")
            } else {
                agentUpgradeState = .failed("未能恢复显示器 ADB 关闭状态，请检查连接后重试")
                onLog?(.warn, "恢复待关闭的 ADB 开关失败，保留告警以便重试")
            }
        }

        var effectiveCaps = caps
        if let bundledVersion = bundledVersionProvider(),
           AgentUpgradePolicy.shouldUpgrade(remoteVersionCode: caps.versionCode,
                                            bundledVersionCode: bundledVersion) {
            let targetKey = Self.upgradeKey(saved: saved,
                                            remoteVersionCode: caps.versionCode,
                                            bundledVersionCode: bundledVersion)
            let shouldAttempt = forceUpgradeAttempt || !failedUpgradeKeys.contains(targetKey)
            if shouldAttempt && !isAgentUpgradeInProgress {
                sessionState = .connected(endpoint, caps)
                agentUpgradeState = .upgrading
                setupMessage = "正在自动更新显示器端服务…"
                isAgentUpgradeInProgress = true
                let outcome = await performAgentUpgrade(saved: saved,
                                                        endpoint: endpoint,
                                                        credentials: credentials,
                                                        caps: caps,
                                                        bundledVersion: bundledVersion,
                                                        workflowGeneration: gen)
                isAgentUpgradeInProgress = false
                let stillOwnsTarget = workflowGeneration == gen
                    && savedMonitor?.deviceId == saved.deviceId
                    && savedMonitor?.host == saved.host

                guard stillOwnsTarget else {
                    if agentUpgradeState == .upgrading { agentUpgradeState = .idle }
                    return .aborted
                }
                switch outcome {
                case .upgraded(let newCaps):
                    agentUpgradeState = .succeeded
                    effectiveCaps = newCaps
                    sessionState = .connected(endpoint, newCaps)
                    onLog?(.info,
                           "显示器端 Agent 已自动升级到版本 \(newCaps.versionCode) 并恢复连接")
                case .failed(let message, let connectedCaps):
                    failedUpgradeKeys.insert(targetKey)
                    agentUpgradeState = .failed(message)
                    onLog?(.error, "显示器端 Agent 自动升级失败：\(message)")
                    if let connectedCaps {
                        effectiveCaps = connectedCaps
                        sessionState = .connected(endpoint, connectedCaps)
                    } else {
                        setupError = message
                        return .failed
                    }
                case .aborted:
                    if agentUpgradeState == .upgrading { agentUpgradeState = .idle }
                    return .aborted
                }
                setupMessage = "正在连接已保存的显示器..."
            } else if !shouldAttempt {
                onLog?(.info,
                       "跳过已失败的自动升级（等待手动重试）：设备版本 \(caps.versionCode)，"
                       + "内置版本 \(bundledVersion)")
            }
        }

        guard workflowGeneration == gen else { return .aborted }
        sessionState = .connected(endpoint, effectiveCaps)

        candidates = []
        setupError = nil
        refreshAttachmentState()
        refreshActiveMonitorProfileIfPossible()
        rebuildActiveMonitorProfileCache()
        scheduleSaleNameRefresh()
        onLog?(.info, "已重新连接显示器 \(saved.host)")
        cancelAutomaticReconnect()
        onConnected?()
        return .connected
    }

    // MARK: - 显示器端 Agent 自动升级

    /// 手动重试升级：清除失败冷却并强制走一次升级流程。
    func retryAgentUpgrade() async {
        guard savedMonitor != nil, !isSetupInProgress, !isAgentUpgradeInProgress else { return }
        failedUpgradeKeys.removeAll()
        // 失败提示保留到待恢复 ADB 或升级流程确认成功后再清除。
        await restoreSavedMonitor(forceUpgradeAttempt: true)
    }

    private func makeUpgradeCoordinator() -> AgentUpgradeCoordinator {
        AgentUpgradeCoordinator(
            session: session,
            connectAdb: upgradeConnectHandler,
            upgradeAgent: upgradeAgentHandler,
            restoreAdbViaShell: restoreAdbDisabledHandler,
            logger: { [weak self] level, message in
                self?.onLog?(level, message)
            },
            now: Date.init,
            pendingRestoreStore: pendingAdbRestoreStore,
            validateOwnership: { [weak self] generation, deviceId, host in
                guard let self else { return false }
                return self.workflowGeneration == generation
                    && self.savedMonitor?.deviceId == deviceId
                    && self.savedMonitor?.host == host
            })
    }

    private func performAgentUpgrade(saved: SavedMonitor,
                                     endpoint: AgentEndpoint,
                                     credentials: AgentCredentials,
                                     caps: MonitorCapabilities,
                                     bundledVersion: Int,
                                     workflowGeneration: UInt64) async -> AgentUpgradeOutcome {
        let package = saved.packageName.isEmpty ? AgentIdentity.package : saved.packageName
        let coordinator = makeUpgradeCoordinator()
        return await coordinator.execute(AgentUpgradeRequest(
            host: saved.host,
            endpoint: endpoint,
            credentials: credentials,
            package: package,
            remoteVersionCode: caps.versionCode,
            bundledVersionCode: bundledVersion,
            workflowGeneration: workflowGeneration,
            deviceId: saved.deviceId ?? ""))
    }

    private static func upgradeKey(saved: SavedMonitor,
                                   remoteVersionCode: Int,
                                   bundledVersionCode: Int) -> String {
        "\(saved.host):\(saved.port)|\(saved.deviceId ?? "")|\(saved.packageName)|"
            + "\(remoteVersionCode)->\(bundledVersionCode)"
    }

    // MARK: - 忘记已保存显示器

    @discardableResult
    func forgetSavedMonitor(preservingUninstallState: Bool = false) async -> Bool {
        if isSetupInProgress && !isAgentUpgradeInProgress && !preservingUninstallState {
            onLog?(.warn, "正在配置或卸载显示器，暂不能忘记已保存的显示器")
            return false
        }
        workflowGeneration &+= 1
        cancelAutomaticReconnect()
        resetSaleNameRefresh()
        if !preservingUninstallState {
            agentUninstallState = .idle
            agentUninstallWarning = nil
        }
        let previous = savedMonitor
        let pendingDeviceId: String? = previous?.deviceId.flatMap { $0.isEmpty ? nil : $0 }
        let pendingCleanupHost = pendingDeviceId.flatMap { pendingAdbRestoreStore.host(for: $0) }
        await session.disconnect()
        sessionState = .disconnected
        if let pendingDeviceId {
            try? credentialsStore.delete(deviceId: pendingDeviceId)
        }
        savedMonitor = nil
        candidates = []
        if !preservingUninstallState {
            isSetupInProgress = false
            setupMessage = nil
            setupError = nil
        }
        agentUpgradeState = .idle
        failedUpgradeKeys.removeAll()
        MonitorConnectionPreferences.clear(from: defaults)
        rebuildActiveMonitorProfileCache()
        var pendingRestoreSucceeded = true
        if let pendingCleanupHost, let pendingDeviceId {
            let handler = restoreAdbDisabledHandler
            let restored = await Task.detached(priority: .utility) {
                handler(pendingCleanupHost)
            }.value
            pendingRestoreSucceeded = restored
            if restored {
                pendingAdbRestoreStore.clear(deviceId: pendingDeviceId, host: pendingCleanupHost)
            } else {
                // 设备已被忘记后没有任何后续重连/启动流程会消费这条孤立记录；
                // 告警已无法自动关闭后清除，避免永久残留的死 pending。
                pendingAdbRestoreStore.clear(deviceId: pendingDeviceId, host: pendingCleanupHost)
                onLog?(.warn, "未能自动关闭显示器网络调试，请在显示器设置中手动关闭")
            }
        }
        onLog?(.info, "已忘记已保存的显示器与配对凭据")
        return pendingRestoreSucceeded
    }

    // MARK: - 卸载显示器端 Agent

    /// 通过无线 ADB 卸载显示器端 Agent，成功后清理本机保存的配对凭据。
    func uninstallAgent() async {
        guard let saved = savedMonitor else {
            agentUninstallState = .failed("尚未配置显示器")
            return
        }
        guard !isSetupInProgress else { return }

        workflowGeneration &+= 1
        let gen = workflowGeneration
        cancelAutomaticReconnect()
        isSetupInProgress = true
        setupError = nil
        setupMessage = "正在卸载显示器端 Agent..."
        agentUninstallWarning = nil
        agentUninstallState = .running

        let deviceId = saved.deviceId ?? ""
        let package = saved.packageName.isEmpty ? AgentIdentity.package : saved.packageName
        var didTemporarilyEnableAdb = false

        // 在线时可先通过现有 Agent 会话确认并临时开启网络 ADB；
        // 离线时跳过 RPC，保留纯 ADB 人工救砖路径。
        if isConnected, !deviceId.isEmpty {
            let raw = (try? await session.getSetting("adb_enabled", namespace: "global")) ?? ""
            guard workflowGeneration == gen else {
                logAbandonedUninstall(didTemporarilyEnableAdb: didTemporarilyEnableAdb,
                                      host: saved.host)
                return
            }
            if raw.trimmingCharacters(in: .whitespacesAndNewlines) == "0" {
                // 先持久化补偿意图，再临时开启，避免中途异常退出丢失关闭义务。
                pendingAdbRestoreStore.mark(deviceId: deviceId, host: saved.host)
                didTemporarilyEnableAdb = true
                setupMessage = "正在临时开启显示器网络调试..."
                var adbEnableConfirmed = false
                do {
                    try await session.setSetting("adb_enabled", value: "1", namespace: "global")
                    adbEnableConfirmed = true
                    onLog?(.info, "卸载前临时开启显示器网络调试（global/adb_enabled=1）")
                } catch {
                    onLog?(.warn, "卸载前临时开启显示器网络调试失败：\(error.localizedDescription)")
                }
                guard workflowGeneration == gen else {
                    logAbandonedUninstall(didTemporarilyEnableAdb: didTemporarilyEnableAdb,
                                          host: saved.host)
                    return
                }
                if adbEnableConfirmed {
                    let connect = upgradeConnectHandler
                    let host = saved.host
                    let retry = await Task.detached(priority: .userInitiated) {
                        connect(host)
                    }.value
                    guard workflowGeneration == gen else {
                        logAbandonedUninstall(didTemporarilyEnableAdb: didTemporarilyEnableAdb,
                                              host: saved.host)
                        return
                    }
                    if !retry.connected {
                        onLog?(.warn,
                               "临时开启 ADB 后连接重试未确认（尝试 \(retry.attempts) 次，最后状态：\(retry.lastState)），继续卸载流程")
                    }
                }
            }
        }

        guard workflowGeneration == gen else {
            logAbandonedUninstall(didTemporarilyEnableAdb: didTemporarilyEnableAdb,
                                  host: saved.host)
            return
        }
        setupMessage = "正在卸载显示器端 Agent..."
        let handler = uninstallHandler
        let result = await Task.detached(priority: .userInitiated) {
            handler(saved.host, package)
        }.value

        guard workflowGeneration == gen else {
            // 已被其他工作流接管：不得清理接管方的进行中状态；临时开启的 ADB 保留 pending 补偿。
            logAbandonedUninstall(didTemporarilyEnableAdb: didTemporarilyEnableAdb,
                                  host: saved.host)
            return
        }

        switch result {
        case .success:
            // 保持 running / isSetupInProgress 直到 ADB 恢复结束，避免恢复期间状态闪烁或并发重入。
            let restoreSucceeded = await forgetSavedMonitor(preservingUninstallState: true)
            isSetupInProgress = false
            setupMessage = nil
            agentUninstallState = .succeeded
            if restoreSucceeded {
                onLog?(.info, "已卸载显示器端 Agent 并清理本机配对凭据")
            } else {
                let warning = "Agent 已卸载，但未能自动关闭显示器网络调试，请在显示器设置中手动关闭"
                agentUninstallWarning = warning
                onLog?(.warn, warning)
            }
        case .failure(let error):
            isSetupInProgress = false
            setupMessage = nil
            if didTemporarilyEnableAdb {
                let restored = await rollbackUninstallAdbDisabled(
                    deviceId: deviceId,
                    host: saved.host,
                    port: saved.port,
                    workflowGeneration: gen)
                if restored {
                    pendingAdbRestoreStore.clear(deviceId: deviceId, host: saved.host)
                    onLog?(.info, "卸载失败，已恢复关闭显示器网络调试")
                } else {
                    onLog?(.warn, "卸载失败，且未能恢复关闭显示器网络调试；保留补偿记录待后续处理")
                }
            }
            agentUninstallState = .failed(error.localizedDescription)
            onLog?(.error, "卸载显示器端 Agent 失败：\(error.localizedDescription)")
            // 卸载前的 force-stop 可能已打断会话；尝试恢复已有连接。
            scheduleAutomaticReconnect()
        }
    }

    private func logAbandonedUninstall(didTemporarilyEnableAdb: Bool, host: String) {
        guard didTemporarilyEnableAdb else { return }
        onLog?(.warn,
               "卸载流程已被其他工作流接管，已临时开启的显示器网络调试保留补偿记录（\(host)）待后续恢复")
    }

    /// 卸载失败时尽量恢复本次临时开启的 ADB；优先复用升级协调器的
    /// 当前会话 → 重连会话 → ADB shell 降级路径。
    private func rollbackUninstallAdbDisabled(deviceId: String,
                                              host: String,
                                              port: Int,
                                              workflowGeneration: UInt64) async -> Bool {
        if let credentials = try? credentialsStore.load(deviceId: deviceId),
           let endpoint = try? AgentEndpoint(host: host, port: UInt16(port)) {
            let coordinator = makeUpgradeCoordinator()
            let restored = await coordinator.restorePendingAdbDisabled(
                workflowGeneration: workflowGeneration,
                deviceId: deviceId,
                host: host,
                endpoint: endpoint,
                credentials: credentials)
            if restored {
                pendingAdbRestoreStore.clear(deviceId: deviceId, host: host)
            }
            return restored
        }
        let handler = restoreAdbDisabledHandler
        let restored = await Task.detached(priority: .userInitiated) {
            handler(host)
        }.value
        if restored {
            pendingAdbRestoreStore.clear(deviceId: deviceId, host: host)
        }
        return restored
    }

    // MARK: - 异常断开后的自动重连

    private func scheduleAutomaticReconnect() {
        guard reconnectAttempt < reconnectBackoff.count else {
            onLog?(.warn, "自动重连次数已达上限（\(reconnectBackoff.count) 次），等待手动重连")
            return
        }
        let delay = reconnectBackoff[reconnectAttempt]
        reconnectAttempt += 1
        scheduleReconnect(delay: delay,
                          logMessage: "显示器异常断开，正在第 \(reconnectAttempt) 次自动重连")
    }

    /// 网路恢复与异常断开共用同一条重连管道：新调度总是替换旧任务。
    private func scheduleReconnect(delay: Duration, logMessage: String) {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            guard self.savedMonitor != nil,
                  !self.isConnected,
                  !self.isSetupInProgress else { return }
            self.isAttemptingAutomaticReconnect = true
            self.onLog?(.info, logMessage)
            let outcome = await self.restoreSavedMonitor()
            self.isAttemptingAutomaticReconnect = false
            guard !Task.isCancelled else { return }
            if outcome == .failed {
                self.scheduleAutomaticReconnect()
            }
        }
    }

    private func cancelAutomaticReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        reconnectAttempt = 0
        isAttemptingAutomaticReconnect = false
    }

    // MARK: - EDID 档案与挂载检测

    func refreshAttachmentState() {
        let result = edidReader()
        lastEDIDResult = result
        refreshCableDisplays()
        let attached: Bool
        if case .available = result { attached = true } else { attached = false }
        guard attached != isMonitorAttachedToMac else { return }
        isMonitorAttachedToMac = attached
        onLog?(.info, attached ? "显示器已挂载到本机" : "显示器已从本机移除")
        onAttachmentChanged?(attached)
    }

    func refreshActiveMonitorProfileIfPossible() {
        guard let saved = validatedSavedMonitor() else { return }
        let result = edidReader()
        lastEDIDResult = result
        guard case .available = result,
              let updated = MonitorProfile.make(from: result),
              updated != saved.profile else { return }
        var record = saved
        record.profile = updated
        savedMonitor = record
        MonitorConnectionPreferences.save(record, to: defaults)
        rebuildActiveMonitorProfileCache()
        onLog?(.info, "显示器机型已更新：\(updated.safeDisplayName)")
    }

    private func handleSessionStateChanged(_ state: MonitorSessionState) {
        let wasConnected = sessionState.isConnected
        if wasConnected && !state.isConnected {
            onLog?(.info, "显示器连接已断开")
        }
        sessionState = state
        if case .connected = state {
            cancelAutomaticReconnect()
            refreshAttachmentState()
            refreshActiveMonitorProfileIfPossible()
            rebuildActiveMonitorProfileCache()
            scheduleSaleNameRefresh()
        } else {
            resetSaleNameRefresh()
            if case .failed = state,
               savedMonitor != nil,
               !isSetupInProgress,
               wasConnected {
                // 已建立的会话异常断开时继续按上限重试；自动重连自身的失败由 restore 结果继续。
                scheduleAutomaticReconnect()
            }
            rebuildActiveMonitorProfileCache()
        }
    }

    /// 只有当前会话已认证、端点与 `savedMonitor` 一致时才信任其 profile。
    /// 设备身份已由握手的 deviceId 校验保证，这里只需确认连接的是同一地址。
    private func validatedSavedMonitor() -> SavedMonitor? {
        guard let saved = savedMonitor,
              let ep = authenticatedEndpoint else { return nil }
        guard ep.canonicalHost == saved.host, Int(ep.port) == saved.port else { return nil }
        return saved
    }

    private func rebuildActiveMonitorProfileCache() {
        guard let saved = savedMonitor else {
            activeMonitorModel = MonitorModelRegistry.unidentified
            monitorEDIDIdentifier = nil
            activeSaleModelName = nil
            return
        }
        let endpointMatches = authenticatedEndpoint.map {
            $0.canonicalHost == saved.host && Int($0.port) == saved.port
        } ?? false
        // 已识别的有线 EDID 档案在在线/离线冷启动下都优先于无线销售名称；
        // 只有在线且端点匹配时才暴露 EDID 标识。Unknown 档案不算已识别，不能屏蔽销售名称。
        if let profile = saved.profile,
           let model = profile.resolvedModel,
           model.isIdentified {
            activeMonitorModel = model
            monitorEDIDIdentifier = endpointMatches ? profile.edidIdentifier : nil
            activeSaleModelName = nil
            return
        }
        if let rawSale = saved.saleModelName {
            let sale = MonitorModelRegistry.sanitizeSaleName(rawSale)
            if !sale.isEmpty {
                activeMonitorModel = MonitorModelRegistry.model(forSaleName: sale)
                    ?? MonitorModelRegistry.unidentified
                monitorEDIDIdentifier = nil
                activeSaleModelName = sale
                return
            }
        }
        activeMonitorModel = MonitorModelRegistry.unidentified
        monitorEDIDIdentifier = nil
        activeSaleModelName = nil
    }

    // MARK: - 无线销售名称识别

    private func resetSaleNameRefresh() {
        saleNameRefreshTask?.cancel()
        saleNameRefreshTask = nil
        saleNameRefreshKey = nil
    }

    /// 已认证会话建立且 Agent 支持 systemSettings 时，异步读取 `dk_sale_name`。
    /// 失败静默降级，不阻塞连接与控制链路；只使用销售名称，不使用可被用户修改的 `dk_device_name`。
    private func scheduleSaleNameRefresh() {
        guard let saved = validatedSavedMonitor(),
              let deviceId = saved.deviceId, !deviceId.isEmpty,
              capabilities.systemSettings else { return }
        let key = "\(saved.host):\(saved.port)|\(deviceId)"
        if saleNameRefreshKey == key { return }
        saleNameRefreshKey = key
        let session = session
        let generation = workflowGeneration
        let host = saved.host
        let port = saved.port
        saleNameRefreshTask = Task { [weak self] in
            let values = (try? await session.getSettings(["dk_sale_name"], namespace: "system")) ?? [:]
            let raw = values["dk_sale_name"] ?? ""
            guard let self, !Task.isCancelled else { return }
            self.saleNameRefreshTask = nil
            guard self.workflowGeneration == generation,
                  self.savedMonitor?.deviceId == deviceId,
                  let current = self.validatedSavedMonitor(),
                  current.host == host, current.port == port else { return }
            let cleaned = MonitorModelRegistry.sanitizeSaleName(raw)
            guard !cleaned.isEmpty, current.saleModelName != cleaned else { return }
            var record = current
            record.saleModelName = cleaned
            self.savedMonitor = record
            MonitorConnectionPreferences.save(record, to: self.defaults)
            self.rebuildActiveMonitorProfileCache()
            self.onLog?(.info, "无线机型已更新：\(cleaned)")
        }
    }

    // MARK: - 候选排序

    nonisolated static func rankCandidates(_ candidates: [MonitorCandidate],
                                           matching saved: SavedMonitor?) -> [MonitorCandidate] {
        guard let saved else { return candidates }
        return candidates.sorted { candidateScore($0, saved) > candidateScore($1, saved) }
    }

    private nonisolated static func candidateScore(_ candidate: MonitorCandidate,
                                                   _ saved: SavedMonitor) -> Int {
        var score = 0
        if let serial = saved.adbSerial, !serial.isEmpty, candidate.serial == serial { score += 4 }
        if candidate.host == saved.host { score += 2 }
        if let model = saved.model, !model.isEmpty, candidate.model == model { score += 1 }
        return score
    }
}
