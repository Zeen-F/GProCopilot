import Foundation
import CoreGraphics
import IOKit

/// Local display information is not an authenticated Agent identity.
struct CableMonitor: Equatable, Sendable {
    let identifier: String
    let name: String
    let resolution: String?
    let refreshRate: String?
    var mode: String { [resolution, refreshRate].compactMap { $0 }.joined(separator: " · ") }
    let uuid: String?
    let displayID: CGDirectDisplayID

    // Keep wired identities separate from MonitorEDIDReader's Agent-specific filter.
    static func online() -> [CableMonitor] {
        let snapshots = DisplayLuminanceReader.snapshots().compactMap { snapshot -> MonitorEDIDIdentity? in
            guard !DisplayLuminanceReader.supportsBacklightControl(snapshot.attributes) else { return nil }
            return MonitorEDIDIdentity.parse(attributes: snapshot.attributes, displayUUID: snapshot.edidUUID,
                                             rawEDID: snapshot.rawEDID)
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success,
              count < ids.count else { return [] }
        let external = ids.prefix(Int(count)).compactMap { id -> CableMonitor? in
            guard CGDisplayIsBuiltin(id) == 0, CGDisplayIsOnline(id) != 0,
                  let code = pnp(vendor: CGDisplayVendorNumber(id), product: CGDisplayModelNumber(id)) else { return nil }
            guard let identity = uniqueIdentity(for: code, in: snapshots) else { return nil }
            let mode = CGDisplayCopyDisplayMode(id)
            let resolution = mode.map { "\($0.pixelWidth) × \($0.pixelHeight)" }
            let rate = mode.flatMap { mode -> String? in
                guard mode.refreshRate > 0 else { return nil }
                return mode.refreshRate.formatted(.number.precision(.fractionLength(0...2))) + " Hz"
            }
            var name = identity.productName.flatMap { $0.isEmpty ? nil : $0 } ?? code
            if code == "SKG2786", name == "H27T22S-3" { name = "KTC " + name }
            return CableMonitor(identifier: code, name: name, resolution: resolution, refreshRate: rate,
                                uuid: identity.edidUUID, displayID: id)
        }
        return uniqueDisplays(external)
    }

    /// Resolve each external screen against all snapshots, independently of Agent discovery order.
    static func uniqueIdentity(for code: String, in snapshots: [MonitorEDIDIdentity]) -> MonitorEDIDIdentity? {
        let matching = snapshots.filter { $0.identifier == code }
        return matching.count == 1 ? matching.first : nil
    }

    static func pnp(vendor: UInt32, product: UInt32) -> String? {
        guard vendor > 0, vendor < 0x8000, product <= 0xffff else { return nil }
        let digits = [10, 5, 0].map { UInt8((vendor >> $0) & 31) }
        guard digits.allSatisfy({ (1...26).contains($0) }) else { return nil }
        return MonitorModelRegistry.edidIdentifier(
            manufacturer: String(decoding: digits.map { $0 + 64 }, as: UTF8.self), productID: Int(product))
    }

    /// A DCP channel may not have a unique serial number. Never guess between identical displays.
    static func uniqueDisplays(_ candidates: [CableMonitor]) -> [CableMonitor] {
        let groups = Dictionary(grouping: candidates, by: \.identifier)
        return candidates.filter { groups[$0.identifier]?.count == 1 }
    }

    static func choose(_ candidates: [CableMonitor], keeping previous: CableMonitor?,
                       main: CGDirectDisplayID) -> CableMonitor? {
        if let previous, let current = candidates.first(where: {
            $0.displayID == previous.displayID && $0.identifier == previous.identifier && $0.uuid == previous.uuid
        }) { return current }
        return candidates.first { $0.displayID == main } ?? candidates.first
    }
}

enum CableColor: Int, CaseIterable, Sendable {
    case srgb = 1, native, k4000, warm, standard, k7500, k8200, cool, k10000, k11500, custom, custom2

