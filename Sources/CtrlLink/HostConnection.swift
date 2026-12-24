import Foundation

/// The client's end of the link to the core.
@MainActor
public final class HostConnection {
    public var onMessage: ((HostMessage) -> Void)?

    private let transmit: (ClientMessage) -> Void
    private var waiting: [UUID: CheckedContinuation<HostReply, Never>] = [:]

    public init(transmit: @escaping (ClientMessage) -> Void) {
        self.transmit = transmit
    }

    public func send(_ message: ClientMessage) {
        transmit(message)
    }

    public func request(_ request: HostRequest) async -> HostReply {
        let id = UUID()
        return await withCheckedContinuation { continuation in
            waiting[id] = continuation
            transmit(.request(id: id, request))
        }
    }

    /// Takes a message arriving from the core.
    public func receive(_ message: HostMessage) {
        if case .reply(let id, let reply) = message {
            waiting.removeValue(forKey: id)?.resume(returning: reply)
        } else {
            onMessage?(message)
        }
    }
}
