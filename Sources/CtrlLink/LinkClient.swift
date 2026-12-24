import CtrlCore
import Foundation
import Observation

/// The client's end of the link: stays connected to a paired core, trying again whenever the connection drops.
@MainActor
@Observable
public final class LinkClient {
    public enum State: Equatable, Sendable {
        case connecting
        case connected
        /// Not connected, for this reason, but still trying.
        case retrying(String)
        /// Trying again will not help until the user does something.
        case stopped(LinkProblem)
    }

    public private(set) var state: State = .connecting
    public let core: PairedCore

    @ObservationIgnored public var onState: (State) -> Void = { _ in }
    @ObservationIgnored public var onMessage: (HostMessage) -> Void = { _ in }
    /// The connection dropped before the core confirmed these requests, so it may not have them.
    @ObservationIgnored public var onUnconfirmed: ([String]) -> Void = { _ in }

    @ObservationIgnored private let timing: LinkTiming
    @ObservationIgnored private var socket: LinkSocket?
    @ObservationIgnored private var deadline: Task<Void, Never>?
    @ObservationIgnored private var retry: Task<Void, Never>?
    @ObservationIgnored private var failures = 0
    @ObservationIgnored private var unconfirmed: [String] = []

    public convenience init(core: PairedCore) {
        self.init(core: core, timing: LinkTiming())
    }

    init(core: PairedCore, timing: LinkTiming) {
        self.core = core
        self.timing = timing
    }

    // MARK: - Connecting

    /// Connects, or starts over if it had given up.
    public func start() {
        hangUp()
        failures = 0
        move(to: .connecting)
        attempt()
    }

    /// Disconnects for good, then calls `done`. A program that is about to exit has to wait for that, or the core takes
    /// it for a lost connection.
    public func stop(done: @escaping @MainActor () -> Void = {}) {
        hangUp(done: done)
        state = .retrying("Disconnected.")
    }

    private func hangUp(done: @escaping @MainActor () -> Void = {}) {
        retry?.cancel()
        deadline?.cancel()
        if let socket {
            socket.close(.goodbye, done: done)
        } else {
            done()
        }
        socket = nil
        unconfirmed.removeAll()
    }

    private func move(to next: State) {
        guard next != state else { return }
        state = next
        onState(next)
    }

    private func attempt() {
        var sawAnotherCore = false
        let socket = LinkSocket(to: core.address, timing: timing) { [core] fingerprint in
            sawAnotherCore = fingerprint != core.fingerprint
            return !sawAnotherCore
        }
        self.socket = socket
        socket.onOpen = { [weak self] in self?.greet() }
        socket.onFrame = { [weak self] in self?.take($0) }
        socket.onEnd = { [weak self] end in
            if sawAnotherCore {
                self?.giveUp(.differentCore)
            } else {
                self?.ended(end)
            }
        }
        deadline = Task { [weak self, timing] in
            try? await Task.sleep(for: .seconds(timing.greetingSeconds))
            guard !Task.isCancelled else { return }
            self?.socket?.close(.goodbye)
            self?.ended(.lost("The core did not answer in time."))
        }
        socket.start()
    }

    private func greet() {
        do {
            socket?.send(try LinkCoding.frame(LinkGreeting.hello(
                version: LinkProtocol.version, clientID: core.clientID, clientName: "", .token(core.token)
            )))
        } catch {
            CtrlLogger.shared.error("link", "Could not greet the core: \(error)")
        }
    }

    private func take(_ frame: LinkFrame) {
        do {
            if state == .connected {
                onMessage(try LinkCoding.hostMessage(frame))
                return
            }
            switch try LinkCoding.message(LinkGreeting.self, from: frame) {
            case .welcome:
                deadline?.cancel()
                failures = 0
                CtrlLogger.shared.info("link", "Connected to \(core.name) at \(core.address.text)")
                move(to: .connected)
            case .refused(let refusal):
                giveUp(LinkProblem(refusal))
            default:
                throw LinkCodingError("Unexpected greeting")
            }
        } catch {
            CtrlLogger.shared.error("link", "Could not read a message from the core: \(error)")
            giveUp(.notUnderstood)
        }
    }

    private func giveUp(_ problem: LinkProblem) {
        CtrlLogger.shared.error("link", "Not connecting to \(core.name): \(problem.localizedDescription)")
        deadline?.cancel()
        socket?.close(.notUnderstood)
        socket = nil
        reportUnconfirmed()
        move(to: .stopped(problem))
    }

    private func ended(_ end: LinkEnd) {
        deadline?.cancel()
        socket = nil
        switch end {
        case .closed(.replaced): return giveUp(.replaced)
        case .closed(.notUnderstood): return giveUp(.notUnderstood)
        case .closed: tryAgain("The core closed the connection.")
        case .lost(let reason): tryAgain(reason)
        }
        reportUnconfirmed()
    }

    private func reportUnconfirmed() {
        guard !unconfirmed.isEmpty else { return }
        let requests = unconfirmed
        unconfirmed.removeAll()
        onUnconfirmed(requests)
    }

