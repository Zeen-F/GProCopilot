import AppKit
import Carbon.HIToolbox
import Foundation

/// 自定义离散快捷键动作。
enum ShortcutAction: String, CaseIterable, Codable, Identifiable {
    case localDimmingToggle
    case localDimmingCycle
    case ambientLightToggle
    case ambientLightCycle

    var id: String { rawValue }

    var label: String {
        switch self {
        case .localDimmingToggle: return "精密控光 开关切换"
        case .localDimmingCycle:  return "精密控光 循环切换"
        case .ambientLightToggle: return "氛围灯 开关切换"
        case .ambientLightCycle:  return "氛围灯 模式循环"
        }
    }
}

/// 快捷键校验错误。
struct ShortcutValidationError: LocalizedError, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// 单条自定义快捷键绑定。
struct ShortcutBinding: Codable, Equatable, Identifiable {
    var id = UUID()
    var action: ShortcutAction
    var modifier: String = "无"
    var key: String = "无"

    var isEnabled: Bool {
        KeyCodeCatalog.isValid(modifier: modifier, key: key)
    }
}

/// 显式 ANSI + F1–F12 物理键码与 Carbon 修饰键双向目录。
enum KeyCodeCatalog {
    private static let ansiKeyCodes: [String: UInt32] = [
        "A": UInt32(kVK_ANSI_A), "B": UInt32(kVK_ANSI_B), "C": UInt32(kVK_ANSI_C),
        "D": UInt32(kVK_ANSI_D), "E": UInt32(kVK_ANSI_E), "F": UInt32(kVK_ANSI_F),
        "G": UInt32(kVK_ANSI_G), "H": UInt32(kVK_ANSI_H), "I": UInt32(kVK_ANSI_I),
        "J": UInt32(kVK_ANSI_J), "K": UInt32(kVK_ANSI_K), "L": UInt32(kVK_ANSI_L),
        "M": UInt32(kVK_ANSI_M), "N": UInt32(kVK_ANSI_N), "O": UInt32(kVK_ANSI_O),
        "P": UInt32(kVK_ANSI_P), "Q": UInt32(kVK_ANSI_Q), "R": UInt32(kVK_ANSI_R),
        "S": UInt32(kVK_ANSI_S), "T": UInt32(kVK_ANSI_T), "U": UInt32(kVK_ANSI_U),
        "V": UInt32(kVK_ANSI_V), "W": UInt32(kVK_ANSI_W), "X": UInt32(kVK_ANSI_X),
        "Y": UInt32(kVK_ANSI_Y), "Z": UInt32(kVK_ANSI_Z),
        "0": UInt32(kVK_ANSI_0), "1": UInt32(kVK_ANSI_1), "2": UInt32(kVK_ANSI_2),
        "3": UInt32(kVK_ANSI_3), "4": UInt32(kVK_ANSI_4), "5": UInt32(kVK_ANSI_5),
        "6": UInt32(kVK_ANSI_6), "7": UInt32(kVK_ANSI_7), "8": UInt32(kVK_ANSI_8),
        "9": UInt32(kVK_ANSI_9),
    ]

    private static let functionKeyCodes: [UInt32] = [
        UInt32(kVK_F1), UInt32(kVK_F2), UInt32(kVK_F3), UInt32(kVK_F4),
        UInt32(kVK_F5), UInt32(kVK_F6), UInt32(kVK_F7), UInt32(kVK_F8),
        UInt32(kVK_F9), UInt32(kVK_F10), UInt32(kVK_F11), UInt32(kVK_F12),
    ]

    private static let specialKeyCodes: [String: UInt32] = [
        "+": UInt32(kVK_ANSI_Equal),
        "-": UInt32(kVK_ANSI_Minus),
        "PageUp": UInt32(kVK_PageUp),
        "PageDown": UInt32(kVK_PageDown),
        "↑": UInt32(kVK_UpArrow),
        "↓": UInt32(kVK_DownArrow),
        "←": UInt32(kVK_LeftArrow),
        "→": UInt32(kVK_RightArrow),
    ]

