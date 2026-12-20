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

    static func attached(_ result: MonitorEDIDReadResult) -> CableMonitor? {
        guard let identity = result.identity, let identifier = identity.identifier,
              identifier == "XMI3007" else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: 32)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return nil }
        let matched = ids.prefix(Int(count)).filter {
            CGDisplayIsBuiltin($0) == 0 && CGDisplayVendorNumber($0) == 0x61A9
                && CGDisplayModelNumber($0) == 0x3007
        }
        guard matched.count == 1, let id = matched.first else { return nil }
        var resolution: String?
        var refreshRate: String?
        if let m = CGDisplayCopyDisplayMode(id) {
            resolution = "\(m.pixelWidth) × \(m.pixelHeight)"
            if m.refreshRate > 0 {
                let hz = m.refreshRate.formatted(.number.precision(.fractionLength(0...2)))
                refreshRate = "\(hz) Hz"
            }
        }
        let name = identity.productName.flatMap { $0.isEmpty ? nil : $0 } ?? "Mi Monitor"
        return CableMonitor(identifier: identifier, name: name, resolution: resolution,
                            refreshRate: refreshRate, uuid: identity.edidUUID, displayID: id)
    }
}

enum CableColor: Int, CaseIterable, Sendable {
    case warm = 0x04, standard = 0x05, cool = 0x08, custom = 0x0B
    var title: String {
        switch self {
        case .warm: return "暖色"
        case .standard: return "标准"
        case .cool: return "冷色"
        case .custom: return "自定义"
        }
    }
}

enum CableInput: Int, CaseIterable, Sendable {
    case dp1 = 0x0F, dp2 = 0x10, hdmi1 = 0x11, hdmi2 = 0x12
    var title: String {
        switch self {
        case .dp1: return "DisplayPort 1"
        case .dp2: return "DisplayPort 2"
        case .hdmi1: return "HDMI 1"
        case .hdmi2: return "HDMI 2"
        }
    }
}

/// Accept only known choices explicitly advertised by this display's VCP table.
struct CableOptions: Sendable {
    var colors: [CableColor] = []
    var inputs: [CableInput] = []

    init(_ capabilities: String = "") {
        let text = capabilities.uppercased()
        guard let start = text.range(of: "VCP(")?.upperBound else { return }
        var rest = text[start...]
        while let c = rest.first {
            if c.isWhitespace { rest = rest.dropFirst(); continue }
            if c == ")" { return }
            let key = rest.prefix(while: { $0.isHexDigit })
            guard key.count == 2 else { break }
            rest = rest.dropFirst(2).drop(while: { $0.isWhitespace })
            guard rest.first == "(" else { continue }
            guard let end = rest.firstIndex(of: ")") else { break }
            let codes = rest[rest.index(after: rest.startIndex)..<end].split(whereSeparator: { $0.isWhitespace })
            let values = codes.compactMap { $0.count == 2 ? Int($0, radix: 16) : nil }
            guard codes.count == values.count else { break }
            if key == "14" { colors = CableColor.allCases.filter { values.contains($0.rawValue) } }
            if key == "60" { inputs = CableInput.allCases.filter { values.contains($0.rawValue) } }
            rest = rest[rest.index(after: end)...]
        }
        self.colors = []
        self.inputs = []
    }
}

struct CableValues: Sendable {
    var levels: [CableParameter: Int] = [:]
    var input: CableInput?
    var options = CableOptions()
    var measuredAt = Date()
    var hasReadings: Bool { !levels.isEmpty || input != nil }
    var brightness: Int? { levels[.brightness] }
    var contrast: Int? { levels[.contrast] }
    var volume: Int? { levels[.volume] }
    var source: String? { input?.title }
    var color: CableColor? { levels[.preset].flatMap(CableColor.init) }

    subscript(_ key: CableParameter) -> Int? {
        get { levels[key] }
        set { levels[key] = newValue }
    }

