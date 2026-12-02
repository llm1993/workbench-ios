import Foundation
import CryptoKit
import Security

struct TerminalScope: Hashable {
    let origin: URL
    let userID: Int64

    private struct Claims: Decodable { let uid: Int64; let sub: String; let sid: String }

    init?(_ account: Account) {
        // Account tokens are acquired via HTTPS with /me verification and restored from Keychain.
        // Read the immutable ID only to namespace local data; authorize cloud requests on the server.
        guard account.token.utf8.count <= 4096 else { return nil }
        let parts = account.token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[0].isEmpty, !parts[2].isEmpty,
              let data = TerminalWire.base64url(String(parts[1]), limit: 2048),
              let claims = try? JSONDecoder().decode(Claims.self, from: data),
              claims.uid > 0, claims.sub == account.username, !claims.sid.isEmpty,
              var components = URLComponents(url: account.base, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https", let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              components.path.isEmpty || components.path == "/", !account.username.isEmpty else { return nil }
        components.scheme = "https"
        components.host = host
        components.path = ""
        if components.port == 443 { components.port = nil }
        guard let origin = components.url else { return nil }
        self.origin = origin
        userID = claims.uid
    }

    var storageID: String { Data(SHA256.hash(data: Data((origin.absoluteString + "\0" + String(userID)).utf8))).hexString }
}

struct TerminalPairing: Codable, Equatable, Identifiable {
    let version: Int
    let id: String
    let key: String
    let fingerprint: String

    init(code: String) throws {
        let prefix = "wbterm2."
        let text = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 512, text.hasPrefix(prefix),
              let data = TerminalWire.base64url(String(text.dropFirst(prefix.count))),
              let pairing = try? JSONDecoder().decode(Self.self, from: data), pairing.isValid else {
            throw ClipError("配对码无效，请从 Windows 重新复制")
        }
        self = pairing
    }

    var isValid: Bool {
        version == 2 && TerminalWire.hex(id, bytes: 16) != nil &&
        TerminalWire.base64url(key)?.count == 32 && TerminalWire.hex(fingerprint, bytes: 32) != nil
    }
}

/// The signing seed and pairings never enter preferences or session/cursor state.
struct TerminalVault: Codable {
    static let limit = 16
    let seed: Data
    var pairings: [TerminalPairing] = []
    var selected: String? = nil

    var identity: Curve25519.Signing.PrivateKey {
        get throws { try Curve25519.Signing.PrivateKey(rawRepresentation: seed) }
    }

    static func load(_ scope: TerminalScope) throws -> Self? {
        var request = query(scope)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, data.count <= 8192,
              let value = try? JSONDecoder().decode(Self.self, from: data), (try? value.identity) != nil,
              value.pairings.count <= limit, value.pairings.allSatisfy(\.isValid),
              Set(value.pairings.map(\.id)).count == value.pairings.count else {
            throw ClipError("无法读取终端配对，请解锁手机后重试")
        }
        return value
    }

    func save(_ scope: TerminalScope) throws {
        let request = Self.query(scope)
        let values: [String: Any] = [kSecValueData as String: try JSONEncoder().encode(self),
                                     kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(request as CFDictionary, values as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(request.merging(values) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw ClipError("无法安全保存终端配对，请解锁手机后重试") }
    }

    private static func query(_ scope: TerminalScope) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.example.workbench.terminal.v2",
         kSecAttrAccount as String: scope.storageID]
    }
}

enum TerminalFailure: LocalizedError, Equatable {
    case invalidProtocol, hostIdentity, denied, approvalTimeout, noRoute, timedOut, replaced, closed