    private static let reverseMap: [UInt32: String] = {
        var map: [UInt32: String] = [:]
        for (name, code) in ansiKeyCodes { map[code] = name }
        for (name, code) in specialKeyCodes { map[code] = name }
        for (index, code) in functionKeyCodes.enumerated() { map[code] = "F\(index + 1)" }
        return map
    }()

    static func keyCode(for name: String) -> UInt32? {
        guard !name.isEmpty, name != "无" else { return nil }
        if let code = ansiKeyCodes[name.uppercased()] { return code }
        if let code = specialKeyCodes[name] { return code }
        if name.hasPrefix("F"),
           let number = Int(name.dropFirst()),
           (1...12).contains(number) {
            return functionKeyCodes[number - 1]
        }
        return nil
    }

    static func keyName(for keyCode: UInt16) -> String? {
        reverseMap[UInt32(keyCode)]
    }

    /// 解析修饰键名称为 Carbon `RegisterEventHotKey` 标志位。
    static func carbonModifiers(for name: String) -> UInt32 {
        var flags: UInt32 = 0
        if name.contains("Cmd") || name.contains("Win") { flags |= UInt32(cmdKey) }
        if name.contains("Ctrl") { flags |= UInt32(controlKey) }
        if name.contains("Option") || name.contains("Alt") { flags |= UInt32(optionKey) }
        if name.contains("Shift") { flags |= UInt32(shiftKey) }
        return flags
    }

    static func modifierName(for flags: NSEvent.ModifierFlags) -> String {
        var parts: [String] = []
        if flags.contains(.command) { parts.append("Cmd") }
        if flags.contains(.control) { parts.append("Ctrl") }
        if flags.contains(.option) { parts.append("Alt") }
        if flags.contains(.shift) { parts.append("Shift") }
        return parts.isEmpty ? "无" : parts.joined(separator: " + ")
    }

    static func isValid(modifier: String, key: String) -> Bool {
        guard keyCode(for: key) != nil else { return false }
        if carbonModifiers(for: modifier) != 0 { return true }
        return modifier == "无"
            && key.hasPrefix("F")
            && (1...12).contains(Int(key.dropFirst()) ?? 0)
    }

    /// 基于真实物理键码与修饰键位判断两条绑定是否冲突（可识别 Option/Alt、Cmd/Win 等同义写法）。
    static func conflicts(_ lhs: ShortcutBinding, _ rhs: ShortcutBinding) -> Bool {
        guard lhs.isEnabled, rhs.isEnabled else { return false }
        guard let lCode = keyCode(for: lhs.key),
              let rCode = keyCode(for: rhs.key) else { return false }
        return lCode == rCode
            && carbonModifiers(for: lhs.modifier) == carbonModifiers(for: rhs.modifier)
    }
}

/// Temporary shortcuts owned only while the selected display has readable DDC levels.
struct CableKey {
    let id = UUID()
    let parameter: CableParameter
    let direction: Int
    let key: String
    static let modifier = "Ctrl + Alt + Cmd"
    static let all: [CableKey] = [
        CableKey(parameter: .brightness, direction: 1, key: "↑"),
        CableKey(parameter: .brightness, direction: -1, key: "↓"),
        CableKey(parameter: .contrast, direction: 1, key: "→"),
        CableKey(parameter: .contrast, direction: -1, key: "←")
    ]
}

/// 使用 Carbon `RegisterEventHotKey` 注册全局快捷键，无需媒体键接管权限。
final class GlobalShortcutRegistrar {
    static let signature: OSType = 0x4750_524F // 'GPRO'

    private var eventHandler: EventHandlerRef?
    private var hotKeyRefs: [UInt32: EventHotKeyRef] = [:]
    private var bindingIDs: [UInt32: UUID] = [:]
    private var nextNumericID: UInt32 = 1
    private var localKeyMonitor: Any?
    private var lastDispatch: (id: UUID, time: TimeInterval, local: Bool)?

    var onTrigger: ((UUID) -> Void)?

    deinit {
        stop()
    }