    var isCustom: Bool { self == .custom || self == .custom2 }
    var title: String {
        switch self {
        case .srgb: return "sRGB"
        case .native: return "原生"
        case .k4000: return "4000 K"
        case .warm: return "暖色"
        case .standard: return "标准"
        case .k7500: return "7500 K"
        case .k8200: return "8200 K"
        case .cool: return "冷色"
        case .k10000: return "10000 K"
        case .k11500: return "11500 K"
        case .custom: return "自定义"
        case .custom2: return "自定义 2"
        }
    }
}

enum CableInput: Int, CaseIterable, Sendable {
    case vga1 = 1, vga2, dvi1, dvi2, dp1 = 0x0F, dp2, hdmi1, hdmi2
    var title: String {
        switch self {
        case .vga1: return "VGA 1"
        case .vga2: return "VGA 2"
        case .dvi1: return "DVI 1"
        case .dvi2: return "DVI 2"
        case .dp1: return "DisplayPort 1"
        case .dp2: return "DisplayPort 2"
        case .hdmi1: return "HDMI 1"
        case .hdmi2: return "HDMI 2"
        }
    }
}

/// Only trust a complete, balanced VCP section. Unknown features are never turned into writes.
struct CableOptions: Sendable {
    private(set) var features = Set<UInt8>()
    private(set) var colors: [CableColor] = []
    private(set) var inputs: [CableInput] = []
    private(set) var pictureModes: [Int] = []

    init(_ capabilities: String = "") {
        let text = capabilities.uppercased()
        guard let start = text.range(of: "VCP(")?.upperBound else { return }
        var rest = text[start...]
        var table: [UInt8: [Int]] = [:]
        while let c = rest.first {
            if c.isWhitespace { rest = rest.dropFirst(); continue }
            if c == ")" {
                features = Set(table.keys)
                colors = CableColor.allCases.filter { table[0x14]?.contains($0.rawValue) == true }
                inputs = CableInput.allCases.filter { table[0x60]?.contains($0.rawValue) == true }
                pictureModes = table[0xDC] ?? []
                return
            }
            let key = rest.prefix(while: { $0.isHexDigit })
            guard key.count == 2, let code = UInt8(key, radix: 16), table[code] == nil else { return }
            rest = rest.dropFirst(2).drop(while: { $0.isWhitespace })
            table[code] = []
            guard rest.first == "(" else { continue }
            guard let end = rest.firstIndex(of: ")") else { return }
            let codes = rest[rest.index(after: rest.startIndex)..<end].split(whereSeparator: { $0.isWhitespace })
            let values = codes.compactMap { $0.count == 2 ? Int($0, radix: 16) : nil }
            guard codes.count == values.count else { return }
            table[code] = values
            rest = rest[rest.index(after: end)...]
        }
    }

    var hasGains: Bool {
        [CableParameter.red, .green, .blue].contains { features.contains($0.rawValue) }
    }

    func allowsProbe(_ key: CableParameter) -> Bool {
        // Some displays answer Get VCP but have no readable capabilities string.
        features.isEmpty ? [.brightness, .contrast, .volume].contains(key) : features.contains(key.rawValue)
    }
}

/// DDC levels are not always 0...100. Keep the exact hardware value for stale-write checks.
struct CableLevel: Sendable, Equatable {
    let raw: Int
    let maximum: Int

    init?(_ raw: Int, maximum: Int) {
        guard (1...65535).contains(maximum), (0...maximum).contains(raw) else { return nil }
        self.raw = raw
        self.maximum = maximum
    }

    var percent: Int { (raw * 100 + maximum / 2) / maximum }

    func shortcut(from value: Int, direction: Int) -> Int {
        let target = min(100, max(0, value + (direction > 0 ? 5 : -5)))
        if at(target)?.percent == value { return step(from: value, direction: direction) }
        return target
    }

    func step(from percent: Int, direction: Int) -> Int {
        guard let base = at(percent), let next = CableLevel(base.raw + direction, maximum: maximum) else { return percent }
        return next.percent
    }

    func at(_ percent: Int) -> CableLevel? {
        guard (0...100).contains(percent) else { return nil }
        return CableLevel((percent * maximum + 50) / 100, maximum: maximum)
    }
}

struct CableValues: Sendable {
    var readings: [CableParameter: CableLevel] = [:]
    var input: CableInput?
    var options = CableOptions()
    var measuredAt = Date()
    var pictureMode: Int?
    var hasReadings: Bool { !readings.isEmpty || input != nil || pictureMode != nil }
    var brightness: Int? { self[.brightness] }
    var contrast: Int? { self[.contrast] }
    var volume: Int? { self[.volume] }
    var source: String? { input?.title }
    var color: CableColor? { self[.preset].flatMap(CableColor.init) }
    var quick: [CableParameter] { [CableParameter.brightness, .contrast, .volume].filter { self[$0] != nil } }
    var gains: [CableParameter] { [CableParameter.red, .green, .blue].filter { self[$0] != nil } }
    var colorChoices: [CableColor] {
        guard let color, options.colors.contains(color) else { return [] }
        return options.colors
    }
    var inputChoices: [CableInput] {
        guard let input, options.inputs.contains(input) else { return [] }
        return options.inputs
    }
    var hasDisplayControls: Bool {
        brightness != nil || contrast != nil || color != nil || input != nil || pictureMode != nil
    }

