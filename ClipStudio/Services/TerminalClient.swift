import CryptoKit
import Darwin
import Foundation
import Security
import UIKit

@MainActor
final class TerminalDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let id: String
    private var browser: NetServiceBrowser?
    private var services: [String: NetService] = [:]
    private var candidates: [String] = []

    init(id: String) { self.id = id }

    func collect() async throws -> [String] {
        let browser = NetServiceBrowser()
        browser.delegate = self
        self.browser = browser
        browser.searchForServices(ofType: "_wbterminal._tcp.", inDomain: "local.")
        defer {
            browser.delegate = nil
            browser.stop()
            self.browser = nil
            for service in services.values { service.delegate = nil; service.stop() }
            services.removeAll()
        }
        // The first browse can trigger the system permission prompt. Give Bonjour
        // a full active window after it closes, but still bound route selection.
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(30))
        var activeRemaining = Duration.milliseconds(1500)
        while clock.now < deadline {
            let active = UIApplication.shared.applicationState == .active
            let before = clock.now
            try await Task.sleep(for: .milliseconds(100))
            if active && UIApplication.shared.applicationState == .active {
                activeRemaining -= before.duration(to: clock.now)
                if activeRemaining <= .zero { break }
            } else {
                activeRemaining = .milliseconds(1500)
            }
        }
        return candidates
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard browser === self.browser, services.count < 24, services[service.name] == nil else { return }
        services[service.name] = service
        service.delegate = self
        service.resolve(withTimeout: 1.4)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        guard browser === self.browser, let removed = services.removeValue(forKey: service.name) else { return }
        removed.delegate = nil
        removed.stop()
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard services[sender.name] === sender, sender.port == TerminalWire.port,
              let txt = sender.txtRecordData(), txt.count <= 1024,
              NetService.dictionary(fromTXTRecord: txt)["id"] == Data(id.utf8) else { return }
        // Discovery is only an address hint; both TLS and the encrypted handshake authenticate the host.
        for address in (sender.addresses ?? []).prefix(16) where candidates.count < 3 {
            var ipv4 = sockaddr_in()
            guard address.count == MemoryLayout<sockaddr_in>.size else { continue }
            _ = withUnsafeMutableBytes(of: &ipv4) { address.copyBytes(to: $0) }
            guard Int32(ipv4.sin_family) == AF_INET, Int(UInt16(bigEndian: ipv4.sin_port)) == TerminalWire.port else { continue }
            let bytes = withUnsafeBytes(of: ipv4.sin_addr) { Array($0) }
            let text = bytes.map(String.init).joined(separator: ".")
            if TerminalAddress.lan(text), !candidates.contains(text) { candidates.append(text) }
        }
    }
}

enum TerminalAddress {
    static func ipv4(_ text: String) -> [UInt8]? {
        guard text.utf8.count <= 15 else { return nil }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        let bytes = parts.compactMap { part -> UInt8? in
            guard (1...3).contains(part.count), part.utf8.allSatisfy({ (48...57).contains($0) }),
                  let value = UInt8(part), String(value) == part else { return nil }
            return value
        }
        guard bytes.count == 4, bytes[0] > 0, bytes[0] != 127, bytes[0] < 224 else { return nil }
        return bytes
    }

    static func lan(_ text: String) -> Bool {
        guard let bytes = ipv4(text) else { return false }
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
            (bytes[0] == 192 && bytes[1] == 168)
    }

    static func tail(_ text: String) -> Bool {
        guard let bytes = ipv4(text) else { return false }
        return bytes[0] == 100 && (64...127).contains(bytes[1])
    }

    static func direct(_ ip: String) -> URL? {
        guard lan(ip) || tail(ip) else { return nil }
        return URL(string: "wss://\(ip):\(TerminalWire.port)/terminal/v2")
    }

    static func relay(_ scope: TerminalScope, id: String) -> URL? {
        guard TerminalWire.hex(id, bytes: 16) != nil,
              var url = URLComponents(url: scope.origin, resolvingAgainstBaseURL: false) else { return nil }
        url.scheme = "wss"
        url.path = "/api/terminal/connect"
        url.queryItems = [URLQueryItem(name: "host", value: id)]
        return url.url
    }
}

struct TerminalDirectory: Decodable {
    struct Host: Decodable { let id: String; let tail: String? }
    let hosts: [Host]
}

