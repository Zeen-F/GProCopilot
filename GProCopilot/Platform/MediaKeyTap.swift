import AppKit
import ApplicationServices
import Foundation

/// NX_SYSDEFINED 事件类型，置于文件作用域以便 C 回调闭包零捕获使用。
private let mediaKeySystemDefinedEventType: UInt32 = 14

/// 硬件媒体键类型（对应 IOKit `NX_KEYTYPE_*`）。
enum MediaKeyKind: Int32, Equatable, Hashable, CaseIterable {
    case volumeUp = 0
    case volumeDown = 1
    case brightnessUp = 2
    case brightnessDown = 3
    case mute = 7

    var isBrightness: Bool {
        self == .brightnessUp || self == .brightnessDown
    }

    var isVolume: Bool {
        self == .volumeUp || self == .volumeDown || self == .mute
    }

    /// 解析 `NX_SYSDEFINED` subtype 8 的 `data1`：高 16 位为键类型，bit 8~15 为状态（0xA 按下）。
    static func parseSystemDefined(data1: Int) -> (kind: MediaKeyKind?, keyType: Int32, isDown: Bool) {
        let keyType = Int32(truncatingIfNeeded: (data1 & 0xFFFF_0000) >> 16)
        let isDown = ((data1 & 0xFF00) >> 8) == 0xA
        return (MediaKeyKind(rawValue: keyType), keyType, isDown)
    }
}

/// 媒体键监听权限快照：三个 preflight 仅用于诊断，以能否建立 active `.defaultTap` 为真值。
struct MediaKeyPermissionStatus: Equatable {
    let axTrusted: Bool
    let listenEventAccess: Bool
    let postEventAccess: Bool
    let canCreateEventTap: Bool

    var isGranted: Bool { canCreateEventTap }

    func diagnostic(bundlePath: String) -> String {
        "媒体键权限诊断 ax=\(axTrusted) listen=\(listenEventAccess) post=\(postEventAccess) tapCreate=\(canCreateEventTap) bundlePath=\(bundlePath)"
    }
}

/// 按运行时系统版本分流的媒体键权限引导。
struct MediaKeyPermissionGuide: Equatable {
    let settingsURL: String
    let title: String
    let message: String
    let requiresManualAdd: Bool

    static var current: MediaKeyPermissionGuide {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return make(major: version.majorVersion, minor: version.minorVersion)
    }

    static func make(major: Int, minor: Int) -> MediaKeyPermissionGuide {
        let usesProtectionOverride = major > 27 || (major == 27 && minor >= 3)
        if usesProtectionOverride {
            return MediaKeyPermissionGuide(
                settingsURL: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension",
                title: "媒体键接管需要系统与应用保护覆盖权限",
                message: "打开“系统与应用保护覆盖”，点击 + 添加并允许 GPro Copilot，才能接管硬件亮度与音量媒体键。授权后若仍未生效，请退出并重新打开应用。",
                requiresManualAdd: true
            )
        }
        return MediaKeyPermissionGuide(
            settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
            title: "媒体键接管需要辅助功能权限",
            message: "在“辅助功能”中允许 GPro Copilot，才能接管硬件亮度与音量媒体键。",
            requiresManualAdd: false
        )
    }
}

/// Full Access 后端：按需创建 `CGEventTap`，拦截亮度、音量与静音媒体键。
final class FullAccessEventTapBackend: MediaKeyCaptureBackend {
    private static let auxControlButtonSubtype: Int16 = 8
    /// 仅监听 `NX_SYSDEFINED`（类型 14）；不订阅 `keyDown`，避免普通打字事件进入回调。
    static let eventMask = CGEventMask(1) << mediaKeySystemDefinedEventType

    private(set) var enabledKeys: Set<MediaKeyKind> = []
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    var shouldHandle: ((MediaKeyKind) -> Bool)?
    var onTrigger: ((MediaKeyKind) -> Void)?
    var onAvailabilityChanged: (() -> Void)?

