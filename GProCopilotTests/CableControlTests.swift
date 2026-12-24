import XCTest
@testable import GProCopilot

final class CableControlTests: XCTestCase {
    func testBoundedRequestsExcludeSource() {
        XCTAssertNil(CableParameter(rawValue: 0x60))
        XCTAssertEqual(CableParameter.allCases.map(\.rawValue), [0x10, 0x12, 0x62, 0x14, 0x16, 0x18, 0x1A])
        XCTAssertEqual(CableParameter.brightness.request(50), [0x84,0x03,0x10,0,0x32,0x9A])
        XCTAssertEqual(CableParameter.contrast.request(89), [0x84,0x03,0x12,0,0x59,0xF3])
        for parameter in CableParameter.allCases {
            XCTAssertNil(parameter.request(-1))
            XCTAssertNil(parameter.request(101))
            for level in 0...100 {
                if parameter == .preset && !(1...12).contains(level) {
                    XCTAssertNil(parameter.request(level))
                    continue
                }
                guard let bytes = parameter.request(level) else { return XCTFail("Missing valid request") }
                XCTAssertEqual(bytes.count, 6)
                XCTAssertEqual(bytes[2], parameter.rawValue)
                XCTAssertEqual(bytes[4], UInt8(level))
                XCTAssertEqual(bytes.reduce(UInt8(0x6E ^ 0x51), ^), 0)
            }
        }
    }

    func testAdvertisedChoicesAndGainGating() {
        let options = CableOptions("(prot(monitor)vcp(10 12 14(04 05 08 0B FF) 16 18 1A 60( 11 12 0F 10 99) 62)mswhql(1))")
        XCTAssertEqual(options.colors, [.warm, .standard, .cool, .custom])
        XCTAssertEqual(options.inputs, [.dp1, .dp2, .hdmi1, .hdmi2])
        XCTAssertEqual(CableOptions("vcp(14(05)60(10))").inputs, [.dp2])
        XCTAssertEqual(CableOptions("vcp(14(05)60(10)").colors, [])
        XCTAssertEqual(CableOptions("14(05)60(10)").inputs, [])
        XCTAssertEqual(CableOptions("vcp(14(05 ZZ)60(10))").colors, [])
        let half = CableLevel(50, maximum: 100)!
        var values = CableValues(readings: [.preset: CableLevel(5, maximum: 255)!, .red: half, .volume: half],
                                 options: options)
        XCTAssertEqual(values.allows(.red, target: 49), false)
        XCTAssertEqual(values.allows(.volume, target: 101), false)
        XCTAssertEqual(values.allows(.volume, target: 49), true)
        XCTAssertEqual(values.allows(.contrast, target: 49), false)
        XCTAssertEqual(values.allows(.preset, target: 11), true)
        values.readings[.preset] = CableLevel(11, maximum: 255)
        XCTAssertEqual(values.allows(.red, target: 49), true)
        values.options = CableOptions("vcp(14(0B 04))")
        XCTAssertEqual(values.allows(.preset, target: 5), false)
        XCTAssertEqual(values.allows(.preset, target: 4), true)
    }

    func testCapabilityReplyBoundsAndChecksum() {
        var chunk: [UInt8] = [0x6E, 0x86, 0xE3, 0, 32, 118, 99, 112]
        chunk.append(chunk.reduce(UInt8(0x50), ^))
        XCTAssertEqual(CableReader.capabilityChunk(chunk + [0, 0], offset: 32), [118, 99, 112])
        XCTAssertNil(CableReader.capabilityChunk(chunk, offset: 0))
        for n in 0..<chunk.count {
            XCTAssertNil(CableReader.capabilityChunk(Array(chunk.prefix(n)), offset: 32))
            var bad = chunk
            bad[n] ^= 1
            XCTAssertNil(CableReader.capabilityChunk(bad, offset: 32))
        }
    }

    func testReplyValidation() {
        let sample: [UInt8] = [0x6E,0x88,0x02,0,0x10,0,0,0x64,0,0x28,0xE8]
        XCTAssertEqual(CableReader.decode(sample, expected: 0x10)?.value, 40)
        XCTAssertNil(CableReader.decode(sample, expected: 0x12))
        XCTAssertNil(CableReader.decode(Array(sample.dropLast()), expected: 0x10))
        for i in sample.indices {
            var corrupted = sample
            corrupted[i] ^= 1
            XCTAssertNil(CableReader.decode(corrupted, expected: 0x10))
        }
    }

