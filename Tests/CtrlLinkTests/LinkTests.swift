import CtrlCore
import Foundation
import Network
import Testing

@testable import CtrlLink

/// A core's end of the link on a free port of this Mac, recording what reaches it.
@MainActor
private final class Core {
    let vault: InMemoryLinkVault
    let server: LinkServer
    var received: [ClientMessage] = []
    var undelivered: [[HostMessage]] = []
    var connects = 0
    var send: (HostMessage) -> Void = { _ in }

    init(vault: InMemoryLinkVault = InMemoryLinkVault(), port: UInt16 = 0, timing: LinkTiming = .test) async throws {
        self.vault = vault
        server = LinkServer(name: "Test core", vault: vault, timing: timing)
        server.onConnect = { [weak self] in
            self?.connects += 1
            self?.send = $0
        }
        server.onMessage = { [weak self] in self?.received.append($0) }
        server.onDisconnect = { [weak self] in self?.undelivered.append($0) }
        server.start(port: port)
        await eventually("the core to listen") { self.port != nil }
    }

    var port: UInt16? { if case .listening(let port) = server.state { port } else { nil } }
    var address: LinkAddress { LinkAddress(host: "127.0.0.1", port: port ?? 1) }

    func pair(_ name: String = "Test client") async throws -> PairedCore {
        server.startPairing()
        return try await LinkClient.pair(
            with: address, code: try #require(server.pairing?.code), clientName: name, timing: .test
        )
    }
}

@MainActor
private final class Client {
    let link: LinkClient
    var received: [HostMessage] = []
    var states: [LinkClient.State] = []
    var unconfirmed: [ClientMessage] = []

    init(_ core: PairedCore, timing: LinkTiming = .test) {
        link = LinkClient(core: core, timing: timing)
        link.onMessage = { [weak self] in self?.received.append($0) }
        link.onState = { [weak self] in self?.states.append($0) }
        link.onUnconfirmed = { [weak self] in self?.unconfirmed += $0 }
        link.start()
    }

    func connected() async { await eventually("the client to connect") { self.link.state == .connected } }
}

private extension LinkTiming {
    static let test = LinkTiming(greetingSeconds: 3, pingSeconds: 0.1, unansweredPings: 4, retrySeconds: [0.05])
}

/// Passes bytes between a client and a core, and can go quiet the way a dropped Wi-Fi connection does.
@MainActor
private final class Relay {
    var quiet = false
    private let listener: NWListener
    private var open: [NWConnection] = []

    init(to port: UInt16) async throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [weak self] inbound in
            MainActor.assumeIsolated {
                guard let self else { return }
                let outbound = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
                for connection in [inbound, outbound] { connection.start(queue: .main) }
                self.open += [inbound, outbound]
                self.pass(from: inbound, to: outbound)
                self.pass(from: outbound, to: inbound)
            }
        }
        listener.start(queue: .main)
        await eventually("the relay to listen") { (self.listener.port?.rawValue ?? 0) != 0 }
    }

    var port: UInt16 { listener.port!.rawValue }

    private func pass(from: NWConnection, to: NWConnection) {
        from.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, ended, error in
            MainActor.assumeIsolated {
                guard let self else { return }
                if let data, !self.quiet { to.send(content: data, completion: .idempotent) }
                guard !ended, error == nil else { return self.quiet ? () : to.cancel() }
                self.pass(from: from, to: to)
            }
        }
    }

    func stop() {
        listener.cancel()
        open.forEach { $0.cancel() }
    }
}

