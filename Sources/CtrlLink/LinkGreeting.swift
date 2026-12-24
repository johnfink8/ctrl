import Foundation

/// What the two halves say to each other before any `ClientMessage` or `HostMessage`.
///
/// Signing in: `hello(token)` → `welcome`.
/// Pairing: `hello(pairing)` → `challenge` → `proof` → `paired`, after which the client signs in with its new token.
enum LinkGreeting: Codable, Equatable, Sendable {
    case hello(version: Int, clientID: UUID, clientName: String, LinkLogin)
    case challenge(nonce: Data)
    case proof(Data)
    case paired(LinkPaired)
    case welcome(coreName: String)
    case refused(LinkRefusal)
}

enum LinkLogin: Codable, Equatable, Sendable {
    case token(Data)
    case pairing(nonce: Data)
}

struct LinkPaired: Codable, Equatable, Sendable {
    var coreName: String
    /// Shows that the core knows the code too, so the client has not paired with something in between.
    var proof: Data
    var token: Data
}

enum LinkRefusal: String, Codable, Equatable, Sendable {
    case differentVersion
    case notPaired
    case notPairing
    case wrongCode
}

/// Why a connection was closed on purpose, sent as a WebSocket close code.
enum LinkCloseCode: UInt16 {
    /// Another client connected. Only one is served at a time.
    case replaced = 4000
    case notUnderstood = 4001
    case goodbye = 4002
}

/// Something about the connection that trying again will not fix.
public enum LinkProblem: Error, LocalizedError, Equatable, Sendable {
    case differentVersion
    case notPaired
    case notPairing
    case wrongCode
    case differentCore
    case replaced
    case notUnderstood
    case unreachable(String)

    init(_ refusal: LinkRefusal) {
        switch refusal {
        case .differentVersion: self = .differentVersion
        case .notPaired: self = .notPaired
        case .notPairing: self = .notPairing
        case .wrongCode: self = .wrongCode
        }
    }

    public var errorDescription: String? {
        switch self {
        case .differentVersion: "The two halves of ctrl are different versions. Install the same build on both."
        case .notPaired: "The core no longer knows this device. Pair again."
        case .notPairing: "The core is not showing a pairing code. Choose Pair a Client there first."
        case .wrongCode: "That is not the code the core is showing."
        case .differentCore: "Something else is answering at this address. Pair again if the core was reinstalled."
        case .replaced: "Another device took over the core."
        case .notUnderstood: "The two halves of ctrl did not understand each other. Install the same build on both."
        case .unreachable(let reason): reason
        }
    }
}