    var errorDescription: String? {
        switch self {
        case .invalidProtocol: return "终端协议异常，已关闭连接"
        case .hostIdentity: return "电脑身份验证失败，请核对 Windows 上的配对码"
        case .denied: return "Windows 未批准配对。请重新显示配对码，确认 iPhone 指纹后重试。"
        case .approvalTimeout: return "配对确认超时，请在 Windows 重新显示配对码后重试"
        case .noRoute: return "未找到已配对的电脑，请检查 Windows 终端与网络"
        case .timedOut: return "终端连接超时"
        case .replaced: return "另一端已接管会话，自动重连已停止"
        case .closed: return "终端连接已关闭"
        }
    }
}

enum TerminalWire {
    static let port = 47653
    static let maxInput = 16_384
    static let maxPlaintext = 16_400
    static let maxFrame = 16_417

    static func base64url(_ text: String, limit: Int = 512) -> Data? {
        guard !text.isEmpty, text.utf8.count <= limit, text.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }) else { return nil }
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let data = Data(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4)),
              data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") == text else { return nil }
        return data
    }

    static func hex(_ text: String, bytes: Int) -> Data? {
        let chars = Array(text.utf8)
        guard chars.count == 2 * bytes, chars.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return Data(stride(from: 0, to: chars.count, by: 2).map { offset in
            func digit(_ c: UInt8) -> UInt8 { c <= 57 ? c - 48 : c - 87 }
            return 16 * digit(chars[offset]) + digit(chars[offset + 1])
        })
    }

    static func counterBytes(_ counter: UInt64) -> Data {
        withUnsafeBytes(of: counter.bigEndian) { Data($0) }
    }

    static func fingerprint(_ key: Curve25519.Signing.PublicKey) -> String {
        Data(SHA256.hash(data: key.rawRepresentation).prefix(6)).hexString
    }

    static func control<T: Encodable>(_ value: T) throws -> Data {
        Data([0]) + (try JSONEncoder().encode(value))
    }

    static func decodeControl(_ plain: Data) throws -> TerminalControl {
        guard plain.first == 0,
              let control = try? JSONDecoder().decode(TerminalControl.self, from: Data(plain.dropFirst())) else {
            throw TerminalFailure.invalidProtocol
        }
        return control
    }

    static func paste(_ text: String, bracketed: Bool) -> [UInt8]? {
        let prefix: [UInt8] = bracketed ? Array("\u{1b}[200~".utf8) : []
        let suffix: [UInt8] = bracketed ? Array("\u{1b}[201~".utf8) : []
        guard !text.isEmpty, text.utf8.count <= maxInput - prefix.count - suffix.count else { return nil }
        return prefix + Array(text.utf8) + suffix
    }

    static func output(_ plain: Data) throws -> (UInt64, Data) {
        guard plain.first == 1, plain.count > 9 else { throw TerminalFailure.invalidProtocol }
        let sequence = plain.dropFirst().prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        return (sequence, Data(plain.dropFirst(9)))
    }
}

struct TerminalHandshake {
    let hello: Data
    private let ephemeral: Curve25519.KeyAgreement.PrivateKey
    private let hostID: Data
    private let hostKey: Curve25519.Signing.PublicKey

    init(pairing: TerminalPairing, device: Curve25519.Signing.PrivateKey,
         ephemeral: Curve25519.KeyAgreement.PrivateKey = .init()) throws {
        guard let hostID = TerminalWire.hex(pairing.id, bytes: 16), let publicKey = TerminalWire.base64url(pairing.key) else {
            throw TerminalFailure.hostIdentity
        }
        hostKey = try Curve25519.Signing.PublicKey(rawRepresentation: publicKey)
        self.hostID = hostID
        self.ephemeral = ephemeral
        let keys = device.publicKey.rawRepresentation + ephemeral.publicKey.rawRepresentation
        let signed = Data("WBTERM2 client".utf8) + hostID + keys
        hello = Data([1]) + keys + (try device.signature(for: signed))
    }