    func allows(_ key: CableParameter, target: Int) -> Bool {
        guard let current = self[key], key.request(target) != nil else { return false }
        if key == .preset {
            return options.colors.contains { $0.rawValue == current } &&
                options.colors.contains { $0.rawValue == target }
        }
        return !key.isGain || color == .custom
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

    func request(_ target: Int) -> [UInt8]? {
        guard self == .preset ? CableColor(rawValue: target) != nil : (0...100).contains(target) else { return nil }
        return setPacket(code: rawValue, value: UInt8(target))
    }
}

private func setPacket(code: UInt8, value: UInt8) -> [UInt8] {
    var bytes: [UInt8] = [0x84, 0x03, code, 0, value]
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
        retry: for attempt in 0..<3 {
            guard !Task.isCancelled else { return nil }
            usleep(55_000)
            // On this DisplayPort link the first inquiry often returns the DDC null message.
            for _ in 0..<2 {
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
            if result == 0, let v = Self.decode(reply, expected: code) { return v }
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
        for _ in 0..<3 {
            guard sendPair(request, av) else { continue }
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
            if chunk.isEmpty || chunk.contains(0) || bytes.last == 41 && bytes.suffix(2) == [41, 41] {
                guard let text = String(bytes: bytes, encoding: .ascii) else { break }
                let result = CableOptions(text)
                if !result.colors.isEmpty || !result.inputs.isEmpty {
                    cached = (monitor, Date(), result)
                    return result
                }
                if chunk.isEmpty || chunk.contains(0) { break }
            }
        }
        return CableOptions()
    }

    private func sendPair(_ packet: [UInt8], _ av: CFTypeRef) -> Bool {
        // The DP bridge needs a duplicate frame, just as for Get VCP.
        guard !Task.isCancelled else { return false }
        usleep(50_000)
        for _ in 0..<2 {
            guard !Task.isCancelled else { return false }
            let status = packet.withUnsafeBytes { data in
                sendDisplayQuery(av, 0x37, 0x51, data.baseAddress!, UInt32(data.count))
            }
            if status != 0 { return false }
            usleep(15_000)
        }
        return true
    }

    private func read(_ key: CableParameter, _ av: CFTypeRef) -> Int? {
        guard let reply = get(key.rawValue, av) else { return nil }
        if key == .preset { return CableColor(rawValue: reply.value)?.rawValue }
        guard reply.max == 100, reply.value <= 100 else { return nil }
        return reply.value
    }

    private func attached(_ monitor: CableMonitor) -> Bool {
        !Task.isCancelled && monitor.identifier == "XMI3007" &&
            CableMonitor.attached(MonitorEDIDReader.readCurrentMonitor()) == monitor
    }

    func change(_ parameter: CableParameter, to target: Int, expected: Int,
                on monitor: CableMonitor) -> Int? {
        guard let bytes = parameter.request(target) else { return nil }
        // Reopen and compare again on a null reply. A successful write is never repeated.
        for attempt in 0..<2 {
            if attempt > 0 { usleep(160_000) }
            guard attached(monitor), let av = matchingChannel(monitor) else { return nil }
            if parameter == .preset {
                let colors = options(monitor, av).colors.map(\.rawValue)
                guard colors.contains(expected), colors.contains(target) else { return nil }
            }
            if parameter.isGain, read(.preset, av) != CableColor.custom.rawValue { return nil }
            guard let start = read(parameter, av) else { continue }
            guard start == expected, start != target else { return start }
            guard attached(monitor) else { return nil }
            let sent = sendPair(bytes, av)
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
        let packet = setPacket(code: 0x60, value: UInt8(target.rawValue))
        guard sendPair(packet, av) else { return .unverified }
        usleep(500_000)
        guard attached(monitor), get(0x60, av)?.value == target.rawValue else { return .unverified }
        return .confirmed
    }

    func measure(_ monitor: CableMonitor) -> CableValues {
        guard attached(monitor), let av = matchingChannel(monitor) else { return CableValues() }
        var values = CableValues()
        for key in [CableParameter.brightness, .contrast, .volume, .preset] {
            values[key] = read(key, av) ?? read(key, av)
        }
        if values.color == .custom {
            for key in [CableParameter.red, .green, .blue] { values[key] = read(key, av) }
        }
        if let source = get(0x60, av) ?? get(0x60, av) {
            values.input = CableInput(rawValue: source.value)
        }
        values.options = options(monitor, av)
        values.measuredAt = Date()
        return values
    }
}
