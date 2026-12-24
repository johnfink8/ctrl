import CtrlCore
import Foundation
import Network

/// How long each half waits before deciding something is wrong.
struct LinkTiming: Sendable {
    /// Time to connect, encrypt and be let in.
    var greetingSeconds = 8.0
    var pingSeconds = 5.0
    /// Without a sign of life for this long, the connection is gone.
    var silenceSeconds = 12.0
    /// Waits between attempts to connect again. The last one repeats.
    var retrySeconds = [0.5, 1, 2, 4, 5]
    var pairingCodeSeconds = 600.0
}

enum LinkEnd: Equatable, Sendable {
    /// The other half closed it on purpose. The code is nil if it is not one of ctrl's.
    case closed(LinkCloseCode?)
    case lost(String)
}

/// One encrypted WebSocket connection.
///
/// Its callbacks run on the main actor, in the order things arrived.
@MainActor
final class LinkSocket {
    var onOpen: () -> Void = {}
    var onFrame: (LinkFrame) -> Void = { _ in }
    /// Called once, unless `close` was called first.
    var onEnd: (LinkEnd) -> Void = { _ in }

    private static let largestMessage = 64 * 1024 * 1024

    private let connection: NWConnection
    private let timing: LinkTiming
    private var ended = false
    private var keepAlive: Task<Void, Never>?
    private var lastHeard = ContinuousClock.now
    private var pingsSent: UInt64 = 0
    private var awaitingPong: [Data: @MainActor () -> Void] = [:]

    /// A connection a core accepted.
    init(accepted connection: NWConnection, timing: LinkTiming) {
        self.connection = connection
        self.timing = timing
    }

