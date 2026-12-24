import Foundation

enum WAV {
    static let sampleRate = 24_000

    /// Encodes mono samples as 16-bit PCM.
    static func encode(_ samples: [Float], gain: Float) -> Data {
        var data = Data(capacity: 44 + samples.count * 2)
        func put<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        let bytes = UInt32(samples.count * 2)
        data.append(contentsOf: "RIFF".utf8)
        put(36 + bytes)
        data.append(contentsOf: "WAVEfmt ".utf8)
        put(UInt32(16))
        put(UInt16(1))
        put(UInt16(1))
        put(UInt32(sampleRate))
        put(UInt32(sampleRate * 2))
        put(UInt16(2))
        put(UInt16(16))
        data.append(contentsOf: "data".utf8)
        put(bytes)
        for sample in samples {
            put(Int16(max(-1, min(1, sample * gain)) * Float(Int16.max)))
        }
        return data
    }
}
