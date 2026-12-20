import Foundation

/// 本机保存的配对凭据：设备身份 + 32 字节 Token（hex 编码）。
///
/// 凭据以权限为 `0600` 的明文 JSON 存储。
struct AgentCredentials: Codable, Equatable {
    static let deviceIdByteCount = 16
    static let tokenByteCount = 32
    static let maxFileBytes = 1024

    /// 32 位小写 hex（16 字节）。
    let deviceId: String
    /// 64 位小写 hex（32 字节）。
    let token: String

    init(deviceId: String, token: String) throws {
        guard Self.isLowerHex(deviceId, byteCount: Self.deviceIdByteCount) else {
            throw AgentCredentialsError.invalidHexEncoding(field: "deviceId")
        }
        guard Self.isLowerHex(token, byteCount: Self.tokenByteCount) else {
            throw AgentCredentialsError.invalidHexEncoding(field: "token")
        }
        self.deviceId = deviceId
        self.token = token
    }

    /// 校验失败也会拒绝反序列化：损坏文件不能进入连接流程。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let deviceId = try container.decode(String.self, forKey: .deviceId)
        let token = try container.decode(String.self, forKey: .token)
        do {
            try self.init(deviceId: deviceId, token: token)
        } catch {
            throw DecodingError.dataCorrupted(
                .init(codingPath: container.codingPath,
                      debugDescription: "invalid credentials"))
        }
    }

    /// Token 的原始字节。
    var tokenBytes: Data? { Self.decodeHex(token) }

    // MARK: - hex

    static func isLowerHex(_ text: String, byteCount: Int) -> Bool {
        guard text.utf8.count == byteCount * 2 else { return false }
        for byte in text.utf8 {
            switch byte {
            case 0x30...0x39, 0x61...0x66: continue
            default: return false
            }
        }
        return true
    }

    static func decodeHex(_ text: String) -> Data? {
        let bytes = Array(text.utf8)
        guard bytes.count % 2 == 0 else { return nil }
        var output = Data(capacity: bytes.count / 2)
        var high: UInt8?
        for byte in bytes {
            let nibble: UInt8
            switch byte {
            case 0x30...0x39: nibble = byte - 0x30
            case 0x61...0x66: nibble = byte - 0x61 + 10
            default: return nil
            }
            if let pending = high {
                output.append((pending << 4) | nibble)
                high = nil
            } else {
                high = nibble
            }
        }
        return high == nil ? output : nil
    }

    static func encodeHex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// 仅保留前 8 位用于日志/错误关联；不足 8 位时完全脱敏。
    static func maskedDeviceId(_ deviceId: String) -> String {
        guard deviceId.count >= 8 else { return "<redacted>" }
        return String(deviceId.prefix(8)) + "…"
    }
}

extension AgentCredentials: CustomStringConvertible, CustomDebugStringConvertible {
    var description: String {
        "AgentCredentials(deviceId: \(Self.maskedDeviceId(deviceId)), token: <redacted>)"
    }

    var debugDescription: String { description }
}