/// URLSession does not expose an async upgrade operation. Bridge that callback explicitly so
/// a direct socket cannot send the phone hello until its TLS pin has actually been checked.
private final class TerminalSocketTrust: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let host: String
    private let port: Int
    private let pin: String?
    private let lock = NSLock()
    private var pinVerified = false
    private var pinRejected = false
    private var opened: Result<Void, Error>?
    private var waiter: CheckedContinuation<Void, Error>?

    init(url: URL, pin: String?) {
        host = url.host ?? ""
        port = url.port ?? 443
        self.pin = pin
    }

    func waitForUpgrade() async throws {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let opened { lock.unlock(); continuation.resume(with: opened) }
            else { waiter = continuation; lock.unlock() }
        }
    }

    private func resolve(_ result: Result<Void, Error>) {
        lock.lock()
        guard opened == nil else { lock.unlock(); return }
        opened = result
        let waiter = self.waiter
        self.waiter = nil
        lock.unlock()
        waiter?.resume(with: result)
    }

    func cancelUpgrade() { resolve(.failure(CancellationError())) }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              space.host.lowercased() == host.lowercased(), space.port == port else {
            completionHandler(.cancelAuthenticationChallenge, nil); return
        }
        guard let pin else { completionHandler(.performDefaultHandling, nil); return }
        guard let trust = space.serverTrust, let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first, Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data)).hexString == pin else {
            lock.lock(); pinRejected = true; lock.unlock()
            completionHandler(.cancelAuthenticationChallenge, nil); return
        }
        lock.lock(); pinVerified = true; lock.unlock()
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        urlSession(session, didReceive: challenge, completionHandler: completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol negotiatedProtocol: String?) {
        lock.lock(); let trusted = pin == nil || pinVerified; lock.unlock()
        if trusted { resolve(.success(Void())) }
        else { resolve(.failure(TerminalFailure.hostIdentity)) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); let rejected = pinRejected; lock.unlock()
        resolve(.failure(rejected ? TerminalFailure.hostIdentity : (error ?? TerminalFailure.closed)))
    }
}

@MainActor
final class TerminalLink {
    enum Route: String {
        case lan = "局域网", tail = "Tailscale 直连", relay = "工作台中转"
    }

    let route: Route
    private let trust: TerminalSocketTrust
    private let session: URLSession
    private let socket: URLSessionWebSocketTask
    private var cipher: TerminalCipher?
    private var isClosed = false
    private var pending: [Data] = []
    private var pendingBytes = 0
    private var writer: Task<Void, Never>?
    private(set) var writeError: Error?
    var closeCode: Int { socket.closeCode.rawValue }

    private init(direct url: URL, pin: String, route: Route) {
        self.route = route
        let (trust, session, socket) = Self.make(url: url, pin: pin, token: nil)
        self.trust = trust; self.session = session; self.socket = socket
    }

    private init(relay url: URL, token: String) {
        route = .relay
        let (trust, session, socket) = Self.make(url: url, pin: nil, token: token)
        self.trust = trust; self.session = session; self.socket = socket
    }