    func finish(_ hostHello: Data) throws -> TerminalCipher {
        guard hostHello.count == 97, hostHello.first == 2 else { throw TerminalFailure.invalidProtocol }
        let raw = Data(hostHello.dropFirst().prefix(32))
        let transcript = Data("WBTERM2 server".utf8) + hostID + hello + raw
        guard hostKey.isValidSignature(Data(hostHello.suffix(64)), for: transcript) else { throw TerminalFailure.hostIdentity }
        let ephemeralHost = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: raw)
        let secret = try ephemeral.sharedSecretFromKeyAgreement(with: ephemeralHost)
        let keys = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(SHA256.hash(data: transcript)),
            sharedInfo: Data("WBTERM2 keys".utf8), outputByteCount: 64)
        let data = keys.withUnsafeBytes { Data($0) }
        return TerminalCipher(sending: SymmetricKey(data: data.prefix(32)), receiving: SymmetricKey(data: data.suffix(32)))
    }
}

struct TerminalCipher {
    let sending: SymmetricKey
    let receiving: SymmetricKey
    private(set) var sendCounter: UInt64 = 0
    private(set) var receiveCounter: UInt64 = 0

    init(sending: SymmetricKey, receiving: SymmetricKey) {
        self.sending = sending
        self.receiving = receiving
    }

    private func nonce(_ value: UInt64) throws -> AES.GCM.Nonce {
        try AES.GCM.Nonce(data: Data(repeating: 0, count: 4) + TerminalWire.counterBytes(value))
    }

    // Only the link's single writer may seal a frame, then commit after a successful WebSocket send.
    func seal(_ plain: Data) throws -> Data {
        guard !plain.isEmpty, plain.count <= TerminalWire.maxPlaintext, sendCounter < UInt64.max else {
            throw TerminalFailure.invalidProtocol
        }
        let sealed = try AES.GCM.seal(plain, using: sending, nonce: nonce(sendCounter))
        return Data([3]) + sealed.ciphertext + sealed.tag
    }

    mutating func didSend() { sendCounter += 1 }

    mutating func open(_ frame: Data) throws -> Data {
        guard frame.first == 3, (18...TerminalWire.maxFrame).contains(frame.count), receiveCounter < UInt64.max else {
            throw TerminalFailure.invalidProtocol
        }
        let box = try AES.GCM.SealedBox(nonce: nonce(receiveCounter), ciphertext: frame.dropFirst().dropLast(16), tag: frame.suffix(16))
        guard let plain = try? AES.GCM.open(box, using: receiving) else { throw TerminalFailure.invalidProtocol }
        receiveCounter += 1
        return plain
    }
}

struct TerminalSize: Equatable {
    let rows: Int
    let cols: Int

    init(rows: Int, cols: Int) {
        self.rows = min(200, max(2, rows))
        self.cols = min(240, max(10, cols))
    }
}

struct TerminalRequest: Encodable {
    let type: String
    var rows: Int? = nil
    var cols: Int? = nil
    var cursor: UInt64? = nil
    var session: UUID? = nil
    var launch: UUID? = nil
}

struct TerminalControl: Decodable {
    let type: String
    let session: UUID?
    let cursor: UInt64?
    let replayThrough: UInt64?
    let truncated: Bool?
    let started: Bool?
}

struct TerminalLaunchAttempt {
    private(set) var pending: UUID?

    init(_ nonce: UUID?) { pending = nonce }

    /// Consume only when about to send attach. A send that throws may still reach Windows.
    mutating func takeForAttach() -> UUID? {
        defer { pending = nil }
        return pending
    }
}

struct TerminalReplayGate {
    let replayThrough: UInt64
    let freshLaunch: Bool

    init(ready: TerminalControl, requestedLaunch: Bool) throws {
        guard let through = ready.replayThrough else { throw TerminalFailure.invalidProtocol }
        if ready.started == true && !requestedLaunch { throw TerminalFailure.invalidProtocol }
        replayThrough = through
        freshLaunch = ready.started == true && ready.cursor == 0 && ready.truncated == false
    }

    func acceptsKeyboard(at cursor: UInt64) -> Bool { cursor >= replayThrough }
    func acceptsParserReply(at cursor: UInt64) -> Bool { freshLaunch || acceptsKeyboard(at: cursor) }
}
