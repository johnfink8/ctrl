import Foundation

/// The client's end of the conversation with a core, wherever that core runs.
@MainActor
public final class HostConnection {
    public var onMessage: ((HostMessage) -> Void)?

    /// Returns false if the message could not be sent.
    private let transmit: (ClientMessage) -> Bool
    private var waiting: [UUID: CheckedContinuation<HostReply?, Never>] = [:]

    public init(transmit: @escaping (ClientMessage) -> Bool) {
        self.transmit = transmit
    }

    @discardableResult
    public func send(_ message: ClientMessage) -> Bool {
        transmit(message)
    }

    /// Returns nil if the core could not be reached, or the connection dropped before it answered.
    public func request(_ request: HostRequest) async -> HostReply? {
        let id = UUID()
        return await withCheckedContinuation { continuation in
            waiting[id] = continuation
            if !transmit(.request(id: id, request)) { settle(id, nil) }
        }
    }

    /// Takes a message arriving from the core.
    public func receive(_ message: HostMessage) {
        if case .reply(let id, let reply) = message {
            settle(id, reply)
        } else {
            onMessage?(message)
        }
    }

    /// Answers every open request with nil, because their replies will not come.
    public func dropped() {
        for id in Array(waiting.keys) { settle(id, nil) }
    }

    private func settle(_ id: UUID, _ reply: HostReply?) {
        waiting.removeValue(forKey: id)?.resume(returning: reply)
    }
}