    func testWiredDiscoveryDoesNotChangeXiaomiPairing() {
        XCTAssertEqual(CableMonitor.pnp(vendor: 0x4D67, product: 0x2786), "SKG2786")
        XCTAssertEqual(CableMonitor.pnp(vendor: 0x61A9, product: 0x3007), "XMI3007")
        XCTAssertNil(CableMonitor.pnp(vendor: 0xFFFF, product: 0x3007))
        XCTAssertNil(CableMonitor.pnp(vendor: 0x0001, product: 0x3007))
        XCTAssertNil(CableMonitor.pnp(vendor: 0x4D67, product: 0x10000))
        let identity = MonitorEDIDIdentity(manufacturer: "SKG", productID: 0x2786,
                                          productName: "H27T22S-3", edidUUID: nil)
        XCTAssertEqual(identity.isXiaomiMonitor, false)
    }

    func testKTCProfileAndReadOnlyMode() {
        let options = CableOptions("(prot(monitor)type(lcd)MStarcmds(01 02 03 07 0C E3 F3)vcp(02 04 05 08 10 12 14(05 08 0B 0C) 16 18 1A 52 60( 11 12 0F 10) AA(01 02) AC AE B2 B6 C6 C8 C9 D6(01 04 05) DC(00 02 03 05 ) DF FD)mccs_ver(2.1)mswhql(1))")
        let half = CableLevel(50, maximum: 100)!
        var values = CableValues(readings: [.brightness: half, .contrast: half, .preset: CableLevel(5, maximum: 255)!],
                                 input: .dp1, options: options, pictureMode: 1)
        XCTAssertEqual(values.quick, [.brightness, .contrast])
        XCTAssertEqual(values.inputChoices, [.dp1, .dp2, .hdmi1, .hdmi2])
        XCTAssertEqual(options.allowsProbe(.volume), false)
        XCTAssertEqual(values.allows(.volume, target: 50), false)
        XCTAssertEqual(values.colorChoices, [.standard, .cool, .custom, .custom2])
        XCTAssertEqual(values.allows(.preset, target: 4), false)
        XCTAssertEqual(values.allows(.preset, target: 12), true)
        XCTAssertEqual(options.pictureModes, [0, 2, 3, 5])
        XCTAssertNil(CableParameter(rawValue: 0xDC))
        XCTAssertEqual(values.gains, [])
        values.readings[.preset] = CableLevel(12, maximum: 255)
        values.readings[.green] = half
        XCTAssertEqual(values.gains, [.green])
        XCTAssertEqual(values.allows(.green, target: 40), true)
        XCTAssertEqual(values.allows(.blue, target: 40), false)
    }

    func testRedmiWiredProfile() {
        let options = CableOptions("(prot(monitor)type(lcd)MStarcmds(01 02 03 07 0C E3 F3)vcp(02 04 05 08 10 12 14(04 05 08 0B) 16 18 1A 52 60( 11 12 0F 10) 62 AA(01 02) AC AE B2 B6 C6 C8 C9 D6(01 05)CC(02 0D) DF FD)mccs_ver(2.1)mswhql(1))")
        var values = CableValues(readings: [.brightness: CableLevel(40, maximum: 100)!,
                                            .contrast: CableLevel(75, maximum: 100)!,
                                            .volume: CableLevel(50, maximum: 100)!,
                                            .preset: CableLevel(5, maximum: 255)!],
                                 input: .dp2, options: options)
        XCTAssertEqual(values.quick, [.brightness, .contrast, .volume])
        XCTAssertEqual(values.colorChoices, [.warm, .standard, .cool, .custom])
        XCTAssertEqual(values.allows(.preset, target: 12), false)
        XCTAssertEqual(values.allows(.volume, target: 49), true)
        XCTAssertEqual(values.inputChoices, [.dp1, .dp2, .hdmi1, .hdmi2])
        values.readings[.volume] = nil
        XCTAssertEqual(values.quick, [.brightness, .contrast])
        XCTAssertEqual(values.allows(.volume, target: 49), false)
    }