    private static func make(url: URL, pin: String?, token: String?) -> (TerminalSocketTrust, URLSession, URLSessionWebSocketTask) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.tlsMinimumSupportedProtocolVersion = .TLSv12
        config.timeoutIntervalForResource = 24 * 60 * 60
        if pin != nil { config.connectionProxyDictionary = [:] }
        let trust = TerminalSocketTrust(url: url, pin: pin)
        let session = URLSession(configuration: config, delegate: trust, delegateQueue: nil)
        var request = URLRequest(url: url)
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        let socket = session.webSocketTask(with: request)
        socket.maximumMessageSize = TerminalWire.maxFrame
        return (trust, session, socket)
    }

    /// Try addresses only before a host authenticates. Once authenticated, pairing or attach errors
    /// must never start another prompt or replay a launch through a different route.
    static func dial(pairing: TerminalPairing, identity: Curve25519.Signing.PrivateKey, scope: TerminalScope,
                     cachedTail: String?, rememberTail: (String) -> Void,
                     cloud: () async throws -> ClipAPI, opening: (TerminalLink) throws -> Void) async throws -> TerminalLink {
        var candidateError: Error = TerminalFailure.noRoute
        func tryLink(_ link: TerminalLink, seconds: Duration) async throws -> Bool {
            do {
                try Task.checkCancellation()
                try opening(link)
                try await link.secure(pairing: pairing, identity: identity, timeout: seconds)
                return true
            } catch {
                link.close()
                try Task.checkCancellation()
                if error is CancellationError { throw error }
                if (error as? TerminalFailure) == .hostIdentity || (candidateError as? TerminalFailure) == .noRoute {
                    candidateError = error
                }
                return false
            }
        }

        let ips = try await TerminalDiscovery(id: pairing.id).collect()
        for ip in ips {
            if let url = TerminalAddress.direct(ip) {
                let link = TerminalLink(direct: url, pin: pairing.fingerprint, route: .lan)
                if try await tryLink(link, seconds: .seconds(3)) { return link }
            }
        }
        func tryTail(_ tail: String?) async throws -> TerminalLink? {
            guard let tail, TerminalAddress.tail(tail), !ips.contains(tail), let url = TerminalAddress.direct(tail) else { return nil }
            let link = TerminalLink(direct: url, pin: pairing.fingerprint, route: .tail)
            guard try await tryLink(link, seconds: .seconds(4)) else { return nil }
            rememberTail(tail)
            return link
        }
        let api: ClipAPI
        let host: TerminalDirectory.Host
        do {
            api = try await cloud()
            guard !api.token.isEmpty else { throw TerminalFailure.noRoute }
            let data = try await api.bytes("/api/terminal/hosts", timeout: 6)
            guard data.count <= 65_536, let record = try JSONDecoder().decode(TerminalDirectory.self, from: data).hosts.first(where: { $0.id == pairing.id }) else {
                throw TerminalFailure.noRoute
            }
            host = record
        } catch {
            try Task.checkCancellation()
            // Do not fall back to a cached address on an explicit server rejection or absent host.
            if let urlError = error as? URLError, [.timedOut, .notConnectedToInternet, .networkConnectionLost,
                .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed].contains(urlError.code),
               let link = try await tryTail(cachedTail) { return link }
            if (candidateError as? TerminalFailure) == .hostIdentity { throw candidateError }
            if error is HTTPFailure { throw error }
            throw TerminalFailure.noRoute
        }
        if let link = try await tryTail(host.tail) { return link }
        if let url = TerminalAddress.relay(scope, id: pairing.id) {
            let link = TerminalLink(relay: url, token: api.token)
            if try await tryLink(link, seconds: .seconds(8)) { return link }
        }
        throw candidateError
    }

    private func secure(pairing: TerminalPairing, identity: Curve25519.Signing.PrivateKey, timeout: Duration) async throws {
        try await deadline(timeout) {
            let handshake = try TerminalHandshake(pairing: pairing, device: identity)
            socket.resume()
            try await trust.waitForUpgrade()
            try Task.checkCancellation()
            try await socket.send(.data(handshake.hello))
            cipher = try handshake.finish(await receiveBinary())
        }
    }

    func approve(waiting: () -> Void) async throws {
        try await sendControl(TerminalRequest(type: "prove"))
        let first = try await receiveControl(timeout: .seconds(8))
        if first.type == "paired" { return }
        if first.type == "pairDenied" { throw TerminalFailure.denied }
        guard first.type == "pairRequired" else { throw TerminalFailure.invalidProtocol }
        waiting()
        let reply: TerminalControl
        do { reply = try await receiveControl(timeout: .seconds(100)) }
        catch {
            if (error as? TerminalFailure) == .timedOut { throw TerminalFailure.approvalTimeout }
            throw error
        }
        if reply.type == "pairDenied" { throw TerminalFailure.denied }
        guard reply.type == "paired" else { throw TerminalFailure.invalidProtocol }
    }

    func sendControl(_ value: TerminalRequest) async throws {
        try await sendPlain(TerminalWire.control(value))
    }

    func receiveControl(timeout: Duration) async throws -> TerminalControl {
        try await deadline(timeout) { try TerminalWire.decodeControl(await receivePlain()) }
    }

    func receivePlain() async throws -> Data {
        let frame = try await receiveBinary()
        guard cipher != nil else { throw TerminalFailure.invalidProtocol }
        return try cipher!.open(frame)
    }

    private func receiveBinary() async throws -> Data {
        guard !isClosed else { throw TerminalFailure.closed }
        let message = try await socket.receive()
        try Task.checkCancellation()
        guard !isClosed else { throw TerminalFailure.closed }
        guard case let .data(data) = message, data.count <= TerminalWire.maxFrame else { throw TerminalFailure.invalidProtocol }
        return data
    }

    func enqueue(_ plain: Data) -> Bool {
        guard !isClosed, pending.count < 32, pendingBytes + plain.count <= 65_536 else { return false }
        pending.append(plain)
        pendingBytes += plain.count
        if writer == nil { writer = Task { [weak self] in await self?.flush() } }
        return true
    }

    private func flush() async {
        defer { writer = nil }
        do {
            while !pending.isEmpty {
                let plain = pending.removeFirst()
                pendingBytes -= plain.count
                try await sendPlain(plain)
            }
        } catch {
            // Never retry an uncertain send or move unsent input to another socket.
            writeError = error
            close()
        }
    }

    private func sendPlain(_ plain: Data) async throws {
        guard !isClosed, let frame = try cipher?.seal(plain) else { throw TerminalFailure.closed }
        try await deadline(.seconds(8)) { try await socket.send(.data(frame)) }
        guard !isClosed else { throw TerminalFailure.closed }
        cipher?.didSend()
    }

    private func deadline<T>(_ duration: Duration, operation: () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        var timedOut = false
        let timer = Task {
            do { try await Task.sleep(for: duration) } catch { return }
            timedOut = true
            close()
        }
        defer { timer.cancel() }
        do { return try await operation() }
        catch { if timedOut { throw TerminalFailure.timedOut }; throw error }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        trust.cancelUpgrade()
        pending.removeAll()
        pendingBytes = 0
        cipher = nil
        writer?.cancel()
        socket.cancel(with: .goingAway, reason: nil)
        session.invalidateAndCancel()
    }
}