    subscript(_ key: CableParameter) -> Int? {
        key == .preset ? readings[key]?.raw : readings[key]?.percent
    }

    func allows(_ key: CableParameter, target: Int) -> Bool {
        guard let current = readings[key], key.request(target, scale: current) != nil,
              options.allowsProbe(key) else { return false }
        if key == .preset { return colorChoices.contains { $0.rawValue == target } }
        return !key.isGain || (color?.isCustom == true && !colorChoices.isEmpty)
    }
}

@_silgen_name("IOAVServiceCreateWithService")
private func makeDisplayAV(_ allocator: CFAllocator?, _ node: io_service_t) -> Unmanaged<CFTypeRef>?
@_silgen_name("IOAVServiceCopyEDID")
private func copyDisplayEDID(_ av: CFTypeRef, _ data: UnsafeMutablePointer<Unmanaged<CFData>?>) -> IOReturn
@_silgen_name("IOAVServiceWriteI2C")
private func sendDisplayQuery(_ av: CFTypeRef, _ chip: UInt32, _ address: UInt32,
                              _ bytes: UnsafeRawPointer, _ size: UInt32) -> IOReturn
@_silgen_name("IOAVServiceReadI2C")
private func readDisplayReply(_ av: CFTypeRef, _ chip: UInt32, _ offset: UInt32,
                              _ bytes: UnsafeMutableRawPointer, _ size: UInt32) -> IOReturn

enum CableParameter: UInt8, Sendable, CaseIterable {
    case brightness = 0x10, contrast = 0x12, volume = 0x62
    case preset = 0x14, red = 0x16, green = 0x18, blue = 0x1A

    var title: String {
        switch self {
        case .brightness: return "亮度"
        case .contrast: return "对比度"
        case .volume: return "音量"
        case .preset: return "色温"
        case .red: return "红色"
        case .green: return "绿色"
        case .blue: return "蓝色"
        }
    }

    var icon: String {
        switch self {
        case .brightness: return "sun.max"
        case .contrast: return "circle.lefthalf.filled"
        case .volume: return "speaker.wave.2"
        case .preset: return "thermometer.medium"
        case .red, .green, .blue: return "circle.fill"
        }
    }

    var isGain: Bool { self == .red || self == .green || self == .blue }