    /// Connects to a core. `trust` sees the fingerprint of its certificate and decides whether to go on.
    convenience init(to address: LinkAddress, timing: LinkTiming, trust: @escaping @MainActor (Data) -> Bool) {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trustRef, decide in
            let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trustRef).takeRetainedValue()) as? [SecCertificate]
            guard let certificate = chain?.first else { return decide(false) }
            let fingerprint = LinkIdentity.fingerprint(of: SecCertificateCopyData(certificate) as Data)
            decide(MainActor.assumeIsolated { trust(fingerprint) })
        }, .main)
        // `LinkAddress` only accepts text that makes a URL.
        self.init(accepted: NWConnection(to: .url(address.url!), using: Self.parameters(tls)), timing: timing)
    }

    static func parameters(_ tls: NWProtocolTLS.Options) -> NWParameters {
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        let webSocket = NWProtocolWebSocket.Options()
        webSocket.autoReplyPing = true
        webSocket.maximumMessageSize = largestMessage
        parameters.defaultProtocolStack.applicationProtocols.insert(webSocket, at: 0)
        return parameters
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated { self?.changed(to: state) }
        }
        connection.start(queue: .main)
    }

    private func changed(to state: NWConnection.State) {
        switch state {
        case .ready:
            lastHeard = .now
            receiveNext()
            startKeepAlive()
            onOpen()
        case .waiting(let error):
            // Network would wait for conditions to improve. Whoever owns this socket decides when to try again instead.
            end(.lost(Self.explain(error, path: connection.currentPath)))
        case .failed(let error):
            end(.lost(Self.explain(error, path: connection.currentPath)))
        case .cancelled:
            end(.lost("The connection was closed."))
        default:
            break
        }
    }

    private static func explain(_ error: NWError, path: NWPath?) -> String {
        if path?.unsatisfiedReason == .localNetworkDenied {
            return "macOS is blocking ctrl from the local network. Allow it in System Settings > Privacy & Security > Local Network."
        }
        switch error {
        case .posix(.ECONNREFUSED): return "Nothing is answering there. Is the ctrl core running?"
        case .posix(.EHOSTUNREACH), .posix(.EHOSTDOWN), .posix(.ETIMEDOUT), .posix(.ENETUNREACH), .posix(.ENETDOWN):
            return "The machine cannot be reached. Is it on, and on this network?"
        case .dns: return "There is no machine with that name on this network."
        default: return error.localizedDescription
        }
    }

    // MARK: - Receiving

    private func receiveNext() {
        connection.receiveMessage { [weak self] data, context, _, error in
            MainActor.assumeIsolated { self?.received(data, context, error) }
        }
    }

    private func received(_ data: Data?, _ context: NWConnection.ContentContext?, _ error: NWError?) {
        guard !ended else { return }
        lastHeard = .now
        if let error { return end(.lost(Self.explain(error, path: connection.currentPath))) }
        guard let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata else {
            return end(.lost("The connection was closed."))
        }
        switch metadata.opcode {
        case .text: onFrame(.text(data ?? Data()))
        case .binary: onFrame(.binary(data ?? Data()))
        case .close: return end(.closed(Self.reason(for: metadata.closeCode)))
        case .pong: awaitingPong.removeValue(forKey: data ?? Data())?()
        default: break
        }
        if !ended { receiveNext() }
    }

    private static func reason(for code: NWProtocolWebSocket.CloseCode) -> LinkCloseCode? {
        switch code {
        case .applicationCode(let value), .privateCode(let value): LinkCloseCode(rawValue: value)
        default: nil
        }
    }

    // MARK: - Sending

    func send(_ frame: LinkFrame) {
        switch frame {
        case .text(let data): send(data, NWProtocolWebSocket.Metadata(opcode: .text))
        case .binary(let data): send(data, NWProtocolWebSocket.Metadata(opcode: .binary))
        }
    }

    /// Everything sent before this has arrived once `answered` is called.
    ///
    /// Matches each answer to its ping by content. Network's own pong handlers cannot tell them apart: the first answer
    /// sets off the handlers of every ping still open.
    func ping(answered: @escaping @MainActor () -> Void) {
        pingsSent += 1
        let content = Data(String(pingsSent).utf8)
        awaitingPong[content] = answered
        send(content, NWProtocolWebSocket.Metadata(opcode: .ping))
    }

    private func send(_ data: Data, _ metadata: NWProtocolWebSocket.Metadata) {
        guard !ended else { return }
        let context = NWConnection.ContentContext(identifier: "ctrl", metadata: [metadata])
        connection.send(content: data, contentContext: context, completion: .contentProcessed { [weak self] error in
            guard let error else { return }
            MainActor.assumeIsolated { self?.end(.lost(error.localizedDescription)) }
        })
    }

    private func startKeepAlive() {
        keepAlive = Task { [weak self, timing] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(timing.pingSeconds))
                guard !Task.isCancelled, let self else { return }
                if ContinuousClock.now - self.lastHeard > .seconds(timing.silenceSeconds) {
                    return self.end(.lost("The other half of ctrl stopped answering."))
                }
                self.ping {}
            }
        }
    }

    // MARK: - Ending

    /// Says why and hangs up, then calls `done`. `onEnd` is not called.
    func close(_ code: LinkCloseCode, done: @escaping @MainActor () -> Void = {}) {
        guard !ended else { return done() }
        finish()
        let metadata = NWProtocolWebSocket.Metadata(opcode: .close)
        metadata.closeCode = .privateCode(code.rawValue)
        let context = NWConnection.ContentContext(identifier: "close", metadata: [metadata])
        let connection = connection
        connection.send(content: nil, contentContext: context, completion: .contentProcessed { _ in
            connection.cancel()
            MainActor.assumeIsolated { done() }
        })
    }

    private func end(_ reason: LinkEnd) {
        guard !ended else { return }
        finish()
        connection.cancel()
        onEnd(reason)
    }

    private func finish() {
        ended = true
        keepAlive?.cancel()
        connection.stateUpdateHandler = nil
        awaitingPong.removeAll()
    }
}