    private var isSuspended = false

    deinit {
        stop()
    }

    var isRunning: Bool { eventTap != nil }

    /// 根据当前需要接管的媒体键集合按需启停 tap。
    @discardableResult
    func configure(enabledKeys: Set<MediaKeyKind>) -> Bool {
        self.enabledKeys = enabledKeys
        guard !enabledKeys.isEmpty else {
            stopRunningTap()
            return true
        }
        return start()
    }

    // MARK: - MediaKeyCaptureBackend

    func apply(plan: MediaKeyCapturePlan) {
        enabledKeys = plan.keys
        if isSuspended {
            stopRunningTap()
            return
        }
        guard !enabledKeys.isEmpty else {
            stopRunningTap()
            return
        }
        _ = start()
    }

    func stop() {
        enabledKeys = []
        isSuspended = false
        stopRunningTap()
    }

    func suspendForSystemLock() {
        isSuspended = true
        stopRunningTap()
    }

    func resumeAfterSystemUnlock() {
        isSuspended = false
        guard !enabledKeys.isEmpty else { return }
        _ = start()
    }

    @discardableResult
    func start() -> Bool {
        if eventTap != nil { return true }
        let mask = Self.eventMask
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let receiver = Unmanaged<MediaKeyTap>.fromOpaque(refcon).takeUnretainedValue()

                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let tap = receiver.eventTap {
                        CGEvent.tapEnable(tap: tap, enable: true)
                    }
                    receiver.onAvailabilityChanged?()
                    return Unmanaged.passUnretained(event)
                }

                if type.rawValue == mediaKeySystemDefinedEventType {
                    if receiver.handleSystemDefined(event) { return nil }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: selfPtr
        ) else {
            return false
        }

        eventTap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        if let runLoopSource {
            CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    private func stopRunningTap() {
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
            self.runLoopSource = nil
        }
        if let eventTap {
            CFMachPortInvalidate(eventTap)
        }
        eventTap = nil
    }

    // MARK: - 事件分发

    private func handleSystemDefined(_ event: CGEvent) -> Bool {
        guard !enabledKeys.isEmpty,
              let nsEvent = NSEvent(cgEvent: event),
              nsEvent.subtype.rawValue == Self.auxControlButtonSubtype else {
            return false
        }
        let parsed = MediaKeyKind.parseSystemDefined(data1: nsEvent.data1)
        guard parsed.isDown,
              let kind = parsed.kind,
              enabledKeys.contains(kind),
              shouldHandle?(kind) ?? true else {
            return false
        }
        onTrigger?(kind)
        return true
    }

    // MARK: - 权限探测与引导

    var permissionStatus: MediaKeyPermissionStatus {
        Self.permissionStatus(hasActiveTap: eventTap != nil)
    }

    static func permissionStatus(
        hasActiveTap: Bool = false,
        probeEventTap: () -> Bool = probeActiveEventTap
    ) -> MediaKeyPermissionStatus {
        MediaKeyPermissionStatus(
            axTrusted: AXIsProcessTrusted(),
            listenEventAccess: CGPreflightListenEventAccess(),
            postEventAccess: CGPreflightPostEventAccess(),
            canCreateEventTap: hasActiveTap || probeEventTap()
        )
    }

    private static func probeActiveEventTap() -> Bool {
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: eventMask,
            callback: { _, _, event, _ in Unmanaged.passUnretained(event) },
            userInfo: nil
        ) else {
            return false
        }
        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
        return true
    }

    static func requestPermission() {
        let guide = MediaKeyPermissionGuide.current
        if !guide.requiresManualAdd {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
        if let url = URL(string: guide.settingsURL) {
            NSWorkspace.shared.open(url)
        }
    }
}

/// 保留既有类型名，供现有调用与测试观察 Full Access 后端状态。
typealias MediaKeyTap = FullAccessEventTapBackend
