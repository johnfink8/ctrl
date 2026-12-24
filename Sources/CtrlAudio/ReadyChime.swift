import Foundation

/// Two quick rising notes (D6 then A6) that tell the user Push-to-Talk is ready for speech.
///
/// Rendered as 24 kHz mono PCM16 WAV, the format `MicStreamer.playCue` plays on the running capture engine.
public enum ReadyChime {
    public static let durationSeconds = 0.2
    public static let wavData: Data = makeWAV(render())

    private static let sampleRate = 24_000.0
    private static let attackSeconds = 0.004
    private static let fadeOutSeconds = 0.008
    private static let peakLevel = 0.244

    private struct Partial {
        let hz: Double
        let level: Double
        let decaySeconds: Double
        let startSeconds: Double
    }

    private static let partials = [
        Partial(hz: 1_174.7, level: 1.0, decaySeconds: 0.026, startSeconds: 0),
        Partial(hz: 2_349.3, level: 0.15, decaySeconds: 0.016, startSeconds: 0),
        Partial(hz: 1_760.0, level: 1.0, decaySeconds: 0.040, startSeconds: 0.065),
        Partial(hz: 3_520.0, level: 0.15, decaySeconds: 0.022, startSeconds: 0.065),
    ]

    private static func render() -> [Double] {
        let count = Int(durationSeconds * sampleRate)
        var out = [Double](repeating: 0, count: count)
        for p in partials {
            let first = Int(p.startSeconds * sampleRate)
            for i in first..<count {
                let t = Double(i - first) / sampleRate
                let attack = t < attackSeconds ? 0.5 - 0.5 * cos(.pi * t / attackSeconds) : 1
                out[i] += p.level * attack * exp(-t / p.decaySeconds) * sin(2 * .pi * p.hz * t)
            }
        }
        let fade = Int(fadeOutSeconds * sampleRate)
        for i in 0..<fade {
            out[count - 1 - i] *= Double(i) / Double(fade)
        }
        let peak = out.map(abs).max() ?? 1
        return out.map { $0 * peakLevel / peak }
    }

    private static func makeWAV(_ samples: [Double]) -> Data {
        let pcm = PCMChunker.littleEndian(samples.map { Int16(($0 * 32_767).rounded()) })
        var wav = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { wav.append(contentsOf: $0) }
        }
        let rate = UInt32(sampleRate)
        wav.append(contentsOf: "RIFF".utf8)
        append(UInt32(36 + pcm.count))
        wav.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16))
        append(UInt16(1))
        append(UInt16(1))
        append(rate)
        append(rate * 2)
        append(UInt16(2))
        append(UInt16(16))
        wav.append(contentsOf: "data".utf8)
        append(UInt32(pcm.count))
        wav.append(pcm)
        return wav
    }
}
