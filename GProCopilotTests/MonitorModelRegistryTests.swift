import XCTest
@testable import GProCopilot

/// EDID → 机型注册表、未知/不可用区分、档案自洽性。
final class MonitorModelRegistryTests: XCTestCase {

    private func identity(manufacturer: String?, productID: Int?,
                          productName: String? = nil) -> MonitorEDIDIdentity {
        MonitorEDIDIdentity(manufacturer: manufacturer, productID: productID,
                            productName: productName, edidUUID: nil)
    }

    // MARK: - Mapping

    func testXMI3009MapsToGPro27U2026() {
        let result = MonitorEDIDReadResult.available(
            identity(manufacturer: "XMI", productID: 0x3009))
        let resolution = MonitorModelRegistry.resolve(result)

        guard case .identified(let model, let identifier) = resolution else {
            return XCTFail("XMI3009 应解析为已知机型")
        }
        XCTAssertEqual(identifier, "XMI3009")
        XCTAssertEqual(model.id, "G Pro 27U 2026")
        XCTAssertEqual(model.displayName, "G Pro 27U 2026")
    }

    func testXMI27B3MapsToGPro27U() {
        let result = MonitorEDIDReadResult.available(
            identity(manufacturer: "XMI", productID: 0x27B3))
        let resolution = MonitorModelRegistry.resolve(result)

        guard case .identified(let model, let identifier) = resolution else {
            return XCTFail("XMI27B3 应解析为已知机型")
        }
        XCTAssertEqual(identifier, "XMI27B3")
        XCTAssertEqual(model.id, "G Pro 27U")
    }

    func testUnknownEDIDPreservesIdentifierAndDisplaysMiMonitor() {
        let result = MonitorEDIDReadResult.available(
            identity(manufacturer: "XMI", productID: 0x1234))
        let resolution = MonitorModelRegistry.resolve(result)

        guard case .unknown(let identifier) = resolution else {
            return XCTFail("未注册的 EDID 应解析为未知机型")
        }
        XCTAssertEqual(identifier, "XMI1234")

        let profile = MonitorProfile.make(from: result)
        XCTAssertEqual(profile?.edidIdentifier, "XMI1234")
        XCTAssertEqual(profile?.modelID, MonitorModelRegistry.unidentified.id)
        XCTAssertEqual(profile?.safeDisplayName, "MiMonitor")
    }

    func testUnavailableIsDistinctFromUnknownEDID() {
        XCTAssertEqual(MonitorModelRegistry.resolve(.unavailable), .unavailable)
        XCTAssertNil(MonitorProfile.make(from: .unavailable),
                     "读取失败不能生成未知机型档案")
    }

    func testXMI300AMapsToGPro32U2026() {
        let result = MonitorEDIDReadResult.available(
            identity(manufacturer: "XMI", productID: 0x300A))
        let resolution = MonitorModelRegistry.resolve(result)

        guard case .identified(let model, let identifier) = resolution else {
            return XCTFail("XMI300A 应解析为已知机型")
        }
        XCTAssertEqual(identifier, "XMI300A")
        XCTAssertEqual(model.id, "G Pro 32U 2026")
        XCTAssertEqual(model.displayName, "G Pro 32U 2026")

        let profile = MonitorProfile.make(from: result)
        XCTAssertEqual(profile?.modelID, "G Pro 32U 2026")
        XCTAssertEqual(profile?.safeDisplayName, "G Pro 32U 2026")
    }

    func testGPro32U2026ParticipatesInEDIDMatching() {
        XCTAssertTrue(MonitorModelRegistry.matchedModels.contains { $0.id == "G Pro 32U 2026" },
                      "已验证 EDID 的机型应参与匹配")
    }

    // MARK: - Parsing existing macOS attributes

    func testParsesProductAttributesFromMacOSDisplayAttributes() {
        let attributes: [String: Any] = [
            "ProductAttributes": [
                "ManufacturerID": "XMI",
                "ProductID": 12297,
                "ProductName": "Mi Monitor",
            ],
        ]
        let identity = MonitorEDIDIdentity.parse(
            attributes: attributes, displayUUID: "EDID-UUID")

        XCTAssertEqual(identity?.manufacturer, "XMI")
        XCTAssertEqual(identity?.productID, 12297)
        XCTAssertEqual(identity?.identifier, "XMI3009")
        XCTAssertEqual(identity?.productName, "Mi Monitor")
        XCTAssertEqual(identity?.edidUUID, "EDID-UUID")
    }

    func testParsesRawEDIDWhenProductAttributesAreIncomplete() {
        let identity = MonitorEDIDIdentity.parse(
            attributes: [:], displayUUID: "raw",
            rawEDID: rawEDID(productID: 0x3009))

        XCTAssertEqual(identity?.manufacturer, "XMI")
        XCTAssertEqual(identity?.productID, 0x3009)
        XCTAssertEqual(identity?.identifier, "XMI3009")
        XCTAssertEqual(identity?.productName, "Mi Monitor")
    }

