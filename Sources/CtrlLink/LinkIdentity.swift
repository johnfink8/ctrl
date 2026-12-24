import CryptoKit
import Foundation
import Network
import Security

/// The certificate a core proves itself with. A client remembers its fingerprint when pairing and refuses any other,
/// so nobody has to vouch for it.
struct LinkIdentity: Codable, Equatable, Sendable {
    private var privateKey: Data
    private var certificate: Data

    var fingerprint: Data { Self.fingerprint(of: certificate) }

    static func fingerprint(of certificate: Data) -> Data { Data(SHA256.hash(data: certificate)) }

    init() throws {
        let key = P256.Signing.PrivateKey()
        privateKey = key.x963Representation
        certificate = try Self.selfSigned(key)
    }

    func secIdentity() throws -> sec_identity_t {
        guard let certificate = SecCertificateCreateWithData(nil, certificate as CFData) else {
            throw LinkCodingError("The saved certificate cannot be read")
        }
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(privateKey as CFData, attributes as CFDictionary, &error) else {
            throw error?.takeRetainedValue() ?? LinkCodingError("The saved certificate key cannot be read")
        }
        guard let identity = SecIdentityCreate(nil, certificate, key), let usable = sec_identity_create(identity) else {
            throw LinkCodingError("The saved certificate and key do not belong together")
        }
        return usable
    }

    // MARK: - Certificate

    /// The smallest X.509 certificate TLS accepts: a name, a key, and the key's own signature.
    private static func selfSigned(_ key: P256.Signing.PrivateKey) throws -> Data {
        let ecdsaWithSHA256 = der(0x30, Data([0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x04, 0x03, 0x02]))
        let commonName = Data([0x06, 0x03, 0x55, 0x04, 0x03]) + der(0x0C, Data("ctrl core".utf8))
        let name = der(0x30, der(0x31, der(0x30, commonName)))
        let validity = der(0x30, der(0x18, Data("20200101000000Z".utf8)) + der(0x18, Data("99991231235959Z".utf8)))
        // A leading 1 keeps the serial number positive and free of leading zeros, as DER requires.
        let serial = der(0x02, Data([1]) + Data((0..<8).map { _ in UInt8.random(in: 0...255) }))
        let version3 = der(0xA0, Data([0x02, 0x01, 0x02]))
        let body = der(0x30, version3 + serial + ecdsaWithSHA256 + name + validity + name + key.publicKey.derRepresentation)
        let signature = try key.signature(for: body).derRepresentation
        return der(0x30, body + ecdsaWithSHA256 + der(0x03, Data([0]) + signature))
    }

    private static func der(_ tag: UInt8, _ content: Data) -> Data {
        var out = Data([tag])
        if content.count < 0x80 {
            out.append(UInt8(content.count))
        } else {
            let length = withUnsafeBytes(of: UInt32(content.count).bigEndian) { Array($0.drop { $0 == 0 }) }
            out.append(0x80 | UInt8(length.count))
            out.append(contentsOf: length)
        }
        return out + content
    }
}
