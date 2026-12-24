import CryptoKit
import CtrlCore
import Foundation
import Network
import Observation

/// The core's end of the link: lets in paired clients, one at a time, and pairs new ones.
@MainActor
@Observable
public final class LinkServer {
    public enum State: Equatable, Sendable {
        case stopped
        case listening(port: UInt16)
        case failed(String)
    }

    public struct Pairing: Equatable, Sendable {
        public let code: PairingCode
        public let expires: Date
        fileprivate var wrongTries = 0
    }

    public private(set) var state: State = .stopped
    public private(set) var connectedClient: PairedClient?
    public private(set) var pairedClients: [PairedClient] = []
    /// The code a new client can pair with now. Nil when none is on offer.
    public private(set) var pairing: Pairing?

    /// A client connected. Send it messages with the closure.
    @ObservationIgnored public var onConnect: (@escaping (HostMessage) -> Void) -> Void = { _ in }
    @ObservationIgnored public var onMessage: (ClientMessage) -> Void = { _ in }
    /// The client is gone. It may not have received these messages.
    @ObservationIgnored public var onDisconnect: (_ undelivered: [HostMessage]) -> Void = { _ in }

    private static let wrongTriesAllowed = 5
    private static let strangersAllowed = 8

    /// Someone who connected, and how far they have got.
    private final class Visitor {
        enum Stage {
            case greeting
            case proving(PairingProof, id: UUID, name: String)
            case leaving
            case client
        }

        let socket: LinkSocket
        var stage = Stage.greeting
        var deadline: Task<Void, Never>?
        /// Messages worth sending again that the client has not confirmed, oldest first.
        var unconfirmed: [HostMessage] = []

        init(_ socket: LinkSocket) { self.socket = socket }
    }

    @ObservationIgnored private let name: String
    @ObservationIgnored private let vault: any LinkVault
    @ObservationIgnored private let timing: LinkTiming
    @ObservationIgnored private var identity: LinkIdentity?
    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private var visitors: [ObjectIdentifier: Visitor] = [:]
    @ObservationIgnored private var client: Visitor?
    @ObservationIgnored private var pairingExpiry: Task<Void, Never>?

    public convenience init(name: String, vault: any LinkVault) {
        self.init(name: name, vault: vault, timing: LinkTiming())
    }

    init(name: String, vault: any LinkVault, timing: LinkTiming) {
        self.name = name
        self.vault = vault
        self.timing = timing
    }

    // MARK: - Listening