    func testRawEDIDUsesBigEndianManufacturerAndLittleEndianProductCode() {
        XCTAssertEqual(
            MonitorEDIDIdentity.parse(attributes: [:], displayUUID: "raw",
                                      rawEDID: rawEDID(productID: 0x27B3))?
                .identifier,
            "XMI27B3")
    }

    func testRawEDIDWinsOverConflictingProductAttributes() {
        let attributes: [String: Any] = [
            "ProductAttributes": [
                "ManufacturerID": "XMI",
                "ProductID": 0x3009,
            ],
        ]
        let identity = MonitorEDIDIdentity.parse(
            attributes: attributes, displayUUID: "raw",
            rawEDID: rawEDID(productID: 0x27B3))

        XCTAssertEqual(identity?.identifier, "XMI27B3")
    }

    func testMissingHalfOfIdentifierIsAvailableButUnknown() {
        let manufacturerOnly = MonitorEDIDIdentity.parse(
            attributes: ["ProductAttributes": ["ManufacturerID": "XMI"]],
            displayUUID: "u")
        XCTAssertNil(manufacturerOnly?.identifier)
        XCTAssertEqual(MonitorModelRegistry.resolve(.available(manufacturerOnly!)),
                       .unknown(identifier: nil))

        let productOnly = MonitorEDIDIdentity.parse(
            attributes: ["ProductAttributes": ["ProductID": 0x3009]],
            displayUUID: "u")
        XCTAssertNil(productOnly?.identifier)
        XCTAssertEqual(MonitorModelRegistry.resolve(.available(productOnly!)),
                       .unknown(identifier: nil))
    }

    private func rawEDID(productID: Int) -> Data {
        var edid = Data(repeating: 0, count: 128)
        edid.replaceSubrange(0..<8, with: [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00])
        // XMI = 0x61A9，EDID 第 8/9 字节为大端；产品码 0x3009 为小端。
        edid[8] = 0x61
        edid[9] = 0xA9
        edid[10] = UInt8(productID & 0xFF)
        edid[11] = UInt8((productID >> 8) & 0xFF)
        edid[57] = 0xFC // descriptor tag: product name
        let name = Array("Mi Monitor".utf8)
        edid.replaceSubrange(59..<(59 + name.count), with: name)
        edid[59 + name.count] = 0x0A
        return edid
    }

    func testOnlyExternalXiaomiDisplayIsSelected() {
        let builtin = MonitorEDIDSnapshot(
            identity: identity(manufacturer: "APP", productID: 0x1234),
            supportsBacklightControl: true)
        let otherBrand = MonitorEDIDSnapshot(
            identity: identity(manufacturer: "DEL", productID: 0xABCD),
            supportsBacklightControl: false)
        let monitor = MonitorEDIDSnapshot(
            identity: identity(manufacturer: "XMI", productID: 0x3009,
                               productName: "Mi Monitor"),
            supportsBacklightControl: false)

        guard case .available(let selected) =
                MonitorEDIDReader.resolve(from: [builtin, otherBrand, monitor]) else {
            return XCTFail("应选中外接的小米显示器")
        }
        XCTAssertEqual(selected.identifier, "XMI3009")

        XCTAssertEqual(MonitorEDIDReader.resolve(from: [builtin, otherBrand]), .unavailable,
                       "其他品牌外接屏不能绑定到本项目的显示器身份上")
        XCTAssertEqual(MonitorEDIDReader.resolve(from: [builtin]), .unavailable)
    }

    // MARK: - Profile safety

    func testProfileUsesRegistryDisplayNameAndFallsBackSafely() {
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let valid = MonitorProfile(
            edidIdentifier: "XMI3009", modelID: "G Pro 27U 2026",
            displayName: "被篡改的名称", lastVerifiedAt: date,
            productName: "Mi Monitor", edidUUID: "u")
        XCTAssertEqual(valid.safeDisplayName, "G Pro 27U 2026")

        let mismatched = MonitorProfile(
            edidIdentifier: "XMI27B3", modelID: "G Pro 27U 2026",
            displayName: "G Pro 27U 2026", lastVerifiedAt: date,
            productName: nil, edidUUID: nil)
        XCTAssertEqual(mismatched.safeDisplayName, "MiMonitor",
                       "档案 EDID 与机型不一致时必须回退")

        let unknownModel = MonitorProfile(
            edidIdentifier: "XMI9999", modelID: "Future Model",
            displayName: "Future Model", lastVerifiedAt: date,
            productName: nil, edidUUID: nil)
        XCTAssertEqual(unknownModel.safeDisplayName, "MiMonitor",
                       "本版本不认识的 modelID 必须回退")
    }
}
