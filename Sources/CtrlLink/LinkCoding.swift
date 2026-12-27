import CtrlCore
import Foundation

/// Raise this whenever `ClientMessage`, `HostMessage` or the greeting changes shape, so mismatched halves say so at once.
enum LinkProtocol {
    static let version = 10
}

/// One WebSocket message.
enum LinkFrame: Equatable, Sendable {
    case text(Data)
    case binary(Data)
}

struct LinkCodingError: LocalizedError {
    let errorDescription: String?
    init(_ reason: String) { errorDescription = reason }
}

/// Messages travel as JSON, except finished speech, which travels as raw audio so it does not grow by a third.
enum LinkCoding {
    private static let audioHeaderBytes = 12

    static func frame(_ message: some Encodable) throws -> LinkFrame {
        .text(try JSONEncoder().encode(message))
    }

    static func hostFrame(_ message: HostMessage) throws -> LinkFrame {
        guard case .speechAudio(let id, .clip(let wav, let rate)) = message else { return try frame(message) }
        var data = Data(capacity: audioHeaderBytes + wav.count)
        withUnsafeBytes(of: Int64(id).bigEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: rate.bitPattern.bigEndian) { data.append(contentsOf: $0) }
        data.append(wav)
        return .binary(data)
    }

    static func hostMessage(_ frame: LinkFrame) throws -> HostMessage {
        switch frame {
        case .text(let data):
            return try JSONDecoder().decode(HostMessage.self, from: data)
        case .binary(let data):
            guard data.count > audioHeaderBytes else { throw LinkCodingError("Speech audio is cut short") }
            let bytes = [UInt8](data.prefix(audioHeaderBytes))
            let id = bytes[..<8].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            let rate = bytes[8...].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            return .speechAudio(
                id: Int(Int64(bitPattern: id)),
                .clip(wav: Data(data.dropFirst(audioHeaderBytes)), rate: Float(bitPattern: rate))
            )
        }
    }

    static func message<Message: Decodable>(_ type: Message.Type, from frame: LinkFrame) throws -> Message {
        guard case .text(let data) = frame else { throw LinkCodingError("Expected a text message") }
        return try JSONDecoder().decode(type, from: data)
    }
}
