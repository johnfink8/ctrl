import AudioToolbox
@preconcurrency import AVFoundation
import CtrlCore
import Foundation

/// Converts arbitrary hardware microphone PCM buffers to 24 kHz mono 16-bit PCM.
/// Preserves the discrete-channel microphone `channelMap = [0]` fix so multi-channel
/// audio interfaces never emit silent zero buffers.
public final class PCMConverter: @unchecked Sendable {
    public static let outputFormat = AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 24_000,
        channels: 1,
        interleaved: true
    )!

    private let converter: AVAudioConverter

    public init?(from input: AVAudioFormat) {
        guard let c = AVAudioConverter(from: input, to: Self.outputFormat) else { return nil }
        if input.channelCount > 1,
           input.channelLayout?.layoutTag == (kAudioChannelLayoutTag_DiscreteInOrder | input.channelCount) {
            c.channelMap = [0]
        }
        converter = c
    }

    public func convert(_ buffer: AVAudioPCMBuffer) -> [Int16] {
        let ratio = Self.outputFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
        guard let out = AVAudioPCMBuffer(pcmFormat: Self.outputFormat, frameCapacity: capacity) else { return [] }
        final class OneShotInput: @unchecked Sendable {
            var fed = false
            let buffer: AVAudioPCMBuffer
            init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
        }
        let state = OneShotInput(buffer)
        var err: NSError?
        converter.convert(to: out, error: &err) { _, status in
            if state.fed {
                status.pointee = .noDataNow
                return nil
            }
            state.fed = true
            status.pointee = .haveData
            return state.buffer
        }
        guard err == nil, let p = out.int16ChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: p[0], count: Int(out.frameLength)))
    }
}

/// Collects PCM16 samples and emits fixed-size little-endian chunks (default 40 ms at 24 kHz).
public struct PCMChunker: Sendable {
    public let samplesPerChunk: Int
    private var pending: [Int16] = []

    public init(chunkMs: Int = 40, sampleRate: Int = 24_000) {
        precondition((20...40).contains(chunkMs), "chunks must be 20-40 ms")
        samplesPerChunk = sampleRate * chunkMs / 1000
    }

    public mutating func push(_ samples: [Int16]) -> [Data] {
        pending += samples
        var out: [Data] = []
        while pending.count >= samplesPerChunk {
            let chunk = pending.prefix(samplesPerChunk)
            pending.removeFirst(samplesPerChunk)
            out.append(Self.littleEndian(Array(chunk)))
        }
        return out
    }

    public mutating func flush() -> Data? {
        guard !pending.isEmpty else { return nil }
        defer { pending.removeAll() }
        return Self.littleEndian(pending)
    }

    public static func littleEndian(_ s: [Int16]) -> Data {
        var d = Data(capacity: s.count * 2)
        for v in s {
            let u = UInt16(bitPattern: v)
            d.append(UInt8(u & 0xFF))
            d.append(UInt8(u >> 8))
        }
        return d
    }
}

/// Fixed-capacity pre-roll ring buffer for VAD / Push-to-Talk speech capture so the first
/// syllable is never clipped when voice activity triggers.
public struct AudioPreRollBuffer: Sendable {
    public let maxChunks: Int
    private var chunks: [Data] = []

    public init(maxChunks: Int = 10) {
        self.maxChunks = max(1, maxChunks)
    }

    public mutating func append(_ chunk: Data) {
        chunks.append(chunk)
        if chunks.count > maxChunks {
            chunks.removeFirst(chunks.count - maxChunks)
        }
    }

    public mutating func drain() -> [Data] {
        let out = chunks
        chunks.removeAll(keepingCapacity: true)
        return out
    }
}

/// RMS audio level in `0...1` (dBFS `-50...0` mapped linearly).
public enum AudioLevel {
    public static func rms(_ s: [Int16]) -> Double {
        guard !s.isEmpty else { return 0 }
        var sum = 0.0
        for v in s {
            let f = Double(v) / 32768.0
            sum += f * f
        }
        return (sum / Double(s.count)).squareRoot()
    }

    public static func level(_ s: [Int16]) -> Double {
        let r = rms(s)
        guard r > 0 else { return 0 }
        let db = 20 * log10(r)
        return min(1, max(0, (db + 50) / 50))
    }
}

/// Microphone -> 24 kHz mono PCM16 chunks + raw AVAudioPCMBuffer tap for macOS 26 `SpeechAnalyzer`.
/// Preserves the 48 kHz hardware `tapFormat` fix and clean tap teardown on engine start failure.
public final class MicStreamer: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private var converter: PCMConverter?
    private var chunker = PCMChunker()
    public var onChunk: ((Data) -> Void)?
    public var onRawBuffer: ((AVAudioPCMBuffer) -> Void)?
    public var onLevel: ((Double) -> Void)?
    public private(set) var running = false
    /// Core Audio input device ID; `nil` = system default input.
    public var deviceID: UInt32?

    public init() {}

    public static var permission: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    public func start() throws {
        guard !running else { return }
        let input = engine.inputNode
        if var id = deviceID, let unit = input.audioUnit {
            let status = AudioUnitSetProperty(
                unit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &id,
                UInt32(MemoryLayout<UInt32>.size)
            )
            if status != noErr {
                CtrlLogger.shared.warn("audio", "Failed to select input device \(id) (OSStatus \(status)); falling back to default")
            }
        }
        let fmt = Self.tapFormat(hardware: input.inputFormat(forBus: 0), node: input.outputFormat(forBus: 0))
        converter = PCMConverter(from: fmt)
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in
            self?.handle(buf)
        }
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        running = true
    }

    public static func tapFormat(hardware: AVAudioFormat, node: AVAudioFormat) -> AVAudioFormat {
        hardware.sampleRate > 0 && hardware.channelCount > 0 ? hardware : node
    }

    public func stop() {
        guard running else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        running = false
        if let tail = chunker.flush() { onChunk?(tail) }
    }

    public func handle(_ buf: AVAudioPCMBuffer) {
        onRawBuffer?(buf)
        if converter == nil { converter = PCMConverter(from: buf.format) }
        guard let samples = converter?.convert(buf), !samples.isEmpty else { return }
        onLevel?(AudioLevel.level(samples))
        for c in chunker.push(samples) { onChunk?(c) }
    }
}

/// Detects silent microphone stalls cleanly without timers.
public struct MicrophoneAudioWatch: Equatable, Sendable {
    public static let defaultTimeout: TimeInterval = 2.0
    public let timeout: TimeInterval
    private var startedAt: TimeInterval?
    private var lastPCM: TimeInterval?
    private var warned = false

    public init(timeout: TimeInterval = Self.defaultTimeout) {
        self.timeout = timeout
    }

    public var isActive: Bool { startedAt != nil }

    public mutating func start(now: TimeInterval) {
        startedAt = now
        lastPCM = nil
        warned = false
    }

    public mutating func stop() {
        startedAt = nil
        lastPCM = nil
        warned = false
    }

    @discardableResult
    public mutating func pcm(now: TimeInterval) -> Bool {
        guard startedAt != nil else { return false }
        lastPCM = now
        let recovered = warned
        warned = false
        return recovered
    }

    public mutating func check(now: TimeInterval) -> Bool {
        guard let start = startedAt, !warned else { return false }
        guard now - (lastPCM ?? start) >= timeout else { return false }
        warned = true
        return true
    }
}