    /// 用新的快捷键列表全量替换当前注册项，精确注销旧的 `EventHotKeyRef`。
    @discardableResult
    func sync(_ bindings: [ShortcutBinding], cable: [CableKey] = []) -> [String] {
        unregisterAll()
        let custom = bindings.filter(\.isEnabled)
        let enabled = custom.map { (id: $0.id, key: $0.key, modifier: $0.modifier) }
            + cable.map { (id: $0.id, key: $0.key, modifier: CableKey.modifier) }
        guard !enabled.isEmpty else { return [] }

        installHandlerIfNeeded()
        guard eventHandler != nil else { return cable.map(\.key) }

        for binding in enabled {
            guard let keyCode = KeyCodeCatalog.keyCode(for: binding.key) else { continue }
            let modifiers = KeyCodeCatalog.carbonModifiers(for: binding.modifier)
            let numericID = nextNumericID
            nextNumericID &+= 1
            if nextNumericID == 0 { nextNumericID = 1 }

            let hotKeyID = EventHotKeyID(signature: Self.signature, id: numericID)
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(
                keyCode,
                modifiers,
                hotKeyID,
                GetApplicationEventTarget(),
                cable.contains(where: { $0.id == binding.id }) ? UInt32(kEventHotKeyExclusive) : 0,
                &ref
            )
            if status == noErr, let ref {
                hotKeyRefs[numericID] = ref
                bindingIDs[numericID] = binding.id
            }
        }
        let registered = cable.filter { bindingIDs.values.contains($0.id) }
        if !registered.isEmpty {
            // Some keyboards send a key directly to the focused application.
            // Accept only our registered combinations, without a system event tap.
            localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                let flags = event.modifierFlags.intersection([.control, .command, .option, .shift])
                guard let self, flags == [.control, .command, .option],
                      let binding = registered.first(where: {
                          KeyCodeCatalog.keyCode(for: $0.key) == UInt32(event.keyCode)
                      }) else { return event }
                self.dispatch(binding.id, local: true)
                return nil
            }
        }
        return cable.filter { !bindingIDs.values.contains($0.id) }.map(\.key)
    }

    /// 注销全部热键并移除 Carbon 事件处理器。
    func stop() {
        unregisterAll()
        if let eventHandler {
            RemoveEventHandler(eventHandler)
            self.eventHandler = nil
        }
    }

    private func unregisterAll() {
        for (_, ref) in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        bindingIDs.removeAll()
        if let localKeyMonitor { NSEvent.removeMonitor(localKeyMonitor) }
        localKeyMonitor = nil
        lastDispatch = nil
    }

    private func installHandlerIfNeeded() {
        guard eventHandler == nil else { return }
        var eventSpec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let userData = Unmanaged.passUnretained(self).toOpaque()
        var handlerRef: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, userData -> OSStatus in
                guard let event, let userData else { return OSStatus(eventNotHandledErr) }
                var hotKeyID = EventHotKeyID()
                let err = GetEventParameter(
                    event,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard err == noErr else { return OSStatus(eventNotHandledErr) }
                let registrar = Unmanaged<GlobalShortcutRegistrar>.fromOpaque(userData).takeUnretainedValue()
                return CarbonHotKeyEventRouting.disposition(
                    hotKeyID: hotKeyID,
                    expectedSignature: GlobalShortcutRegistrar.signature
                ) {
                    registrar.handleHotKey(id: hotKeyID.id)
                }
            },
            1,
            &eventSpec,
            userData,
            &handlerRef
        )
        if status == noErr {
            eventHandler = handlerRef
        }
    }

    private func handleHotKey(id: UInt32) -> Bool {
        guard let uuid = bindingIDs[id] else { return false }
        dispatch(uuid, local: false)
        return true
    }

    private func dispatch(_ uuid: UUID, local: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if let previous = lastDispatch, previous.local != local, previous.id == uuid,
           now - previous.time < 0.08 { return }
        lastDispatch = (uuid, now, local)
        onTrigger?(uuid)
    }
}
