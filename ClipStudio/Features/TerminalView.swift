import CryptoKit
import SwiftTerm
import SwiftUI
import UIKit

@MainActor
struct WorkbenchTerminalView: View {
    @EnvironmentObject private var store: ClipStore
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = WorkbenchTerminalModel()
    @State private var showDetails = false
    @State private var showPairing = false
    @State private var showForget = false
    @State private var pairingCode = ""
    @State private var pairingError: String?

    var body: some View {
        Group {
            if store.account == nil {
                ContentUnavailableView("先登录工作台", systemImage: "terminal",
                    description: Text("登录后即可添加 Windows 终端。已保存的配对只在同一账号和服务器下可见。"))
            } else if terminalScope == nil {
                ContentUnavailableView("请重新登录工作台", systemImage: "person.crop.circle.badge.exclamationmark",
                    description: Text("当前登录不含可识别的账号标识。请返回账户与设置，重新登录后再连接终端。"))
            } else {
                if model.selected != nil {
                    TerminalSurface(surface: model.surface)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityIdentifier("terminal-surface")
                        .overlay { if scenePhase != .active { SwiftUI.Color(uiColor: .systemBackground) } }
                } else {
                    ContentUnavailableView {
                        Label("添加 Windows 终端", systemImage: "terminal")
                    } description: {
                        Text("在 Windows 的「终端」设置中点击「显示配对码」，然后在这里粘贴。")
                    } actions: {
                        Button("粘贴配对码", action: openPairing).buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .navigationTitle("终端")
        .toolbar {
            ToolbarItem(placement: .principal) {
                if model.selected != nil {
                    Button { showDetails = true } label: {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(connectionColor)
                                .frame(width: 6, height: 6)
                            Text("终端").font(.headline)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("终端状态")
                    .accessibilityValue(model.status)
                    .accessibilityIdentifier("terminal-status")
                } else {
                    Text("终端").font(.headline)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if model.selected != nil && !model.running {
                    Button(action: model.primaryAction) {
                        Image(systemName: model.canLaunch ? "play.fill" : "arrow.clockwise")
                    }
                    .accessibilityLabel(model.canLaunch ? "打开终端" : "连接")
                    .accessibilityIdentifier("terminal-primary-action")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    if model.selected != nil {
                        Button("连接详情", systemImage: "info.circle") { showDetails = true }
                        if model.running {
                            Button("断开连接", systemImage: "stop.circle", action: model.disconnect)
                        }
                    }
                    Button("粘贴配对码", systemImage: "plus", action: openPairing)
                    if !model.pairings.isEmpty {
                        Picker("电脑", selection: Binding(get: { model.selected?.id ?? "" }, set: model.select)) {
                            ForEach(model.pairings) { pair in Text(deviceLabel(pair)).tag(pair.id) }
                        }
                    }
                    if model.selected != nil {
                        Button("移除此电脑", systemImage: "trash", role: .destructive) { showForget = true }
                    }
                } label: { Image(systemName: "ellipsis.circle").accessibilityLabel("终端设置") }
                .disabled(terminalScope == nil)
            }
        }
        .sheet(isPresented: $showDetails) {
            NavigationStack {
                Form {
                    Section("连接状态") { Text(model.status) }
                    if let pair = model.selected { LabeledContent("电脑", value: deviceLabel(pair)) }
                    if let fingerprint = model.deviceFingerprint {
                        LabeledContent("iPhone 指纹") { Text(fingerprint).monospaced().textSelection(.enabled) }
                    }
                }
                .navigationTitle("连接详情")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("完成") { showDetails = false } }
                }
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showPairing, onDismiss: { pairingCode = ""; pairingError = nil }) {
            NavigationStack {
                Form {
                    Section {
                        TextField("wbterm2.…", text: $pairingCode, axis: .vertical)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .font(.system(.body, design: .monospaced)).lineLimit(3...6)
                        if let pairingError { Text(pairingError).foregroundStyle(.red) }
                    } header: { Text("Windows 配对码") } footer: {
                        Text("在 Windows 点击「显示配对码」后，请在 5 分钟内粘贴并连接。首次配对时，对照两台设备上的 iPhone 指纹，只批准完全匹配的请求。")
                    }
                    if let fingerprint = model.deviceFingerprint { LabeledContent("iPhone 指纹", value: fingerprint) }
                }
                .navigationTitle("配对电脑").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("取消") { showPairing = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存并连接") {
                            do { try model.add(code: pairingCode); showPairing = false }
                            catch { pairingError = error.localizedDescription }
                        }.disabled(pairingCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .confirmationDialog("移除此电脑？", isPresented: $showForget) {
            Button("移除此电脑", role: .destructive, action: model.forget)
        } message: { Text("这只清除 iPhone 上的配对。若要撤销访问，请在 Windows 停止终端后使用「重置配对」；这会撤销所有受信任手机。") }
        .onChange(of: terminalScope, initial: true) { _, _ in
            showDetails = false
            showPairing = false
            model.configure(store: store)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            // The local network permission sheet briefly makes the app inactive.
            if phase == .background { model.suspend() }
            if phase == .active { model.resume() }
        }
        .onChange(of: model.awaitingApproval) { _, waiting in
            if waiting { showDetails = true }
        }
        .onChange(of: model.connected) { _, connected in
            if connected { showDetails = false }
        }
        .onDisappear { model.suspend() }
    }

    private var terminalScope: TerminalScope? { store.account.flatMap(TerminalScope.init) }
    private var connectionColor: SwiftUI.Color {
        if model.connected { return .green }
        return model.running ? .orange : .secondary
    }

    private func openPairing() {
        pairingCode = ""
        pairingError = nil
        showPairing = true
    }

    private func deviceLabel(_ pair: TerminalPairing) -> String { "电脑 · \(pair.id.prefix(8))" }
}

private struct TerminalSurface: UIViewRepresentable {
    let surface: SwiftTerm.TerminalView
    func makeUIView(context: Context) -> SwiftTerm.TerminalView { surface }
    func updateUIView(_ uiView: SwiftTerm.TerminalView, context: Context) {}
}

private final class WorkbenchTerminalSurface: SwiftTerm.TerminalView {
    var acceptsInput = false
    var pasteTooLarge: (() -> Void)?

    override var canBecomeFirstResponder: Bool { acceptsInput && super.canBecomeFirstResponder }
    override func isProcessTrusted(source: SwiftTerm.Terminal) -> Bool { false }

    override func paste(_ sender: Any?) {
        guard acceptsInput, let text = UIPasteboard.general.string, !text.isEmpty else { return }
        guard let bytes = TerminalWire.paste(text, bracketed: getTerminal().bracketedPasteMode) else {
            pasteTooLarge?()
            return
        }
        // Keep delimiters and content in one queue item; no empty or half paste on failure.
        send(data: bytes[...])
    }
}

@MainActor
private final class WorkbenchTerminalModel: ObservableObject, TerminalViewDelegate {
    @Published private var vault: TerminalVault?
    @Published private(set) var running = false
    @Published private(set) var connected = false
    @Published private(set) var canLaunch = false
    @Published private(set) var awaitingApproval = false
    @Published private(set) var status = "在 Windows 显示配对码后，将它粘贴到这里。"
    let surface: WorkbenchTerminalSurface

    private weak var store: ClipStore?
    private var scope: TerminalScope?
    private var tailByID: [String: String] = [:]
    private var connection: Task<Void, Never>?
    private var link: TerminalLink?
    private var generation = UUID()
    private var size = TerminalSize(rows: 24, cols: 42)
    private var session: UUID?
    private var cursor: UInt64 = 0
    private var inputReady = false {
        didSet {
            surface.acceptsInput = inputReady
            if !inputReady && oldValue { surface.resignFirstResponder() }
        }
    }
    private var allowingParserReply = false
    private var wantsConnection = true
    private var foreground = false
    private var filter = TerminalRenderFilter()

    init() {
        let options = TerminalOptions(scrollback: 700, enableSixelReported: false, kittyImageCacheLimitBytes: 1_048_576)
        surface = WorkbenchTerminalSurface(frame: .zero, font: .monospacedSystemFont(ofSize: 13, weight: .regular), options: options)
        surface.nativeBackgroundColor = UIColor(white: 0.065, alpha: 1)
        surface.nativeForegroundColor = UIColor(white: 0.93, alpha: 1)
        surface.linkReporting = .none
        surface.accessibilityLabel = "终端"
        surface.terminalDelegate = self
        surface.pasteTooLarge = { [weak self] in self?.status = "粘贴内容太大，未发送。请分段粘贴。" }
    }

    var pairings: [TerminalPairing] { vault?.pairings ?? [] }
    var selected: TerminalPairing? { pairings.first { $0.id == vault?.selected } }
    var deviceFingerprint: String? {
        guard let key = try? vault?.identity else { return nil }
        return TerminalWire.fingerprint(key.publicKey)
    }
    private var currentScope: TerminalScope? { store?.account.flatMap(TerminalScope.init) }

    func configure(store: ClipStore) {
        self.store = store
        if let scope, scope == currentScope { return }
        cancel()
        scope = currentScope
        tailByID.removeAll()
        vault = nil
        clearTerminal()
        canLaunch = false
        wantsConnection = true
        status = "在 Windows 显示配对码后，将它粘贴到这里。"
        guard let scope else { return }
        do {
            vault = try TerminalVault.load(scope)
            if selected != nil { status = "准备连接已配对的电脑"; start() }
        } catch { status = error.localizedDescription }
    }

    func add(code: String) throws {
        guard let scope, scope == currentScope else { throw ClipError("请先登录工作台") }
        let pair = try TerminalPairing(code: code)
        // Re-read rather than overwriting a vault that couldn't be read while locked.
        var next = try TerminalVault.load(scope) ?? TerminalVault(seed: Curve25519.Signing.PrivateKey().rawRepresentation)
        if let existing = next.pairings.first(where: { $0.id == pair.id }) {
            guard existing == pair else { throw ClipError("此电脑的身份已变更。请核对 Windows 配对码，移除旧配对后再添加。") }
        } else {
            guard next.pairings.count < TerminalVault.limit else { throw ClipError("配对数量已达上限，请先移除一台电脑") }
            next.pairings.append(pair)
        }
        next.selected = pair.id
        try next.save(scope)
        applySelection(next)
    }

    func select(_ id: String) {
        guard id != selected?.id, let scope, scope == currentScope, var next = vault,
              next.pairings.contains(where: { $0.id == id }) else { return }
        next.selected = id
        do { try next.save(scope); applySelection(next) }
        catch { status = error.localizedDescription }
    }

    func forget() {
        guard let id = selected?.id, let scope, scope == currentScope, var next = vault else { return }
        next.pairings.removeAll { $0.id == id }
        next.selected = nil
        do {
            try next.save(scope)
            tailByID.removeValue(forKey: id)
            applySelection(next)
        } catch { status = error.localizedDescription }
    }

    private func applySelection(_ next: TerminalVault) {
        let changing = selected?.id != next.selected
        cancel()
        if changing { clearTerminal(); canLaunch = false }
        vault = next
        wantsConnection = true
        status = selected == nil ? "已移除配对" : "准备连接已配对的电脑"
        start()
    }

    func suspend() {
        foreground = false
        if running { status = "终端连接已暂停" }
        cancel()
        surface.resignFirstResponder()
    }

    func resume() { foreground = true; start() }

    func disconnect() {
        wantsConnection = false
        cancel()
        surface.resignFirstResponder()
        status = "已断开，Windows 上的会话不受影响"
    }

    func primaryAction() {
        guard foreground, !running else { return }
        wantsConnection = true
        // Only the explicit open button can request a new remote shell. Opening
        // the page and reconnecting look for an existing session without spawning.
        start(launch: canLaunch ? UUID() : nil)
    }

    private func cancel() {
        generation = UUID()
        connection?.cancel()
        connection = nil
        link?.close()
        link = nil
        running = false
        connected = false
        awaitingApproval = false
        inputReady = false
    }

    private func start(launch: UUID? = nil) {
        guard wantsConnection, foreground, connection == nil, let scope, scope == currentScope,
              let pair = selected, let identity = try? vault?.identity else { return }
        let stamp = generation
        running = true
        connected = false
        canLaunch = false
        status = "正在查找电脑…"
        connection = Task { [weak self] in
            guard let self else { return }
            await self.run(pair: pair, identity: identity, scope: scope, stamp: stamp, launch: launch)
        }
    }

    private func run(pair: TerminalPairing, identity: Curve25519.Signing.PrivateKey, scope: TerminalScope,
                     stamp: UUID, launch: UUID?) async {
        defer {
            if generation == stamp {
                cancel()
                surface.resignFirstResponder()
            }
        }
        var retry = 0
        var launchAttempt = TerminalLaunchAttempt(launch)
        while isCurrent(stamp) {
            var reconnect = false
            var attachAttempted = false
            do {
                let active = try await TerminalLink.dial(pairing: pair, identity: identity, scope: scope,
                    cachedTail: tailByID[pair.id], rememberTail: { if isCurrent(stamp) { tailByID[pair.id] = $0 } },
                    cloud: {
                        guard isCurrent(stamp), let store else { throw CancellationError() }
                        try await store.renewWorkspaceSession()
                        try check(stamp)
                        guard let api = store.api else { throw CancellationError() }
                        return api
                    }, opening: { try check(stamp); self.link = $0 })
                try check(stamp)
                try await active.approve {
                    if isCurrent(stamp) {
                        status = "等待 Windows 批准。请核对两端的 iPhone 指纹。"
                        awaitingApproval = true
                    }
                }
                try check(stamp)
                awaitingApproval = false
                let attachedSize = size
                let launch = launchAttempt.takeForAttach()
                if launch != nil { clearTerminal() } // A lost ready reply must not leave an obsolete session ID.
                attachAttempted = true
                try await active.sendControl(TerminalRequest(type: "attach", rows: attachedSize.rows, cols: attachedSize.cols,
                    cursor: cursor, session: session, launch: launch))
                let response = try await active.receiveControl(timeout: .seconds(15))
                try check(stamp)
                switch response.type {
                case "ready":
                    let gate = try TerminalReplayGate(ready: response, requestedLaunch: launch != nil)
                    try acceptReady(response, replayThrough: gate.replayThrough)
                    let result = try await stream(active, gate: gate, attachedSize: attachedSize, stamp: stamp)
                    if result == "ended" {
                        status = "终端会话已结束"
                        canLaunch = true
                    } else { reconnect = true }
                case "missing":
                    session = nil; cursor = 0
                    status = "没有可恢复的会话。点右上角打开 PowerShell。"
                    canLaunch = true
                case "spawnFailed":
                    status = "Windows 无法启动或接管终端，请检查电脑端。"
                    canLaunch = true
                case "replayGap":
                    clearTerminal()
                    status = "旧的恢复位置已失效，请手动连接以重新读取当前会话。"
                case "replaced": throw TerminalFailure.replaced
                default: throw TerminalFailure.invalidProtocol
                }
            } catch {
                guard isCurrent(stamp) else { return }
                let failure = link?.writeError ?? error
                let code = link?.closeCode
                let category = failure as? TerminalFailure
                let canRetryAttach = attachAttempted || launchAttempt.pending != nil || session != nil || retry > 0
                if category == .replaced || code == 4001 { status = TerminalFailure.replaced.localizedDescription }
                else if let category, [.invalidProtocol, .hostIdentity, .denied, .approvalTimeout].contains(category) {
                    status = category.localizedDescription
                } else if let http = failure as? HTTPFailure {
                    reconnect = canRetryAttach && (http.status == 429 || (500...599).contains(http.status))
                    if !reconnect { status = http.localizedDescription }
                } else if canRetryAttach { reconnect = true }
                else { status = category?.localizedDescription ?? TerminalFailure.noRoute.localizedDescription }
            }
            guard isCurrent(stamp) else { return }
            connected = false
            awaitingApproval = false
            inputReady = false
            link?.close()
            link = nil
            guard reconnect, retry < 3 else {
                if reconnect { status = "连接已中断，请手动重新连接。" }
                if launchAttempt.pending != nil { canLaunch = true }
                wantsConnection = false
                return
            }
            retry += 1
            status = launchAttempt.pending == nil
                ? "连接中断，正在恢复会话（\(retry)/3）…"
                : "暂时无法连接，正在重试启动（\(retry)/3）…"
            do { try await Task.sleep(for: .seconds(retry)) } catch { return }
        }
    }

    private func isCurrent(_ stamp: UUID) -> Bool { generation == stamp && scope == currentScope && foreground && !Task.isCancelled }
    private func check(_ stamp: UUID) throws { if !isCurrent(stamp) { throw CancellationError() } }

    private func acceptReady(_ reply: TerminalControl, replayThrough: UInt64) throws {
        guard let next = reply.session, let nextCursor = reply.cursor,
              let truncated = reply.truncated, nextCursor <= replayThrough, nextCursor < UInt64.max,
              session == nil || session == next else { throw TerminalFailure.invalidProtocol }
        let expected = session == next ? cursor : 0
        guard truncated ? nextCursor > expected : nextCursor == expected else { throw TerminalFailure.invalidProtocol }
        if session != next || truncated { clearTerminal() }
        if truncated { surface.feed(text: "[部分较早的终端输出已超出恢复窗口]\r\n") }
        session = next
        cursor = nextCursor
    }

    private func stream(_ active: TerminalLink, gate: TerminalReplayGate, attachedSize: TerminalSize, stamp: UUID) async throws -> String {
        connected = true
        inputReady = gate.acceptsKeyboard(at: cursor)
        status = inputReady ? "已连接 · \(active.route.rawValue)" : "正在恢复终端输出…"
        if inputReady && size != attachedSize { sendResize() }
        while isCurrent(stamp) {
            let plain = try await active.receivePlain()
            try check(stamp)
            if plain.first == 1 {
                let (sequence, bytes) = try TerminalWire.output(plain)
                guard sequence == cursor, cursor < UInt64.max else { throw TerminalFailure.invalidProtocol }
                let bytesToDraw = filter.consume(bytes)
                if !bytesToDraw.isEmpty {
                    // SwiftTerm's parser replies synchronously from feed. Only permit
                    // them during replay if Windows confirms this attach spawned Claude.
                    allowingParserReply = gate.acceptsParserReply(at: cursor)
                    surface.feed(byteArray: bytesToDraw[...])
                    allowingParserReply = false
                }
                cursor += 1
                if !inputReady && gate.acceptsKeyboard(at: cursor) {
                    inputReady = true
                    if size != attachedSize { sendResize() }
                    status = "已连接 · \(active.route.rawValue)"
                }
            } else {
                let message = try TerminalWire.decodeControl(plain)
                switch message.type {
                case "ended", "replayGap": return message.type
                case "replaced": throw TerminalFailure.replaced
                default: throw TerminalFailure.invalidProtocol
                }
            }
        }
        throw CancellationError()
    }

    private func clearTerminal() {
        inputReady = false
        session = nil
        cursor = 0
        filter = TerminalRenderFilter()
        // CAN aborts any partially received escape sequence before RIS resets the screen.
        surface.feed(byteArray: [0x18, 0x1b, 0x63][...])
    }

    private func sendResize() {
        if let message = try? TerminalWire.control(TerminalRequest(type: "resize", rows: size.rows, cols: size.cols)) {
            enqueue(message)
        }
    }

    private func enqueue(_ bytes: Data) {
        guard scope == currentScope, foreground, let link else { return }
        if !link.enqueue(bytes) { link.close() } // Backpressure never resends keys after reconnect.
    }

    func sizeChanged(source: SwiftTerm.TerminalView, newCols: Int, newRows: Int) {
        let next = TerminalSize(rows: newRows, cols: newCols)
        guard size != next else { return }
        size = next
        if inputReady { sendResize() }
    }

    func send(source: SwiftTerm.TerminalView, data: ArraySlice<UInt8>) {
        guard inputReady || allowingParserReply, !data.isEmpty else { return }
        guard data.count <= TerminalWire.maxInput, String(bytes: data, encoding: .utf8) != nil else {
            status = "输入超过单次允许的大小或不是 UTF-8，未发送。"
            return
        }
        enqueue(Data([1]) + Data(data))
    }

    func setTerminalTitle(source: SwiftTerm.TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: SwiftTerm.TerminalView, directory: String?) {}
    func scrolled(source: SwiftTerm.TerminalView, position: Double) {}
    func requestOpenLink(source: SwiftTerm.TerminalView, link: String, params: [String: String]) {}
    func clipboardCopy(source: SwiftTerm.TerminalView, content: Data) {}
    func clipboardRead(source: SwiftTerm.TerminalView) -> Data? { nil }
    func bell(source: SwiftTerm.TerminalView) {}
    func rangeChanged(source: SwiftTerm.TerminalView, startY: Int, endY: Int) {}
}

/// ConPTY emits ESC-form controls. Keep text, CSI and ordinary ESC controls; discard OSC/DCS/APC
/// strings (clipboard, hyperlinks, inline images, etc.) without accumulating their payloads.
struct TerminalRenderFilter {
    private enum State { case text, escape, escapeIntermediate, csi, discard, discardEscape }
    private var state: State = .text
    private var sequence: [UInt8] = []
    private var continuations = 0

    mutating func consume(_ input: Data) -> [UInt8] {
        var output: [UInt8] = []
        output.reserveCapacity(input.count)
        for byte in input {
            switch state {
            case .text:
                if continuations > 0 && (0x80...0xbf).contains(byte) {
                    output.append(byte); continuations -= 1
                    continue
                }
                continuations = 0
                switch byte {
                case 0x1b: sequence = [byte]; state = .escape
                case 0x90, 0x98, 0x9d, 0x9e, 0x9f: state = .discard
                case 0x9b: sequence = [0x1b, 0x5b]; state = .csi
                case 0x80...0x9f: break
                default:
                    output.append(byte)
                    if (0xc2...0xdf).contains(byte) { continuations = 1 }
                    else if (0xe0...0xef).contains(byte) { continuations = 2 }
                    else if (0xf0...0xf4).contains(byte) { continuations = 3 }
                }
            case .escape, .escapeIntermediate, .csi:
                if byte == 0x1b { sequence = [byte]; state = .escape; continue }
                if byte == 0x18 || byte == 0x1a { sequence.removeAll(); state = .text; continue }
                if state == .escape && [0x50, 0x58, 0x5d, 0x5e, 0x5f].contains(byte) {
                    sequence.removeAll(); state = .discard; continue
                }
                if state == .escape && byte == 0x5b { sequence.append(byte); state = .csi; continue }
                if (state == .csi ? (0x20...0x3f).contains(byte) : (0x20...0x2f).contains(byte)) {
                    if sequence.count < 128 { sequence.append(byte) }
                    else { sequence.removeAll(); state = .text }
                    if state == .escape { state = .escapeIntermediate }
                    continue
                }
                if (state == .csi ? (0x40...0x7e).contains(byte) : (0x30...0x7e).contains(byte)) {
                    output.append(contentsOf: sequence); output.append(byte)
                }
                sequence.removeAll(); state = .text
            case .discard:
                if byte == 0x1b { state = .discardEscape }
                else if [0x07, 0x18, 0x1a].contains(byte) { state = .text }
            case .discardEscape:
                if byte == 0x5c || [0x07, 0x18, 0x1a].contains(byte) { state = .text }
                else { state = byte == 0x1b ? .discardEscape : .discard }
            }
        }
        return output
    }
}