    func request(_ target: Int, scale: CableLevel? = nil) -> [UInt8]? {
        guard self == .preset ? CableColor(rawValue: target) != nil : (0...100).contains(target) else { return nil }
        let raw = self == .preset ? target : (scale?.at(target)?.raw ?? target)
        guard self != .volume || raw != 0xFF else { return nil }
        return setPacket(code: rawValue, value: UInt16(raw))
    }
}

private func setPacket(code: UInt8, value: UInt16) -> [UInt8] {
    var bytes: [UInt8] = [0x84, 0x03, code, UInt8(value >> 8), UInt8(value & 255)]
    bytes.append(bytes.reduce(UInt8(0x6E ^ 0x51), ^))
    return bytes
}

enum CableInputResult: Sendable {
    case confirmed, unavailable, unverified
}

/// The input selector deliberately has no slider or queued-write path.
actor CableReader {
    static let shared = CableReader()
    private var cached: (display: CableMonitor, time: Date, options: CableOptions)?

    private func matchingChannel(_ monitor: CableMonitor) -> CFTypeRef? {
        var it: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &it) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(it) }
        var match: CFTypeRef?
        while true {
            let node = IOIteratorNext(it)
            if node == 0 { break }
            defer { IOObjectRelease(node) }
            guard DisplayLuminanceReader.property(node, "Location") as? String == "External",
                  let av = makeDisplayAV(nil, node)?.takeRetainedValue() else { continue }
            var bytes: Unmanaged<CFData>?
            guard copyDisplayEDID(av, &bytes) == 0, let data = bytes?.takeRetainedValue() as Data?,
                  data.count >= 128, data.prefix(8).elementsEqual([0,255,255,255,255,255,255,0]),
                  data.prefix(128).reduce(0, &+) == 0,
                  let id = MonitorEDIDIdentity.parse(attributes: [:], displayUUID: "", rawEDID: data),
                  id.identifier == monitor.identifier else { continue }
            guard match == nil else { return nil }
            match = av
        }
        return match
    }

    static func decode(_ reply: [UInt8], expected: UInt8) -> (value: Int, max: Int)? {
        guard reply.count == 11, reply[0] == 0x6E, reply[1] == 0x88, reply[2] == 0x02,
              reply[3] == 0, reply[4] == expected, reply.reduce(UInt8(0x50), ^) == 0 else { return nil }
        return (Int(reply[8]) * 256 + Int(reply[9]), Int(reply[6]) * 256 + Int(reply[7]))
    }

    private func get(_ code: UInt8, _ av: CFTypeRef) -> (value: Int, max: Int)? {
        var request: [UInt8] = [0x82, 0x01, code]
        request.append(request.reduce(UInt8(0x6E ^ 0x51), ^))
        retry: for attempt in 0..<4 {
            guard !Task.isCancelled else { return nil }
            usleep(55_000)
            // On this DisplayPort link the first inquiry often returns the DDC null message.
            for _ in 0..<(attempt == 2 ? 1 : 2) {
                guard !Task.isCancelled else { return nil }
                let result = request.withUnsafeBytes { data in
                    sendDisplayQuery(av, 0x37, 0x51, data.baseAddress!, 4)
                }
                if result != 0 { continue retry }
                usleep(15_000)
            }
            usleep(useconds_t(22_000 + 25_000 * attempt))
            var reply = [UInt8](repeating: 0, count: 11)
            let result = reply.withUnsafeMutableBytes { data in
                readDisplayReply(av, 0x37, 0, data.baseAddress!, 11)
            }
            if result == 0 {
                if let v = Self.decode(reply, expected: code) { return v }
                if reply[0] == 0x6E, reply[1] == 0x88, reply[2] == 2, reply[3] == 1,
                   reply[4] == code, reply.reduce(UInt8(0x50), ^) == 0 { return nil }
            }
        }
        return nil
    }

    static func capabilityChunk(_ reply: [UInt8], offset: Int) -> [UInt8]? {
        guard reply.count >= 6, reply[0] == 0x6E, reply[1] & 0x80 != 0,
              reply[2] == 0xE3, Int(reply[3]) * 256 + Int(reply[4]) == offset else { return nil }
        let length = Int(reply[1] & 0x7F)
        guard (3...35).contains(length), reply.count >= length + 3,
              reply.prefix(length + 3).reduce(UInt8(0x50), ^) == 0 else { return nil }
        return Array(reply[5..<(length + 2)])
    }

    private func readChunk(_ av: CFTypeRef, offset: Int) -> [UInt8]? {
        var request: [UInt8] = [0x83, 0xF3, UInt8(offset >> 8), UInt8(offset & 255)]
        request.append(request.reduce(UInt8(0x6E ^ 0x51), ^))
        for attempt in 0..<5 {
            guard !Task.isCancelled else { return nil }
            if attempt > 2 { usleep(120_000) }
            guard sendFrames(request, av, count: attempt == 2 ? 1 : 2) else { continue }
            usleep(55_000)
            var reply = [UInt8](repeating: 0, count: 38)
            let result = reply.withUnsafeMutableBytes { data in
                readDisplayReply(av, 0x37, 0, data.baseAddress!, UInt32(data.count))
            }
            if result == 0, let bytes = Self.capabilityChunk(reply, offset: offset) { return bytes }
        }
        return nil
    }

    private func options(_ monitor: CableMonitor, _ av: CFTypeRef) -> CableOptions {
        if let cached, cached.display == monitor, Date().timeIntervalSince(cached.time) < 120 {
            return cached.options
        }
        var bytes: [UInt8] = []
        for _ in 0..<32 {
            guard let chunk = readChunk(av, offset: bytes.count) else { break }
            bytes += chunk.prefix(while: { $0 != 0 })
            if chunk.isEmpty || chunk.contains(0) || bytes.last == 41 && bytes.filter({ $0 == 40 }).count == bytes.filter({ $0 == 41 }).count {
                guard let text = String(bytes: bytes, encoding: .ascii) else { break }
                let result = CableOptions(text)
                if !result.features.isEmpty {
                    cached = (monitor, Date(), result)
                    return result
                }
                if chunk.isEmpty || chunk.contains(0) { break }
            }
        }
        return CableOptions()
    }

    private func sendFrames(_ packet: [UInt8], _ av: CFTypeRef, count: Int = 2) -> Bool {
        // The DP bridge needs a duplicate frame, just as for Get VCP.
        guard !Task.isCancelled else { return false }
        usleep(50_000)
        for _ in 0..<count {
            guard !Task.isCancelled else { return false }
            let status = packet.withUnsafeBytes { data in
                sendDisplayQuery(av, 0x37, 0x51, data.baseAddress!, UInt32(data.count))
            }
            if status != 0 { return false }
            usleep(15_000)
        }
        return true
    }

    private func read(_ key: CableParameter, _ av: CFTypeRef) -> CableLevel? {
        guard let reply = get(key.rawValue, av) else { return nil }
        if key == .preset {
            // Non-continuous features sometimes report the number of choices as their maximum.
            guard CableColor(rawValue: reply.value) != nil else { return nil }
            return CableLevel(reply.value, maximum: 255)
        }
        // 0xFF can mean "fixed volume" on MCCS monitors.
        if key == .volume && (reply.value == 0xFF || reply.max == 0xFF) { return nil }
        return CableLevel(reply.value, maximum: reply.max)
    }

    private func attached(_ monitor: CableMonitor) -> Bool {
        !Task.isCancelled && CableMonitor.online().contains(monitor)
    }

    func change(_ parameter: CableParameter, to target: Int, expected: CableLevel,
                preset: CableColor? = nil, on monitor: CableMonitor) -> CableLevel? {
        guard let bytes = parameter.request(target, scale: expected) else { return nil }
        for attempt in 0..<2 {
            if attempt > 0 { usleep(160_000) }
            guard attached(monitor), let av = matchingChannel(monitor) else { return nil }
            let allowed = options(monitor, av)
            guard allowed.allowsProbe(parameter) else { return nil }
            if parameter == .preset {
                let colors = allowed.colors.map(\.rawValue)
                guard colors.contains(expected.raw), colors.contains(target) else { return nil }
            }
            if parameter.isGain {
                guard let preset, preset.isCustom, allowed.colors.contains(preset),
                      read(.preset, av)?.raw == preset.rawValue else { return nil }
            }
            guard let start = read(parameter, av) else { continue }
            guard start == expected, parameter == .preset ? start.raw != target : start.percent != target
            else { return start }
            guard attached(monitor) else { return nil }
            let sent = sendFrames(bytes, av)
            usleep(parameter == .preset ? 220_000 : 50_000)
            guard let result = read(parameter, av) else { continue }
            if result != start || attempt > 0 || !sent { return result }
        }
        return nil
    }

    /// Input changes can disconnect the control channel. Never auto-retry or guess success.
    func switchInput(to target: CableInput, expected: CableInput, on monitor: CableMonitor) -> CableInputResult {
        guard target != expected, attached(monitor), let av = matchingChannel(monitor) else { return .unavailable }
        let supported = options(monitor, av).inputs
        guard supported.contains(target), supported.contains(expected),
              get(0x60, av)?.value == expected.rawValue, attached(monitor) else { return .unavailable }
        let packet = setPacket(code: 0x60, value: UInt16(target.rawValue))
        guard sendFrames(packet, av) else { return .unverified }
        usleep(500_000)
        guard attached(monitor), get(0x60, av)?.value == target.rawValue else { return .unverified }
        return .confirmed
    }

    func measure(_ monitor: CableMonitor, refreshOptions: Bool = false) -> CableValues {
        if refreshOptions { cached = nil }
        // A mode change can briefly detach the DCP proxy. Retry reads only, never replay a user action.
        for pass in 0..<2 {
            guard !Task.isCancelled else { break }
            if pass > 0 { usleep(250_000) }
            guard attached(monitor), let av = matchingChannel(monitor) else { continue }
            let values = readValues(monitor, av)
            if values.hasReadings || pass > 0 { return values }
        }
        return CableValues()
    }

    private func readValues(_ monitor: CableMonitor, _ av: CFTypeRef) -> CableValues {
        var values = CableValues()
        let capabilities = options(monitor, av)
        values.options = capabilities
        for key in [CableParameter.brightness, .contrast, .volume, .preset] where capabilities.allowsProbe(key) {
            guard !Task.isCancelled else { return CableValues() }
            values.readings[key] = read(key, av) ?? read(key, av)
        }
        if values.color?.isCustom == true, !values.colorChoices.isEmpty {
            for key in [CableParameter.red, .green, .blue] where capabilities.allowsProbe(key) {
                values.readings[key] = read(key, av)
            }
        }
        if capabilities.features.contains(0x60), let source = get(0x60, av) ?? get(0x60, av) {
            values.input = CableInput(rawValue: source.value)
        }
        if capabilities.features.contains(0xDC) {
            values.pictureMode = (get(0xDC, av) ?? get(0xDC, av))?.value
        }
        values.measuredAt = Date()
        return values
    }
}