    /// Listens on `port`, or on any free one if it is 0. `state` says how that went.
    public func start(port: UInt16 = LinkAddress.defaultPort) {
        guard listener == nil else { return }
        do {
            pairedClients = try vault.load([PairedClient].self, "clients") ?? []
            let identity = try vault.load(LinkIdentity.self, "identity") ?? makeIdentity()
            self.identity = identity
            let tls = NWProtocolTLS.Options()
            sec_protocol_options_set_local_identity(tls.securityProtocolOptions, try identity.secIdentity())
            let parameters = LinkSocket.parameters(tls)
            // Otherwise a restarted core has to wait for the old connections to time out.
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port) ?? .any)
            listener.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated { self?.changed(to: state) }
            }
            listener.newConnectionHandler = { [weak self] connection in
                MainActor.assumeIsolated { self?.accept(connection) }
            }
            self.listener = listener
            listener.start(queue: .main)
        } catch {
            fail("Clients cannot connect: \(error.localizedDescription)")
        }
    }

    private func makeIdentity() throws -> LinkIdentity {
        let identity = try LinkIdentity()
        try vault.save(identity, "identity")
        return identity
    }

    private func changed(to state: NWListener.State) {
        switch state {
        case .ready:
            let port = listener?.port?.rawValue ?? 0
            self.state = .listening(port: port)
            CtrlLogger.shared.info("link", "Listening for clients on port \(port)")
        case .failed(let error), .waiting(let error):
            if case .posix(.EADDRINUSE) = error {
                fail("Another ctrl core is already running on this machine.")
            } else {
                fail("Clients cannot connect: \(error.localizedDescription)")
            }
        default:
            break
        }
    }

    private func fail(_ message: String) {
        CtrlLogger.shared.error("link", message)
        stop()
        state = .failed(message)
    }

    public func stop() {
        listener?.stateUpdateHandler = nil
        listener?.newConnectionHandler = nil
        listener?.cancel()
        listener = nil
        cancelPairing()
        dropClient(.goodbye)
        for visitor in visitors.values { dismiss(visitor, .goodbye) }
        state = .stopped
    }

    // MARK: - Pairing

    /// Shows a new code. It works once, for a few minutes.
    public func startPairing() {
        let pairing = Pairing(code: .random(), expires: Date(timeIntervalSinceNow: timing.pairingCodeSeconds))
        self.pairing = pairing
        pairingExpiry?.cancel()
        pairingExpiry = Task { [weak self, timing] in
            try? await Task.sleep(for: .seconds(timing.pairingCodeSeconds))
            guard !Task.isCancelled else { return }
            self?.cancelPairing()
        }
    }

    public func cancelPairing() {
        pairingExpiry?.cancel()
        pairingExpiry = nil
        pairing = nil
    }

    /// Stops accepting this client, and disconnects it.
    public func forget(_ id: UUID) throws {
        let remaining = pairedClients.filter { $0.id != id }
        try vault.save(remaining, "clients")
        pairedClients = remaining
        if connectedClient?.id == id { dropClient(.goodbye) }
    }

    // MARK: - Visitors

    private func accept(_ connection: NWConnection) {
        let strangers = visitors.count - (client == nil ? 0 : 1)
        guard strangers < Self.strangersAllowed else {
            CtrlLogger.shared.warn("link", "Too many devices are trying to connect at once; turned one away")
            return connection.cancel()
        }
        let socket = LinkSocket(accepted: connection, timing: timing)
        let visitor = Visitor(socket)
        visitors[ObjectIdentifier(visitor)] = visitor
        socket.onFrame = { [weak self, weak visitor] frame in
            guard let self, let visitor else { return }
            self.take(frame, from: visitor)
        }
        socket.onEnd = { [weak self, weak visitor] end in
            guard let self, let visitor else { return }
            self.left(visitor, end)
        }
        visitor.deadline = Task { [weak self, weak visitor, timing] in
            try? await Task.sleep(for: .seconds(timing.greetingSeconds))
            guard !Task.isCancelled, let self, let visitor else { return }
            self.dismiss(visitor, .goodbye)
        }
        socket.start()
    }

    private func left(_ visitor: Visitor, _ end: LinkEnd) {
        visitor.deadline?.cancel()
        visitors[ObjectIdentifier(visitor)] = nil
        guard visitor === client else { return }
        CtrlLogger.shared.info("link", "\(connectedClient?.name ?? "The client") disconnected: \(end)")
        client = nil
        connectedClient = nil
        if case .closed = end {
            onDisconnect([])
        } else {
            onDisconnect(visitor.unconfirmed)
        }
    }

    private func dismiss(_ visitor: Visitor, _ code: LinkCloseCode) {
        visitor.deadline?.cancel()
        visitors[ObjectIdentifier(visitor)] = nil
        visitor.socket.close(code)
    }

    private func dropClient(_ code: LinkCloseCode) {
        guard let client else { return }
        self.client = nil
        connectedClient = nil
        dismiss(client, code)
        onDisconnect([])
    }

    private func take(_ frame: LinkFrame, from visitor: Visitor) {
        do {
            if case .client = visitor.stage {
                onMessage(try LinkCoding.message(ClientMessage.self, from: frame))
            } else {
                try answer(try LinkCoding.message(LinkGreeting.self, from: frame), from: visitor)
            }
        } catch {
            CtrlLogger.shared.error("link", "Could not handle a message from a client: \(error)")
            if visitor === client {
                dropClient(.notUnderstood)
            } else {
                dismiss(visitor, .notUnderstood)
            }
        }
    }

    // MARK: - Greeting

    private func answer(_ greeting: LinkGreeting, from visitor: Visitor) throws {
        switch (visitor.stage, greeting) {
        case (.greeting, .hello(let version, _, _, _)) where version != LinkProtocol.version:
            try refuse(visitor, .differentVersion)
        case (.greeting, .hello(_, let id, _, .token(let token))):
            guard let known = pairedClients.first(where: { $0.id == id }), known.accepts(token) else {
                return try refuse(visitor, .notPaired)
            }
            try welcome(visitor, as: known)
        case (.greeting, .hello(_, let id, let name, .pairing(let clientNonce))):
            guard let pairing, let identity else { return try refuse(visitor, .notPairing) }
            let coreNonce = PairingProof.nonce()
            let proof = try PairingProof(
                code: pairing.code, fingerprint: identity.fingerprint, clientID: id, clientNonce: clientNonce, coreNonce: coreNonce
            )
            visitor.stage = .proving(proof, id: id, name: name)
            visitor.socket.send(try LinkCoding.frame(LinkGreeting.challenge(nonce: coreNonce)))
        case (.proving(let proof, let id, let name), .proof(let shown)):
            // Another device may have used the code, or used up its tries, since this one was challenged.
            guard pairing != nil else { return try refuse(visitor, .notPairing) }
            guard proof.accepts(shown, from: .client) else {
                countWrongTry()
                return try refuse(visitor, .wrongCode)
            }
            try pair(visitor, id: id, name: name, proof: proof)
        default:
            throw LinkCodingError("Unexpected greeting")
        }
    }

    private func refuse(_ visitor: Visitor, _ refusal: LinkRefusal) throws {
        CtrlLogger.shared.warn("link", "Turned a device away: \(refusal.rawValue)")
        visitor.stage = .leaving
        visitor.socket.send(try LinkCoding.frame(LinkGreeting.refused(refusal)))
    }

    private func countWrongTry() {
        pairing?.wrongTries += 1
        if let pairing, pairing.wrongTries >= Self.wrongTriesAllowed {
            CtrlLogger.shared.warn("link", "Too many wrong pairing codes; the code no longer works")
            cancelPairing()
        }
    }

    private func pair(_ visitor: Visitor, id: UUID, name: String, proof: PairingProof) throws {
        let token = PairingProof.nonce()
        let paired = PairedClient(id: id, name: name, pairedAt: Date(), tokenHash: Data(SHA256.hash(data: token)))
        let all = pairedClients.filter { $0.id != id } + [paired]
        try vault.save(all, "clients")
        pairedClients = all
        cancelPairing()
        visitor.stage = .leaving
        CtrlLogger.shared.info("link", "Paired with \(name)")
        visitor.socket.send(try LinkCoding.frame(LinkGreeting.paired(
            LinkPaired(coreName: self.name, proof: proof.proof(from: .core), token: token)
        )))
    }

    private func welcome(_ visitor: Visitor, as known: PairedClient) throws {
        let greeting = try LinkCoding.frame(LinkGreeting.welcome(coreName: name))
        dropClient(.replaced)
        visitor.deadline?.cancel()
        visitor.stage = .client
        client = visitor
        connectedClient = known
        CtrlLogger.shared.info("link", "\(known.name) connected")
        visitor.socket.send(greeting)
        onConnect { [weak self, weak visitor] message in
            guard let self, let visitor, visitor === self.client else { return }
            self.deliver(message, to: visitor)
        }
    }

    private func deliver(_ message: HostMessage, to visitor: Visitor) {
        do {
            visitor.socket.send(try LinkCoding.hostFrame(message))
        } catch {
            CtrlLogger.shared.error("link", "Could not send a message to the client: \(error)")
            return
        }
        guard message.isWorthKeeping else { return }
        visitor.unconfirmed.append(message)
        visitor.socket.ping { [weak visitor] in
            if let visitor, !visitor.unconfirmed.isEmpty { visitor.unconfirmed.removeFirst() }
        }
    }
}
