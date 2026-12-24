import CommonCrypto
import CryptoKit
import Foundation

/// The short code a core shows and the user types into a client.
public struct PairingCode: Equatable, Sendable {
    /// Without I, L, O and U, which are easily misread.
    private static let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
    private static let length = 8

    let characters: String

    /// How it is shown, such as `7K3M-9QXR`.
    public var text: String { "\(characters.prefix(4))-\(characters.suffix(4))" }

    static func random() -> PairingCode {
        var random = SystemRandomNumberGenerator()
        return PairingCode(characters: String((0..<length).map { _ in alphabet.randomElement(using: &random)! }))
    }

    private init(characters: String) { self.characters = characters }

    /// Reads a typed code, forgiving case, spacing, and the letters it leaves out. Nil if it cannot be one.
    public init?(_ typed: String) {
        let cleaned = typed.uppercased()
            .filter { !$0.isWhitespace && $0 != "-" }
            .map { character -> Character in
                switch character {
                case "O": "0"
                case "I", "L": "1"
                default: character
                }
            }
        guard cleaned.count == Self.length, cleaned.allSatisfy(Self.alphabet.contains) else { return nil }
        characters = String(cleaned)
    }
}

/// How each half shows it knows the code without sending it.
///
/// The proofs cover the certificate each side sees, so something in between, which has to present its own, cannot pass them on.
struct PairingProof {
    enum Side: String { case client, core }

    static func nonce() -> Data { Data(SymmetricKey(size: .bits256).withUnsafeBytes(Array.init)) }

    private let key: SymmetricKey
    private let covered: Data

    init(code: PairingCode, fingerprint: Data, clientID: UUID, clientNonce: Data, coreNonce: Data) throws {
        let salt = clientNonce + coreNonce
        covered = fingerprint + salt + Data(clientID.uuidString.utf8)
        // Deliberately slow, so a code cannot be guessed from a proof within the minutes it is valid.
        var derived = [UInt8](repeating: 0, count: 32)
        let status = CCKeyDerivationPBKDF(
            CCPBKDFAlgorithm(kCCPBKDF2), code.characters, code.characters.utf8.count,
            [UInt8](salt), salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 200_000, &derived, derived.count
        )
        guard status == kCCSuccess else { throw LinkCodingError("Could not derive the pairing key (\(status))") }
        key = SymmetricKey(data: derived)
    }

    func proof(from side: Side) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(side.rawValue.utf8) + covered, using: key))
    }

    func accepts(_ proof: Data, from side: Side) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: Data(side.rawValue.utf8) + covered, using: key)
    }
}

/// A core this client is paired with. The token opens it, so this is stored like a password.
public struct PairedCore: Codable, Equatable, Sendable {
    public var address: LinkAddress
    public var name: String
    var fingerprint: Data
    var clientID: UUID
    var token: Data
}

/// A client this core accepts.
public struct PairedClient: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var pairedAt: Date
    var tokenHash: Data

    func accepts(_ token: Data) -> Bool {
        // Comparing hashes gives nothing away through timing: an attacker cannot steer them toward a match.
        Data(SHA256.hash(data: token)) == tokenHash
    }
}

public struct LinkAddress: Codable, Equatable, Sendable {
    public static let defaultPort: UInt16 = 28754

    public let host: String
    public let port: UInt16

    init(host: String, port: UInt16 = LinkAddress.defaultPort) {
        self.host = host
        self.port = port
    }

    private var bracketedHost: String { host.contains(":") ? "[\(host)]" : host }

    /// Network only speaks WebSocket to an address given as a URL.
    var url: URL? {
        var parts = URLComponents()
        parts.scheme = "wss"
        parts.host = bracketedHost
        parts.port = Int(port)
        parts.path = "/"
        return parts.url
    }

    /// Reads `vm.local`, `192.168.64.2`, `192.168.64.2:28754`, `fe80::1` or `[fe80::1]:28754`.
    public init?(_ typed: String) {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        var host = Substring(text)
        var port: Substring?
        if text.hasPrefix("[") {
            guard let end = text.firstIndex(of: "]") else { return nil }
            host = text[text.index(after: text.startIndex)..<end]
            let rest = text[text.index(after: end)...]
            guard rest.isEmpty || rest.hasPrefix(":") else { return nil }
            port = rest.isEmpty ? nil : rest.dropFirst()
        } else if text.count(where: { $0 == ":" }) == 1, let colon = text.firstIndex(of: ":") {
            host = text[..<colon]
            port = text[text.index(after: colon)...]
        }
        guard !host.isEmpty, !host.contains(where: { $0.isWhitespace || $0 == "/" }) else { return nil }
        var number = Self.defaultPort
        if let port {
            guard let parsed = UInt16(port), parsed > 0 else { return nil }
            number = parsed
        }
        self.init(host: String(host), port: number)
        guard url != nil else { return nil }
    }

    public var text: String {
        port == Self.defaultPort ? host : "\(bracketedHost):\(port)"
    }
}