    func testScaleRoundTripAndReservedValues() {
        XCTAssertNil(CableLevel(-1, maximum: 100))
        XCTAssertNil(CableLevel(10, maximum: 0))
        XCTAssertNil(CableLevel(101, maximum: 100))
        XCTAssertNil(CableLevel(0, maximum: 65536))
        let high = CableLevel(500, maximum: 1000)!
        XCTAssertEqual(high.percent, 50)
        XCTAssertEqual(high.at(50), high)
        XCTAssertEqual(high.at(100)?.raw, 1000)
        XCTAssertNil(high.at(101))
        XCTAssertNil(high.at(-1))
        XCTAssertEqual(CableParameter.brightness.request(50, scale: high).map { [$0[3], $0[4]] }, [1, 244])
        XCTAssertNil(CableParameter.volume.request(100, scale: CableLevel(0, maximum: 255)))
        let coarse = CableLevel(2, maximum: 5)!
        XCTAssertEqual(coarse.shortcut(from: 40, direction: 1), 60)
        XCTAssertEqual(coarse.step(from: 40, direction: -1), 20)
        XCTAssertEqual(coarse.step(from: 0, direction: -1), 0)
        for max in 1...100 {
            for raw in 0...max {
                let level = CableLevel(raw, maximum: max)!
                XCTAssertEqual(level.at(level.percent), level)
            }
        }
    }

    func testOtherXiaomiSnapshotDoesNotMaskWiredDisplay() {
        let agent = MonitorEDIDIdentity(manufacturer: "XMI", productID: 0x3009,
                                        productName: "Mi Monitor", edidUUID: "one")
        let wired = MonitorEDIDIdentity(manufacturer: "XMI", productID: 0x3007,
                                        productName: "Mi Monitor", edidUUID: "two")
        XCTAssertEqual(CableMonitor.uniqueIdentity(for: "XMI3007", in: [agent, wired]), wired)
        XCTAssertEqual(CableMonitor.uniqueIdentity(for: "XMI3007", in: [wired, agent]), wired)
        XCTAssertNil(CableMonitor.uniqueIdentity(for: "XMI3007", in: [agent]))
        XCTAssertNil(CableMonitor.uniqueIdentity(for: "XMI3007", in: [wired, agent, wired]))
    }

    func testAmbiguousDisplaysAndSelection() {
        let a = CableMonitor(identifier: "SKG2786", name: "KTC", resolution: nil, refreshRate: nil,
                             uuid: "a", displayID: 2)
        let b = CableMonitor(identifier: "XMI3007", name: "Mi", resolution: nil, refreshRate: nil,
                             uuid: "b", displayID: 3)
        let twin = CableMonitor(identifier: "SKG2786", name: "KTC", resolution: nil, refreshRate: nil,
                                uuid: "c", displayID: 4)
        XCTAssertEqual(CableMonitor.uniqueDisplays([a, b, twin]), [b])
        XCTAssertEqual(CableMonitor.uniqueDisplays([a, b]), [a, b])
        XCTAssertEqual(CableMonitor.choose([a, b], keeping: nil, main: 3), b)
        XCTAssertEqual(CableMonitor.choose([a, b], keeping: a, main: 3), a)
        XCTAssertEqual(CableMonitor.choose([b], keeping: a, main: 2), b)
        XCTAssertNil(CableMonitor.choose([], keeping: a, main: 2))
    }

    func testTruncatedAndUnadvertisedChoices() {
        for invalid in ["vcp(14(05) 62", "vcp(10 14(05 ZZ))", "vcp(10 12 10)", "vcp(10 12 14(05(08)))"] {
            let options = CableOptions(invalid)
            XCTAssertEqual(options.features.isEmpty, true)
            XCTAssertEqual(options.allowsProbe(.brightness), true)
            XCTAssertEqual(options.allowsProbe(.preset), false)
            XCTAssertEqual(options.allowsProbe(.green), false)
        }
        let options = CableOptions("vcp(10 14(05 0B) 60(01 03 11))")
        let values = CableValues(readings: [.preset: CableLevel(8, maximum: 255)!], input: .dp1, options: options)
        XCTAssertEqual(values.colorChoices, [])
        XCTAssertEqual(values.inputChoices, [])
        XCTAssertEqual(values.allows(.preset, target: 5), false)
        XCTAssertEqual(options.inputs, [.vga1, .dvi1, .hdmi1])
        XCTAssertEqual(options.allowsProbe(.contrast), false)
        var unsupported: [UInt8] = [0x6E, 0x88, 0x02, 0x01, 0x62, 0, 0, 100, 0, 50]
        unsupported.append(unsupported.reduce(UInt8(0x50), ^))
        XCTAssertNil(CableReader.decode(unsupported, expected: 0x62))
    }
}
