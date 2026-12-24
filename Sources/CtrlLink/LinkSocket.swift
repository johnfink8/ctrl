import CtrlCore
import Foundation
import Network

/// How long each half waits before deciding something is wrong.
struct LinkTiming: Sendable {
    /// Time to connect, encrypt and be let in.
    var greetingSeconds = 8.0
    var pingSeconds = 4.0
    /// After this many pings in a row without a sign of life, the connection is gone.
    ///
    /// Counted rather than timed: when this half was the one that stalled, the answers are still waiting to be read.
    var unansweredPings = 2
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
    private var pingsSinceHeard = 0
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
        pingsSinceHeard = 0
        if let error { return end(.lost(Self.explain(error, path: connection.currentPath))) }
        guard let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata else {
            return end(.lost("The connection was closed."))
        }
        switch metadata.opcode {
        case .text:
            let text = data ?? Data()
            if let code = Self.farewell(in: text) { return end(.closed(code)) }
            onFrame(.text(text))
        case .binary: onFrame(.binary(data ?? Data()))
        case .close: return end(.closed(nil))
        case .pong: awaitingPong.removeValue(forKey: data ?? Data())?()
        default: break
        }
        if !ended { receiveNext() }
    }

    /// WebSocket's own close codes would do, but Network drops them when the half being closed is still sending.
    /// Every other text message is JSON, so it cannot look like this.
    private static let farewellPrefix = "bye "

    private static func farewell(in text: Data) -> LinkCloseCode? {
        guard text.starts(with: farewellPrefix.utf8) else { return nil }
        return UInt16(String(decoding: text.dropFirst(farewellPrefix.utf8.count), as: UTF8.self)).flatMap(LinkCloseCode.init)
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
            // Sending also fails once the other half has hung up, and then the reason is still waiting to be read.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                MainActor.assumeIsolated { self?.end(.lost(error.localizedDescription)) }
            }
        })
    }

    private func startKeepAlive() {
        keepAlive = Task { [weak self, timing] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(timing.pingSeconds))
                guard !Task.isCancelled, let self else { return }
                if self.pingsSinceHeard >= timing.unansweredPings {
                    return self.end(.lost("The other half of ctrl stopped answering."))
                }
                self.pingsSinceHeard += 1
                self.ping {}
            }
        }
    }

    // MARK: - Ending

    /// Says why and hangs up, then calls `done`. `onEnd` is not called.
    func close(_ code: LinkCloseCode, done: @escaping @MainActor () -> Void = {}) {
        guard !ended else { return done() }
        finish()
        let context = NWConnection.ContentContext(identifier: "bye", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        let farewell = Data((Self.farewellPrefix + String(code.rawValue)).utf8)
        let connection = connection
        connection.send(content: farewell, contentContext: context, completion: .contentProcessed { _ in
            MainActor.assumeIsolated {
                Self.waitForHangUp(connection)
                done()
            }
        })
    }

    /// Lets the other half read why, and hang up first. Cancelling while it is still sending makes TCP throw the reason
    /// away, and it would take this for a lost connection.
    private static func waitForHangUp(_ connection: NWConnection) {
        func drain() {
            connection.receiveMessage { _, context, _, error in
                if error != nil || context?.protocolMetadata.isEmpty != false { return connection.cancel() }
                drain()
            }
        }
        drain()
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { connection.cancel() }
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
