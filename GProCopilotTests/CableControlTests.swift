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
                if parameter == .preset && ![4, 5, 8, 11].contains(level) {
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
        var values = CableValues(levels: [.preset: 5, .red: 50, .volume: 50], options: options)
        XCTAssertEqual(values.allows(.red, target: 49), false)
        XCTAssertEqual(values.allows(.volume, target: 101), false)
        XCTAssertEqual(values.allows(.volume, target: 49), true)
        XCTAssertEqual(values.allows(.contrast, target: 49), false)
        XCTAssertEqual(values.allows(.preset, target: 11), true)
        values[.preset] = 11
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

    func testOtherModelsStayOnTheirExistingPath() {
        let other = MonitorEDIDIdentity(manufacturer: "XMI", productID: 0x3009,
                                        productName: "Mi Monitor", edidUUID: nil)
        XCTAssertNil(CableMonitor.attached(.unavailable))
        XCTAssertNil(CableMonitor.attached(.available(other)))
    }
}
