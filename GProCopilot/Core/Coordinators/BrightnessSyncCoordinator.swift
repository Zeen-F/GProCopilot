import AppKit
import Combine
import Foundation

/// 负责内建屏亮度读取与显示器背光跟随，所有背光写入统一走 `ControlPipeline`。
@MainActor
final class BrightnessSyncCoordinator: ObservableObject {
    private static let enabledKey = AppPreferenceKey.brightnessSyncEnabled
    private static let curvesKey = AppPreferenceKey.brightnessSyncCurves

    @Published var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: Self.enabledKey)
            controller?.setEnabled(enabled)
            if started { configureBrightnessObservation() }
            if enabled { controller?.tick() }
            onEnabledChanged?(enabled)
        }
    }
    @Published private(set) var controller: BrightnessSyncController?
    @Published private(set) var builtinBrightness: Double?

    var onLog: ((LogLevel, String) -> Void)?
    var hasVisibleUI: @MainActor () -> Bool = { NSApp.isActive && NSApp.windows.contains { $0.isVisible } }
    var onEnabledChanged: ((Bool) -> Void)?
    /// 内建屏亮度可用性或同步 controller 创建/清空发生变化时触发媒体键捕获计划重算。
    var onCaptureStateChanged: (() -> Void)?

    private let pipeline: ControlPipeline
    private let session: MonitorSessionProtocol
    private let builtinReader: BuiltinBrightness
    private let defaults: UserDefaults
    private var controllerObserver: AnyCancellable?
    private var builtinTimer: Timer?
    private var hasRealtimeBrightnessObserver = false
    private var started = false
    private var startProviders: StartProviders?
    private var screenParametersObserver: NSObjectProtocol?
    /// 用户拖动内建屏滑条期间抑制系统亮度通知刷新，松手后再同步最终值。
    private var isUserDraggingBuiltin = false

    private struct StartProviders {
        let displayName: @MainActor () -> String
        let canControl: @MainActor () -> Bool
        let isPresetBusy: @MainActor () -> Bool
        let isHDR: @MainActor () -> Bool
        let supportsBacklightRamp: @MainActor () -> Bool
    }

    init(pipeline: ControlPipeline,
         session: MonitorSessionProtocol,
         builtinReader: BuiltinBrightness = BuiltinBrightness(),
         defaults: UserDefaults = .standard) {
        self.pipeline = pipeline
        self.session = session
        self.builtinReader = builtinReader
        self.defaults = defaults
        self.enabled = defaults.bool(forKey: Self.enabledKey)
        self.builtinBrightness = builtinReader.current()
    }

    deinit {
        if let screenParametersObserver {
            NotificationCenter.default.removeObserver(screenParametersObserver)
        }
        builtinTimer?.invalidate()
        builtinReader.stopBrightnessObserver()
    }

    var isBuiltinAvailable: Bool {
        builtinReader.refreshDisplayIfNeeded()
        return builtinReader.isAvailable
    }
    var isActive: Bool { enabled && controller != nil }

    var statusText: String {
        guard let controller else { return "系统不支持读取内建屏亮度" }
        guard enabled else { return "已关闭" }
        return controller.statusText
    }

    var isDefaultCurve: Bool {
        controller?.isDefaultCurve ?? true
    }

    func resetCurrentCurve() {
        controller?.resetCurrentCurve()
    }

    func setBuiltinBrightness(_ value: Double, animated: Bool = false, publish: Bool = true) {
        let clamped = min(max(value, 0), 1)
        if animated {
            rampBuiltinBrightness(clamped,
                                  durationMs: EaseOutQuadRamp.defaultDurationMs,
                                  publish: publish)
        } else if builtinReader.setImmediate(clamped) {
            if publish {
                builtinBrightness = clamped
                if isActive { controller?.tick() }
            }
        }
    }

    func beginBuiltinBrightnessDrag() {
        isUserDraggingBuiltin = true
    }

    func endBuiltinBrightnessDrag() {
        isUserDraggingBuiltin = false
    }

    func currentBuiltinBrightness() -> Double? {
        guard isBuiltinAvailable else { return nil }
        if builtinReader.isRamping, let builtinBrightness {
            return builtinBrightness
        }
        return builtinReader.current()
    }

    /// 媒体键统一写入内建屏：短时长平滑渐变并驱动跟随同步，不走外接背光在线校准。
    @discardableResult
    func applyMediaKeyBuiltinBrightness(_ normalizedValue: Double) -> Bool {
        guard isBuiltinAvailable, builtinReader.isWritable else { return false }
        let clamped = min(max(normalizedValue, 0.01), 1)
        rampBuiltinBrightness(clamped, durationMs: 140, publish: true)
        return true
    }

    private func rampBuiltinBrightness(_ value: Double, durationMs: Int, publish: Bool) {
        if publish { builtinBrightness = value }
        builtinReader.ramp(to: value, durationMs: durationMs, onComplete: { [weak self] final in
            guard let self else { return }
            if publish { self.builtinBrightness = final }
            if self.isActive { self.controller?.tick() }
        })
    }

    private func configureBrightnessObservation() {
        builtinReader.stopBrightnessObserver()
        hasRealtimeBrightnessObserver = false
        if enabled, builtinReader.isAvailable {
            hasRealtimeBrightnessObserver = builtinReader.startBrightnessObserver { [weak self] value in
                guard let self, !self.isUserDraggingBuiltin,
                      !self.builtinReader.isRamping else { return }
                if self.builtinBrightness.map({ abs($0 - value) >= 0.001 }) ?? true {
                    self.builtinBrightness = value
                }
                if self.isActive { self.controller?.tick() }
            }
        }
        controller?.setEventDrivenUpdates(hasRealtimeBrightnessObserver)
        builtinTimer?.invalidate()
        builtinTimer = nil
        guard builtinReader.isAvailable else { return }
        let pollInterval: TimeInterval = hasRealtimeBrightnessObserver ? 5.0 : 2.0
        builtinTimer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, !self.isUserDraggingBuiltin,
                      !self.builtinReader.isRamping,
                      BuiltinBrightnessPolling.shouldPoll(
                        isActive: self.isActive, hasVisibleWindow: self.hasVisibleUI()) else { return }
                if let current = self.builtinReader.current(),
                   self.builtinBrightness.map({ abs($0 - current) >= 0.001 }) ?? true {
                    self.builtinBrightness = current
                }
            }
        }
    }

    func start(
        displayNameProvider: @escaping @MainActor () -> String,
        canControlProvider: @escaping @MainActor () -> Bool,
        isPresetBusyProvider: @escaping @MainActor () -> Bool,
        isHDRProvider: @escaping @MainActor () -> Bool,
        supportsBacklightRampProvider: @escaping @MainActor () -> Bool
    ) {
        startProviders = StartProviders(displayName: displayNameProvider,
                                        canControl: canControlProvider,
                                        isPresetBusy: isPresetBusyProvider,
                                        isHDR: isHDRProvider,
                                        supportsBacklightRamp: supportsBacklightRampProvider)
        if screenParametersObserver == nil {
            screenParametersObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleScreenParametersChanged()
                }
            }
        }
        started = true
        configureBrightnessObservation()
        if builtinReader.isAvailable {
            setupControllerIfNeeded()
        } else {
            controller = nil
            controllerObserver?.cancel()
            controllerObserver = nil
        }
    }

    private func handleScreenParametersChanged() {
        guard started else { return }
        let wasAvailable = builtinReader.isAvailable
        let wasActive = isActive
        let isAvailable = builtinReader.refreshDisplayIfNeeded()
        guard isAvailable, !wasAvailable, controller == nil else {
            if isAvailable != wasAvailable || isActive != wasActive {
                onCaptureStateChanged?()
            }
            return
        }
        configureBrightnessObservation()
        setupControllerIfNeeded()
        onCaptureStateChanged?()
    }

    private func setupControllerIfNeeded() {
        guard controller == nil,
              builtinReader.isAvailable,
              let providers = startProviders else { return }
        let profile = DisplayLuminanceReader.profile(matching: providers.displayName()) ?? .fallback
        let store = loadCurveStore()
        let readers = BuiltinBrightnessReaders(builtin: builtinReader)

        var deps = BrightnessSyncController.Dependencies()
        deps.readInternalBrightness = readers.read
        deps.isDisplayAwake = {
            if let dict = CGSessionCopyCurrentDictionary() as NSDictionary?,
               (dict["CGSSessionScreenIsLocked"] as? Bool) == true {
                return false
            }
            return readers.isAwake()
        }
        deps.isConnected = { providers.canControl() }
        deps.isPresetBusy = { providers.isPresetBusy() }
        deps.isHDR = { providers.isHDR() }
        deps.isLowLatency = { providers.supportsBacklightRamp() }
        deps.writeBacklight = { [weak self] target, from, done in
            guard let self else { done(false); return }
            let rampMs = from != nil ? 240 : nil
            Task {
                do {
                    try await self.pipeline.setBacklight(
                        target,
                        rampDurationMs: rampMs,
                        debounceMs: 0,
                        userInitiated: false)
                    await MainActor.run { done(true) }
                } catch {
                    await MainActor.run { done(false) }
                }
            }
        }
        deps.readBacklight = { [weak self] done in
            guard let self else { done(nil); return }
            Task {
                let value = (try? await self.session.fetchState())?.backlight
                await MainActor.run { done(value) }
            }
        }
        deps.saveCurve = { [weak self] bucket, model in
            self?.persistCurve(model, bucket: bucket, uuid: profile.displayUUID)
        }
        deps.log = { [weak self] level, message in
            self?.onLog?(level, message)
        }

        let ctrl = BrightnessSyncController(
            profile: profile,
            curves: [
                .sdr: store.curve(uuid: profile.displayUUID, bucket: .sdr),
                .hdr: store.curve(uuid: profile.displayUUID, bucket: .hdr),
            ],
            dependencies: deps)
        controller = ctrl
        controllerObserver = ctrl.objectWillChange
            .throttle(for: .seconds(1), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] in
                self?.objectWillChange.send()
            }
        ctrl.setEventDrivenUpdates(hasRealtimeBrightnessObserver)
        ctrl.setEnabled(enabled)
        if enabled { ctrl.tick() }
    }

    func recordUserBacklight(_ value: Int, source: BrightnessSampleSource = .user) {
        guard isActive else { return }
        if source == .remote {
            controller?.remoteBacklightChanged(value)
        } else {
            controller?.userDidSetBacklight(value, source: source)
        }
    }

    private func loadCurveStore() -> BrightnessCurveStore {
        guard let data = defaults.data(forKey: Self.curvesKey),
              let store = try? JSONDecoder().decode(BrightnessCurveStore.self, from: data)
        else { return BrightnessCurveStore() }
        return store
    }

    private func persistCurve(_ model: BrightnessCurveModel,
                              bucket: BrightnessBucket, uuid: String) {
        var store = loadCurveStore()
        store.setCurve(model, uuid: uuid, bucket: bucket)
        if let data = try? JSONEncoder().encode(store) {
            defaults.set(data, forKey: Self.curvesKey)
        }
    }
}