@MainActor
private func eventually(
    _ what: String, seconds: Double = 5, sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool
) async {
    let limit = ContinuousClock.now + .seconds(seconds)
    while ContinuousClock.now < limit {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    Issue.record("Timed out waiting for \(what)", sourceLocation: sourceLocation)
}

private func answer(_ text: String) -> HostMessage {
    .turnEnded(.answered(Answer(id: UUID(), prompt: "?", printText: text, speakText: "", fullText: text, speech: nil)))
}

@Suite("Pairing a client with a core")
@MainActor
struct PairingTests {
    @Test("The right code pairs, and the client can then connect")
    func pairs() async throws {
        let core = try await Core()
        let paired = try await core.pair("Kitchen Mac")
        #expect(paired.name == "Test core")
        #expect(core.server.pairedClients.map(\.name) == ["Kitchen Mac"])
        #expect(core.server.pairing == nil, "a code works once")
        #expect(core.connects == 0, "pairing alone does not connect")

        let client = Client(paired)
        await client.connected()
        #expect(core.server.connectedClient?.name == "Kitchen Mac")
    }

    @Test("A wrong code is refused, and five wrong tries use the code up")
    func wrongCode() async throws {
        let core = try await Core()
        core.server.startPairing()
        let right = try #require(core.server.pairing?.code)
        let wrong = try #require(PairingCode(right.text == "0000-0000" ? "1111-1111" : "0000-0000"))
        for _ in 0..<5 {
            await #expect(throws: LinkProblem.wrongCode) {
                try await LinkClient.pair(with: core.address, code: wrong, clientName: "x", timing: .test)
            }
        }
        await #expect(throws: LinkProblem.notPairing) {
            try await LinkClient.pair(with: core.address, code: right, clientName: "x", timing: .test)
        }
        #expect(core.server.pairedClients.isEmpty)
    }

    @Test("Nobody can pair while no code is showing, or after it has expired")
    func noCode() async throws {
        var timing = LinkTiming.test
        timing.pairingCodeSeconds = 0.05
        let core = try await Core(timing: timing)
        let code = try #require(PairingCode("7K3M-9QXR"))
        await #expect(throws: LinkProblem.notPairing) {
            try await LinkClient.pair(with: core.address, code: code, clientName: "x", timing: .test)
        }
        core.server.startPairing()
        await eventually("the code to expire") { core.server.pairing == nil }
    }

    @Test("Something in between that shows its own certificate cannot pass the proofs on")
    func inBetween() throws {
        let code = PairingCode.random()
        let id = UUID()
        let nonces = (PairingProof.nonce(), PairingProof.nonce())
        func proof(_ certificate: LinkIdentity) throws -> PairingProof {
            try PairingProof(
                code: code, fingerprint: certificate.fingerprint, clientID: id, clientNonce: nonces.0, coreNonce: nonces.1
            )
        }
        let real = try LinkIdentity()
        let seenByClient = try proof(LinkIdentity())
        let core = try proof(real)
        #expect(!core.accepts(seenByClient.proof(from: .client), from: .client))
        #expect(!seenByClient.accepts(core.proof(from: .core), from: .core))
        #expect(!core.accepts(core.proof(from: .core), from: .client), "a proof cannot be sent back as one's own")
        #expect(try core.accepts(proof(real).proof(from: .client), from: .client))
    }

    @Test("Codes are read the way people type them")
    func typing() {
        #expect(PairingCode(" 7k3m 9qxr ")?.text == "7K3M-9QXR")
        #expect(PairingCode("oil0-0000")?.text == "0110-0000")
        #expect(PairingCode("7K3M-9QX") == nil)
        #expect(PairingCode("7K3M-9QX!") == nil)
        #expect(PairingCode(PairingCode.random().text) != nil)
    }

    @Test("Addresses", arguments: [
        ("vm.local", "vm.local", 28754), (" 192.168.64.2 ", "192.168.64.2", 28754), ("10.0.0.1:99", "10.0.0.1", 99),
        ("fe80::1", "fe80::1", 28754), ("[fe80::1]:99", "fe80::1", 99),
    ] as [(String, String, UInt16)])
    func addresses(typed: String, host: String, port: UInt16) {
        let address = LinkAddress(typed)
        #expect(address == LinkAddress(host: host, port: port))
        #expect(address.flatMap { LinkAddress($0.text) } == address)
    }

    @Test("Things that are not addresses", arguments: ["", "http://vm.local", "vm:port", "vm:0", "vm:70000", "a b", "[::1", "a%b", "a[b"])
    func notAddresses(typed: String) {
        #expect(LinkAddress(typed) == nil)
    }
}