    private func tryAgain(_ reason: String) {
        if state == .connected || failures == 0 {
            CtrlLogger.shared.warn("link", "No connection to \(core.name) at \(core.address.text): \(reason)")
        }
        let wait = timing.retrySeconds[min(failures, timing.retrySeconds.count - 1)]
        failures += 1
        move(to: .retrying(reason))
        retry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            self?.attempt()
        }
    }

    // MARK: - Sending

    /// Returns false if there is no connection to send it over.
    @discardableResult
    public func send(_ message: ClientMessage) -> Bool {
        guard state == .connected, let socket else { return false }
        do {
            socket.send(try LinkCoding.frame(message))
        } catch {
            CtrlLogger.shared.error("link", "Could not send a message to the core: \(error)")
            return false
        }
        if case .submit(let text, _) = message {
            unconfirmed.append(text)
            socket.ping { [weak self] in
                guard let self, !self.unconfirmed.isEmpty else { return }
                self.unconfirmed.removeFirst()
            }
        }
        return true
    }

    // MARK: - Pairing

    /// Pairs with the core showing `code`. Throws a `LinkProblem`.
    public static func pair(with address: LinkAddress, code: PairingCode, clientName: String) async throws -> PairedCore {
        try await pair(with: address, code: code, clientName: clientName, timing: LinkTiming())
    }

    static func pair(
        with address: LinkAddress, code: PairingCode, clientName: String, timing: LinkTiming
    ) async throws -> PairedCore {
        try await withCheckedThrowingContinuation { continuation in
            PairingAttempt(address, code: code, clientName: clientName, timing: timing) { continuation.resume(with: $0) }.start()
        }
    }
}

/// Keeps itself alive until it has called `done`, once.
@MainActor
private final class PairingAttempt {
    private let address: LinkAddress
    private let code: PairingCode
    private let clientName: String
    private let timing: LinkTiming
    private let clientID = UUID()
    private let nonce = PairingProof.nonce()
    private var done: ((Result<PairedCore, any Error>) -> Void)?
    private var socket: LinkSocket?
    private var fingerprint: Data?
    private var proof: PairingProof?
    private var deadline: Task<Void, Never>?

    init(
        _ address: LinkAddress, code: PairingCode, clientName: String, timing: LinkTiming,
        done: @escaping (Result<PairedCore, any Error>) -> Void
    ) {
        self.address = address
        self.code = code
        self.clientName = clientName
        self.timing = timing
        self.done = done
    }

    func start() {
        // Any certificate will do for now: the proofs show whether it belongs to the core with the code.
        let socket = LinkSocket(to: address, timing: timing) { [weak self] in
            self?.fingerprint = $0
            return true
        }
        self.socket = socket
        socket.onOpen = { [self] in
            attempt {
                try say(.hello(version: LinkProtocol.version, clientID: clientID, clientName: clientName, .pairing(nonce: nonce)))
            }
        }
        socket.onFrame = { [self] frame in
            attempt { try answer(try LinkCoding.message(LinkGreeting.self, from: frame)) }
        }
        socket.onEnd = { [self] end in
            switch end {
            case .closed(.notUnderstood): finish(.failure(LinkProblem.notUnderstood))
            case .closed: finish(.failure(LinkProblem.unreachable("The core closed the connection.")))
            case .lost(let reason): finish(.failure(LinkProblem.unreachable(reason)))
            }
        }
        deadline = Task { [self, timing] in
            try? await Task.sleep(for: .seconds(timing.greetingSeconds))
            guard !Task.isCancelled else { return }
            finish(.failure(LinkProblem.unreachable("The core did not answer in time.")))
        }
        socket.start()
    }

    private func say(_ greeting: LinkGreeting) throws {
        socket?.send(try LinkCoding.frame(greeting))
    }

    private func attempt(_ step: () throws -> Void) {
        do {
            try step()
        } catch {
            CtrlLogger.shared.error("link", "Pairing failed: \(error)")
            finish(.failure(LinkProblem.notUnderstood))
        }
    }

    private func answer(_ greeting: LinkGreeting) throws {
        switch greeting {
        case .challenge(let coreNonce):
            guard let fingerprint else { throw LinkCodingError("The core showed no certificate") }
            let proof = try PairingProof(
                code: code, fingerprint: fingerprint, clientID: clientID, clientNonce: nonce, coreNonce: coreNonce
            )
            self.proof = proof
            try say(.proof(proof.proof(from: .client)))
        case .paired(let paired):
            guard let proof, let fingerprint, proof.accepts(paired.proof, from: .core) else {
                return finish(.failure(LinkProblem.differentCore))
            }
            finish(.success(PairedCore(
                address: address, name: paired.coreName, fingerprint: fingerprint, clientID: clientID, token: paired.token
            )))
        case .refused(let refusal):
            finish(.failure(LinkProblem(refusal)))
        default:
            throw LinkCodingError("Unexpected greeting")
        }
    }

    private func finish(_ result: Result<PairedCore, any Error>) {
        guard let done else { return }
        self.done = nil
        deadline?.cancel()
        socket?.close(.goodbye)
        socket?.onOpen = {}
        socket?.onFrame = { _ in }
        socket?.onEnd = { _ in }
        socket = nil
        done(result)
    }
}
