import CryptoKit
import Foundation
import XCTest
@testable import ClipStudio

final class TerminalProtocolTests: XCTestCase {
    // Produced independently with Python cryptography: host id 00..0f, Ed25519 seeds 00..1f
    // and 20..3f, X25519 private inputs 40..5f and 60..7f.
    private let code = "wbterm2.eyJ2ZXJzaW9uIjoyLCJpZCI6IjAwMDEwMjAzMDQwNTA2MDcwODA5MGEwYjBjMGQwZTBmIiwia2V5IjoiS2F5NjRVRzh5dkN5TGhxVTAwMEx4elllVW0wTF9oTElsNVM4a3lLV2JkYyIsImZpbmdlcnByaW50IjoiYWJhYmFiYWJhYmFiYWJhYmFiYWJhYmFiYWJhYmFiYWJhYmFiYWJhYmFiYWJhYmFiYWJhYmFiYWJhYmFiYWJhYiJ9"

    func testDeterministicHandshakeAndBidirectionalCounters() throws {
        let pair = try TerminalPairing(code: code)
        let device = try Curve25519.Signing.PrivateKey(rawRepresentation: Data((0..<32).map(UInt8.init)))
        let ephemeral = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: Data((64..<96).map(UInt8.init)))
        let hello = try TerminalHandshake(pairing: pair, device: device, ephemeral: ephemeral)
        XCTAssertEqual(TerminalWire.fingerprint(device.publicKey), "56475aa75463")
        XCTAssertEqual(hello.hello.hexString,
            "0103a107bff3ce10be1d70dd18e74bc09967e4d6309ba50d5f1ddc8664125531b879a631eede1bf9c98f12032cdeadd0e7a079398fc786b88cc846ec89af85a51ae3b903c042311f8f096d8320ec1131aca8470af4a6d378fffe9ae9668cb3605712e8742f5c5f714d1bf03bbc39f1bc4afc7af8b7c6c90e2baecc77802cbf2d0b")
        let host = try XCTUnwrap(TerminalWire.hex(
            "02675dd574ed7789310b3d2e7681f3790b466c773b1521fecf36577958371ea52fe2ad70b0b96c924c49b2e8a9f7037e0db6d1d55893caa3256b3de8e3d49e55d091869d433f79947823d288540ca989dfe8867c491943d4bc6876ef666536e903", bytes: 97))
        var tampered = host
        tampered[20] ^= 1
        XCTAssertThrowsError(try hello.finish(tampered))
        var cipher = try hello.finish(host)
        let proof = try TerminalWire.control(TerminalRequest(type: "prove"))
        XCTAssertEqual(try cipher.seal(proof).hexString, "0387d32eb6d7191c26b3b0214d679c2f0e613f17c72304ebbb555e7f092e5e1d29c4")
        cipher.didSend()
        XCTAssertEqual(try cipher.seal(proof).hexString, "0304f7a40bf417a61fada9e98622cb66aa24f469a4f2fdf48d36ea794c30686423d6")
        let zero = try XCTUnwrap(TerminalWire.hex("03b476161b0759dfbc47a2b49ee731f5e314d8ebe15ec45f157e557b41064ef4db3532", bytes: 35))
        let one = try XCTUnwrap(TerminalWire.hex("03c5d298bc0b477a34b5adca8b1556a7a9f2ce2285d20f62f2cf5762f47ce866939c28", bytes: 35))
        XCTAssertThrowsError(try cipher.open(one))
        XCTAssertEqual(cipher.receiveCounter, 0)
        XCTAssertEqual(try TerminalWire.decodeControl(cipher.open(zero)).type, "paired")
        XCTAssertThrowsError(try cipher.open(zero))
        XCTAssertEqual(try TerminalWire.decodeControl(cipher.open(one)).type, "paired")
        XCTAssertEqual(cipher.receiveCounter, 2)
    }

    func testPairingAndAddressPolicy() throws {
        let pair = try TerminalPairing(code: " \n" + code + "\n")
        XCTAssertEqual(pair.id, "000102030405060708090a0b0c0d0e0f")
        XCTAssertThrowsError(try TerminalPairing(code: code + "="))
        XCTAssertThrowsError(try TerminalPairing(code: code.replacingOccurrences(of: "wbterm2.", with: "wbterm1.")))
        XCTAssertNil(TerminalWire.base64url("YR")) // non-canonical encoding for the byte 'a'
        XCTAssertNil(TerminalWire.hex("AB", bytes: 1))
        XCTAssertTrue(TerminalAddress.lan("192.168.0.1"))
        XCTAssertTrue(TerminalAddress.lan("172.31.9.1"))
        XCTAssertFalse(TerminalAddress.lan("172.32.0.1"))
        XCTAssertFalse(TerminalAddress.lan("100.65.0.1"))
        XCTAssertTrue(TerminalAddress.tail("100.64.0.1"))
        XCTAssertTrue(TerminalAddress.tail("100.127.255.254"))
        for invalid in ["100.063.0.1", "100.128.0.1", "100.65.0.1:443", "https://100.70.0.1", "::ffff:100.70.0.1", "1.1.1.1"] {
            XCTAssertFalse(TerminalAddress.tail(invalid), invalid)
            XCTAssertNil(TerminalAddress.direct(invalid), invalid)
        }
        XCTAssertEqual(TerminalAddress.direct("100.65.5.5")?.absoluteString, "wss://100.65.5.5:47653/terminal/v2")
    }

    func testOriginScopingAndAttachEncoding() throws {
        func account(_ base: String, name: String = "phone", uid: String = "42", sid: String = "first") throws -> Account {
            let payload = Data("{\"uid\":\(uid),\"sub\":\"phone\",\"sid\":\"\(sid)\"}".utf8).base64EncodedString()
                .replacingOccurrences(of: "=", with: "")
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            return Account(base: try XCTUnwrap(URL(string: base)), token: "header.\(payload).signature", username: name, expires: "",
                           keyInfo: KeyInfo(configured: false), key: Data())
        }
        let a = try XCTUnwrap(TerminalScope(account("https://example.com")))
        XCTAssertEqual(a, try TerminalScope(account("https://EXAMPLE.COM:443/", sid: "renewed")))
        XCTAssertNotEqual(a, try TerminalScope(account("https://example.com:444")))
        XCTAssertNotEqual(a, try TerminalScope(account("https://example.com", uid: "43")))
        XCTAssertNil(try TerminalScope(account("https://example.com", name: "other")))
        XCTAssertNil(try TerminalScope(account("https://example.com", uid: "true")))
        XCTAssertNil(try TerminalScope(account("https://example.com", uid: "null")))
        XCTAssertNil(try TerminalScope(account("http://example.com")))
        let id = try TerminalPairing(code: code).id
        XCTAssertEqual(TerminalAddress.relay(a, id: id)?.absoluteString, "wss://example.com/api/terminal/connect?host=" + id)
        let data = try TerminalWire.control(TerminalRequest(type: "attach", rows: 24, cols: 42, cursor: 0))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(data.dropFirst())) as? [String: Any])
        XCTAssertEqual(payload["cursor"] as? Int, 0)
        XCTAssertNil(payload["launch"])
        XCTAssertNil(payload["session"])
        let (sequence, bytes) = try TerminalWire.output(Data([1]) + TerminalWire.counterBytes(0x102030405060708) + Data([0xe7, 0x95]))
        XCTAssertEqual(sequence, 0x102030405060708)
        XCTAssertEqual(bytes, Data([0xe7, 0x95]))
    }

    func testLaunchNonceIsConsumedOnlyAtFirstAttach() {
        let nonce = UUID()
        var launch = TerminalLaunchAttempt(nonce)
        // Dial/approval can fail before attach; observing pending doesn't consume it.
        for _ in 0..<3 { XCTAssertEqual(launch.pending, nonce) }
        XCTAssertEqual(launch.takeForAttach(), nonce)
        XCTAssertNil(launch.pending)
        // Sending attach or receiving ready can fail after Windows already started Claude.
        XCTAssertNil(launch.takeForAttach())
    }

    func testStartupRepliesAreAllowedOnlyForConfirmedNewUntruncatedSession() throws {
        func ready(_ started: String, cursor: Int = 0, truncated: Bool = false) throws -> TerminalControl {
            let json = "{\"type\":\"ready\",\"cursor\":\(cursor),\"replayThrough\":4,\"truncated\":\(truncated)\(started)}"
            return try TerminalWire.decodeControl(Data([0]) + Data(json.utf8))
        }
        let fresh = try ready(",\"started\":true")
        XCTAssertThrowsError(try TerminalReplayGate(ready: fresh, requestedLaunch: false))
        let new = try TerminalReplayGate(ready: fresh, requestedLaunch: true)
        XCTAssertTrue(new.acceptsParserReply(at: 0))
        XCTAssertFalse(new.acceptsKeyboard(at: 0))
        XCTAssertTrue(new.acceptsKeyboard(at: 4))
        for response in [try ready(""), try ready(",\"started\":false"),
                         try ready(",\"started\":true", cursor: 1, truncated: true)] {
            let replay = try TerminalReplayGate(ready: response, requestedLaunch: true)
            XCTAssertFalse(replay.acceptsParserReply(at: 3))
            XCTAssertTrue(replay.acceptsParserReply(at: 4))
        }
    }

    func testPasteFitsInOneInputFrameIncludingBrackets() throws {
        let brackets = 12
        let text = String(repeating: "x", count: TerminalWire.maxInput - brackets - 3) + "界"
        let paste = try XCTUnwrap(TerminalWire.paste(text, bracketed: true))
        XCTAssertEqual(paste.count, TerminalWire.maxInput)
        XCTAssertEqual(String(bytes: paste, encoding: .utf8), "\u{1b}[200~" + text + "\u{1b}[201~")
        XCTAssertNil(TerminalWire.paste(text + "x", bracketed: true))
        XCTAssertNotNil(TerminalWire.paste(text + "x", bracketed: false))
        XCTAssertNil(TerminalWire.paste("", bracketed: true))
    }

    func testOutputFilteringAcrossFrames() {
        var filter = TerminalRenderFilter()
        XCTAssertEqual(filter.consume(Data([0xe7])), [0xe7])
        XCTAssertEqual(filter.consume(Data([0x95, 0x8c, 0x1b, 0x5b, 0x33])), [0x95, 0x8c])
        XCTAssertEqual(filter.consume(Data("1mred\u{1b}]52;".utf8)), Array("\u{1b}[31mred".utf8))
        XCTAssertTrue(filter.consume(Data(repeating: 65, count: 16_000)).isEmpty)
        XCTAssertTrue(filter.consume(Data([0x1b])).isEmpty)
        XCTAssertEqual(filter.consume(Data("\\after\u{1b}Pqbad\u{1b}\\ok".utf8)), Array("afterok".utf8))
    }
}