@Suite("Staying connected")
@MainActor
struct ConnectionTests {
    @Test("Messages arrive whole and in order both ways, speech as raw audio")
    func messages() async throws {
        let core = try await Core()
        let client = Client(try await core.pair())
        await client.connected()

        let audio = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let toClient: [HostMessage] = [
            .flash(StatusFlash("é 日本 🙂", seconds: nil)),
            .speechAudio(id: 7, .clip(wav: audio, rate: 1.5)),
            .speechAudio(id: 8, .failed("no voice")),
            answer("done"),
            .vocabulary((0..<5000).map { "word\($0)" }),
        ]
        toClient.forEach(core.send)
        await eventually("everything to reach the client") { client.received.count == toClient.count }
        #expect(client.received == toClient)

        let toCore: [ClientMessage] = [.capturingVoice(true), .submit(text: "hi", source: .pushToTalk), .capturingVoice(false)]
        toCore.forEach { #expect(client.link.send($0)) }
        await eventually("everything to reach the core") { core.received.count == toCore.count }
        #expect(core.received == toCore)
    }

    @Test("A client the core does not know is refused and stops trying")
    func unknown() async throws {
        let core = try await Core()
        let paired = try await core.pair()
        try core.server.forget(paired.clientID)
        let client = Client(paired)
        await eventually("the refusal") { client.link.state == .stopped(.notPaired) }
        #expect(core.connects == 0)
        #expect(!client.link.send(.stopTask))
    }

    @Test("A token that is not the paired one is refused")
    func wrongToken() async throws {
        let core = try await Core()
        var paired = try await core.pair()
        paired.token = PairingProof.nonce()
        let client = Client(paired)
        await eventually("the refusal") { client.link.state == .stopped(.notPaired) }
    }

    @Test("Forgetting a connected client disconnects it for good")
    func forget() async throws {
        let core = try await Core()
        let paired = try await core.pair()
        let client = Client(paired)
        await client.connected()
        try core.server.forget(paired.clientID)
        await eventually("the client to be turned away") { client.link.state == .stopped(.notPaired) }
        #expect(core.server.pairedClients.isEmpty)
    }

    @Test("The client never sends its token to another core at the same address")
    func anotherCore() async throws {
        let core = try await Core()
        var paired = try await core.pair()
        let impostor = try await Core()
        paired.address = impostor.address
        let client = Client(paired)
        await eventually("the client to notice") { client.link.state == .stopped(.differentCore) }
        #expect(impostor.connects == 0)
    }

    @Test("A second client takes over, and the first does not fight for it")
    func takeover() async throws {
        let core = try await Core()
        let first = Client(try await core.pair("First"))
        await first.connected()
        let second = Client(try await core.pair("Second"))
        await second.connected()
        await eventually("the first to notice") { first.link.state != .connected }
        #expect(first.link.state == .stopped(.replaced))
        #expect(core.server.connectedClient?.name == "Second")
        #expect(core.undelivered == [[]])

        try await Task.sleep(for: .milliseconds(200))
        #expect(second.link.state == .connected)
        first.link.start()
        await first.connected()
        await eventually("the second to stop") { second.link.state == .stopped(.replaced) }
    }

    @Test("A client that is busy sending still learns that another one took over")
    func takeoverWhileSending() async throws {
        let core = try await Core()
        let first = Client(try await core.pair("First"))
        await first.connected()
        let paired = try await core.pair("Second")
        let sending = Task {
            while !Task.isCancelled {
                for _ in 0..<20 { first.link.send(.submit(text: String(repeating: "x", count: 20_000), source: .commandBar)) }
                await Task.yield()
            }
        }
        let second = Client(paired)
        await second.connected()
        await eventually("the first to notice") { first.link.state != .connected }
        sending.cancel()
        #expect(first.link.state == .stopped(.replaced))
    }

    @Test("After a restart of the core, the client reconnects by itself without pairing again")
    func restart() async throws {
        let core = try await Core()
        let port = try #require(core.port)
        let client = Client(try await core.pair())
        await client.connected()
        core.server.stop()
        await eventually("the client to notice") { client.link.state != .connected }
        #expect(!client.link.send(.stopTask))

        let restarted = try await Core(vault: core.vault, port: port)
        await client.connected()
        #expect(restarted.connects == 1)
    }

    @Test("When the network goes quiet, both halves notice, and learn what may not have arrived")
    func silence() async throws {
        let core = try await Core()
        var paired = try await core.pair()
        let relay = try await Relay(to: try #require(core.port))
        defer { relay.stop() }
        paired.address = LinkAddress(host: "127.0.0.1", port: relay.port)
        let client = Client(paired)
        await client.connected()
        core.send(answer("arrived"))
        #expect(client.link.send(.submit(text: "arrived", source: .commandBar)))
        await eventually("both to arrive") { client.received.count == 1 && core.received.count == 1 }
        try await Task.sleep(for: .milliseconds(150))

        relay.quiet = true
        let lost = answer("lost")
        core.send(lost)
        core.send(.flash(StatusFlash("not worth keeping", seconds: 1)))
        #expect(client.link.send(.submit(text: "lost", source: .commandBar)))
        #expect(client.link.send(.capturingVoice(true)))
        #expect(client.link.send(.stopTask))
        await eventually("the core to notice") { !core.undelivered.isEmpty }
        await eventually("the client to notice") { client.link.state != .connected }
        #expect(core.undelivered == [[lost]])
        #expect(client.unconfirmed == [.submit(text: "lost", source: .commandBar), .stopTask])

        relay.quiet = false
        await client.connected()
        #expect(core.connects == 2)
    }

    @Test("An idle connection stays up")
    func idle() async throws {
        let core = try await Core()
        let client = Client(try await core.pair())
        await client.connected()
        try await Task.sleep(for: .seconds(1.2))
        #expect(client.states == [.connected])
        #expect(core.server.connectedClient != nil)
    }

    @Test("A stall in this process is not mistaken for a dead connection")
    func stall() async throws {
        let core = try await Core()
        let client = Client(try await core.pair())
        await client.connected()
        usleep(700_000)
        try await Task.sleep(for: .milliseconds(300))
        #expect(client.states == [.connected])
        #expect(core.undelivered.isEmpty)
    }

    @Test("Nothing answering is reported in words, and tried again")
    func nobody() async throws {
        let core = try await Core()
        let paired = try await core.pair()
        core.server.stop()
        let client = Client(paired)
        await eventually("the reason") {
            client.link.state == .retrying("Nothing is answering there. Is the ctrl core running?")
        }
        await #expect(throws: LinkProblem.unreachable("Nothing is answering there. Is the ctrl core running?")) {
            try await LinkClient.pair(with: paired.address, code: .random(), clientName: "x", timing: .test)
        }
    }

    @Test("Different versions say so")
    func versions() async throws {
        let core = try await Core()
        let socket = LinkSocket(to: core.address, timing: .test) { _ in true }
        var heard: [LinkGreeting] = []
        socket.onOpen = {
            let hello = LinkGreeting.hello(version: 0, clientID: UUID(), clientName: "old", .token(Data()))
            socket.send(try! LinkCoding.frame(hello))
        }
        socket.onFrame = { heard.append(try! LinkCoding.message(LinkGreeting.self, from: $0)) }
        socket.start()
        await eventually("the refusal") { heard == [.refused(.differentVersion)] }
        socket.close(.goodbye)
    }

    @Test("A stranger that talks nonsense, or nothing, is hung up on without disturbing the client")
    func strangers() async throws {
        let core = try await Core()
        let client = Client(try await core.pair())
        await client.connected()
        var ends: [LinkEnd] = []
        let nonsense = LinkSocket(to: core.address, timing: .test) { _ in true }
        nonsense.onOpen = { nonsense.send(.text(Data(#"{"stopTask":{}}"#.utf8))) }
        nonsense.onEnd = { ends.append($0) }
        nonsense.start()
        await eventually("the nonsense to end") { !ends.isEmpty }
        #expect(ends == [.closed(.notUnderstood)])
        let silent = LinkSocket(to: core.address, timing: .test) { _ in true }
        silent.onEnd = { ends.append($0) }
        silent.start()
        await eventually("the silence to end") { ends.count == 2 }
        #expect(core.received.isEmpty)
        #expect(client.link.state == .connected)
    }

    @Test("Pairings in a folder survive, and only their owner can read them")
    func folder() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ctrl-link-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let vault = FileLinkVault(folder: folder)
        #expect(try vault.read("clients") == nil)
        try vault.write(Data("one".utf8), "clients")
        try vault.write(Data("two".utf8), "clients")
        #expect(try vault.read("clients") == Data("two".utf8))
        let mode = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("clients.json").path)[.posixPermissions]
        #expect(mode as? Int == 0o600)
        try vault.write(nil, "clients")
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
    }
}
