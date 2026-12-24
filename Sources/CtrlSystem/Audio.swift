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

/// Fixed-capacity pre-roll ring buffer for hands-free VAD speech capture so the first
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
/// Supports macOS Voice Processing IO (hardware Acoustic Echo Cancellation) and an integrated
/// `AVAudioPlayerNode` -> `AVAudioUnitTimePitch` playback chain on the same `AVAudioEngine` so TTS
/// playback is directly cancelled from the microphone stream for hands-free voice barge-in.
public final class MicStreamer: @unchecked Sendable {
    /// Fixed canonical playback format for integrated VPIO echo-cancelled TTS output (24 kHz mono, as Paradee produces).
    private static let playbackFormat = AVAudioFormat(
        standardFormatWithSampleRate: 24_000,
        channels: 1
    )!

    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var timePitch: AVAudioUnitTimePitch?
    /// Skips `timePitch`, whose 85 ms latency delays the end of every sound.
    private var cuePlayer: AVAudioPlayerNode?
    private var converter: PCMConverter?
    private var chunker = PCMChunker()
    private var configChangeObserver: NSObjectProtocol?
    private var configRestartTask: Task<Void, Never>?
    private let playbackLock = NSLock()
    private var playbackGeneration: UInt64 = 0
    private var _currentPlaybackRMS: Double = 0

    public var onChunk: ((Data) -> Void)?
    public var onRawBuffer: ((AVAudioPCMBuffer) -> Void)?
    public var onLevel: ((Double) -> Void)?
    /// Called after `AVAudioEngineConfigurationChange` when the engine restarted on the updated audio route.
    public var onConfigurationRecovered: (() -> Void)?
    /// Called if recovering from `AVAudioEngineConfigurationChange` failed so callers can surface the error and update state.
    public var onConfigurationError: ((Error) -> Void)?
    public private(set) var running = false
    /// Whether macOS Voice Processing IO (hardware AEC) is actively enabled on the running engine.
    public private(set) var voiceProcessingActive = false
    /// Enable Apple Voice Processing IO (AEC) when starting capture (default `true` for hands-free barge-in).
    public var enableVoiceProcessing: Bool = true
    /// Core Audio input device ID; `nil` = system default input.
    public var deviceID: UInt32?

    public var currentPlaybackRMS: Double {
        playbackLock.lock()
        defer { playbackLock.unlock() }
        return _currentPlaybackRMS
    }

    public init() {}

    public static var permission: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    public func start() throws {
        guard !running else { return }
        if enableVoiceProcessing {
            do {
                try buildAndStartEngine(useVoiceProcessing: true)
                return
            } catch {
                CtrlLogger.shared.warn("audio", "MicStreamer failed to start with VPIO AEC (\(error)); retrying without hardware AEC")
            }
        }
        try buildAndStartEngine(useVoiceProcessing: false)
    }

    private func buildAndStartEngine(useVoiceProcessing: Bool) throws {
        let eng = AVAudioEngine()
        // Touch mainMixerNode BEFORE enabling VoiceProcessingIO so macOS connects mainMixerNode -> outputNode
        // in standard stereo 48 kHz; otherwise kAUInitialize fails with -10875 on Apple Silicon VPIO.
        let _ = eng.mainMixerNode
        let input = eng.inputNode
        var vpActive = false

        if useVoiceProcessing {
            do {
                try input.setVoiceProcessingEnabled(true)
                // Disable Automatic Gain Control while keeping VPIO active (never set isVoiceProcessingBypassed=true
                // on macOS 26 VPIO, which mutes the input route at the system level).
                input.isVoiceProcessingAGCEnabled = false
                if #available(macOS 14.0, *) {
                    input.voiceProcessingOtherAudioDuckingConfiguration = AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                        enableAdvancedDucking: false,
                        duckingLevel: .min
                    )
                }
                vpActive = true
            } catch {
                CtrlLogger.shared.warn("audio", "VoiceProcessingIO AEC unavailable (\(error)); continuing without hardware AEC")
                vpActive = false
            }
        }

        if var id = deviceID, let unit = input.audioUnit {
            // CoreAudio AUHAL/VoiceProcessingIO input bus is ALWAYS element 1 (element 0 is output when VPIO is active!).
            let inputElement: AudioUnitElement = 1
            var outputBefore: AudioDeviceID = 0
            var outSize = UInt32(MemoryLayout<AudioDeviceID>.size)
            _ = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &outputBefore, &outSize)

            let status = AudioUnitSetProperty(
                unit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                inputElement,
                &id,
                UInt32(MemoryLayout<UInt32>.size)
            )
            if status != noErr {
                CtrlLogger.shared.warn("audio", "Failed to select input device \(id) on element 1 (OSStatus \(status)); falling back to default")
            } else {
                var verifyIn: AudioDeviceID = 0
                var inSize = UInt32(MemoryLayout<AudioDeviceID>.size)
                _ = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, inputElement, &verifyIn, &inSize)
                var verifyOut: AudioDeviceID = 0
                var outAfterSize = UInt32(MemoryLayout<AudioDeviceID>.size)
                _ = AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &verifyOut, &outAfterSize)
                if verifyIn != id {
                    CtrlLogger.shared.warn("audio", "Requested input device \(id) but CoreAudio element 1 reported \(verifyIn)")
                }
                if vpActive && outputBefore != 0 && verifyOut != outputBefore {
                    CtrlLogger.shared.warn("audio", "VPIO output element 0 changed from \(outputBefore) to \(verifyOut) during mic selection")
                }
            }
        }

        // Attach TTS playback chain on the same engine so VPIO receives the exact digital echo reference.
        let player = AVAudioPlayerNode()
        let pitch = AVAudioUnitTimePitch()
        eng.attach(player)
        eng.attach(pitch)
        eng.connect(player, to: pitch, format: Self.playbackFormat)
        eng.connect(pitch, to: eng.mainMixerNode, format: Self.playbackFormat)
        let cue = AVAudioPlayerNode()
        eng.attach(cue)
        eng.connect(cue, to: eng.mainMixerNode, format: Self.playbackFormat)

        let fmt = Self.tapFormat(hardware: input.inputFormat(forBus: 0), node: input.outputFormat(forBus: 0))
        converter = PCMConverter(from: fmt)
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { [weak self] buf, _ in
            self?.handle(buf)
        }
        do {
            try eng.start()
        } catch {
            input.removeTap(onBus: 0)
            eng.stop()
            throw error
        }

        if let oldObs = configChangeObserver {
            NotificationCenter.default.removeObserver(oldObs)
        }
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: eng,
            queue: nil
        ) { [weak self] _ in
            self?.scheduleConfigurationRecovery()
        }

        engine = eng
        playerNode = player
        timePitch = pitch
        cuePlayer = cue
        voiceProcessingActive = vpActive
        running = true
        CtrlLogger.shared.info("audio", "MicStreamer started (aec=\(vpActive), agc=\(input.isVoiceProcessingAGCEnabled), sampleRate=\(Int(fmt.sampleRate))Hz, ch=\(fmt.channelCount))")
    }

    /// Rebuilds the engine cleanly after a CoreAudio route/sample-rate change (e.g. AirPods or headphones connected).
    private func scheduleConfigurationRecovery() {
        configRestartTask?.cancel()
        configRestartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled, let self, self.running else { return }
            CtrlLogger.shared.info("audio", "AVAudioEngine configuration changed; rebuilding MicStreamer on updated route")
            self.teardownEngine(flushTail: false)
            do {
                try self.start()
                self.onConfigurationRecovered?()
            } catch {
                CtrlLogger.shared.error("audio", "MicStreamer recovery after route change failed: \(error)")
                self.onConfigurationError?(error)
            }
        }
    }

    public static func tapFormat(hardware: AVAudioFormat, node: AVAudioFormat) -> AVAudioFormat {
        hardware.sampleRate > 0 && hardware.channelCount > 0 ? hardware : node
    }

    /// Stops capture and returns any buffered final PCM tail synchronously so Push-to-Talk can deliver it
    /// to dictation before clearing `pttActive` (preventing end-of-clip bleed into the next capture).
    @discardableResult
    public func stop() -> Data? {
        configRestartTask?.cancel()
        configRestartTask = nil
        guard running else { return nil }
        return teardownEngine(flushTail: true)
    }

    @discardableResult
    private func teardownEngine(flushTail: Bool) -> Data? {
        stopPlayback()
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }
        if let eng = engine {
            eng.inputNode.removeTap(onBus: 0)
            eng.stop()
        }
        engine = nil
        playerNode = nil
        timePitch = nil
        cuePlayer = nil
        converter = nil
        voiceProcessingActive = false
        running = false
        return flushTail ? chunker.flush() : { _ = chunker.flush(); return nil }()
    }

    /// Plays WAV audio through the active VPIO `AVAudioEngine` so hardware AEC cancels speaker bleed
    /// directly from the microphone input. Returns `false` if the engine isn't running or decoding fails.
    public func playWAVData(_ data: Data, rate: Float, onFinished: @escaping @Sendable () -> Void) -> Bool {
        guard let player = playerNode, let pitch = timePitch else { return false }
        pitch.rate = min(max(rate, 0.5), 2.0)
        return play(data, on: player, onFinished: onFinished)
    }

    /// False while a device change has stopped the engine and it has yet to be rebuilt, when `running` is still true.
    public var engineRunning: Bool { engine?.isRunning ?? false }

    /// Plays a short WAV cue as `playWAVData` does, with lower latency and no speed control.
    public func playCue(_ data: Data, onFinished: @escaping @Sendable () -> Void) -> Bool {
        guard let player = cuePlayer else { return false }
        return play(data, on: player, onFinished: onFinished)
    }

    private func play(_ data: Data, on player: AVAudioPlayerNode, onFinished: @escaping @Sendable () -> Void) -> Bool {
        guard running, let eng = engine, eng.isRunning else { return false }
        guard let buffer = Self.decodeWAVToCanonicalFloatBuffer(data) else {
            return false
        }

        let rms = Self.floatBufferRMS(buffer)
        playbackLock.lock()
        playbackGeneration &+= 1
        let gen = playbackGeneration
        _currentPlaybackRMS = rms
        playbackLock.unlock()

        player.stop()
        player.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            self.playbackLock.lock()
            let isCurrent = (self.playbackGeneration == gen)
            if isCurrent {
                self._currentPlaybackRMS = 0
            }
            self.playbackLock.unlock()
            if isCurrent {
                onFinished()
            }
        }
        player.play()
        return true
    }

    /// Immediately stops any integrated VPIO TTS playback and invalidates pending completion callbacks.
    public func stopPlayback() {
        playbackLock.lock()
        playbackGeneration &+= 1
        _currentPlaybackRMS = 0
        playbackLock.unlock()
        playerNode?.stop()
        cuePlayer?.stop()
    }

    public func handle(_ buf: AVAudioPCMBuffer) {
        onRawBuffer?(buf)
        if converter == nil { converter = PCMConverter(from: buf.format) }
        guard let samples = converter?.convert(buf), !samples.isEmpty else { return }
        onLevel?(AudioLevel.level(samples))
        for c in chunker.push(samples) { onChunk?(c) }
    }

    /// Decodes a WAV file into `Self.playbackFormat` (24 kHz mono Float32) without hitting disk for standard PCM WAVs.
    private static func decodeWAVToCanonicalFloatBuffer(_ data: Data) -> AVAudioPCMBuffer? {
        if let direct = decodeUncompressedPCMWAV(data) {
            return convertToPlaybackFormat(direct)
        }
        // Fallback for non-standard WAV chunks via AVAudioFile on a temporary file.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ctrl-tts-\(UUID().uuidString).wav")
        do {
            try data.write(to: tmp)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let file = try AVAudioFile(forReading: tmp)
            let frameCount = AVAudioFrameCount(file.length)
            guard frameCount > 0,
                  let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frameCount) else {
                return nil
            }
            try file.read(into: buf)
            return convertToPlaybackFormat(buf)
        } catch {
            CtrlLogger.shared.warn("audio", "Failed to decode WAV for VPIO playback: \(error)")
            return nil
        }
    }

    /// Fast zero-disk RIFF WAV parser supporting uncompressed PCM16 (`audioFormat == 1`) and IEEE float32 (`audioFormat == 3`).
    private static func decodeUncompressedPCMWAV(_ data: Data) -> AVAudioPCMBuffer? {
        guard data.count >= 44 else { return nil }
        guard String(decoding: data[0..<4], as: UTF8.self) == "RIFF",
              String(decoding: data[8..<12], as: UTF8.self) == "WAVE" else { return nil }

        func readU16(_ offset: Int) -> UInt16 {
            UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
        }
        func readU32(_ offset: Int) -> UInt32 {
            UInt32(data[offset])
                | (UInt32(data[offset + 1]) << 8)
                | (UInt32(data[offset + 2]) << 16)
                | (UInt32(data[offset + 3]) << 24)
        }

        var audioFormat: UInt16 = 0
        var numChannels: UInt16 = 0
        var sampleRate: UInt32 = 0
        var bitsPerSample: UInt16 = 0
        var pcmRange: Range<Int>?

        var pos = 12
        while pos + 8 <= data.count {
            let chunkID = String(decoding: data[pos..<(pos + 4)], as: UTF8.self)
            let chunkSize = Int(readU32(pos + 4))
            let bodyStart = pos + 8
            let bodyEnd = min(data.count, bodyStart + chunkSize)
            if chunkID == "fmt " && chunkSize >= 16 && bodyStart + 16 <= data.count {
                audioFormat = readU16(bodyStart)
                numChannels = readU16(bodyStart + 2)
                sampleRate = readU32(bodyStart + 4)
                bitsPerSample = readU16(bodyStart + 14)
            } else if chunkID == "data" && bodyEnd > bodyStart {
                pcmRange = bodyStart..<bodyEnd
                break
            }
            pos = bodyStart + chunkSize + (chunkSize & 1)
        }

        guard let range = pcmRange,
              numChannels >= 1, numChannels <= 2,
              sampleRate >= 8000, sampleRate <= 96_000,
              (audioFormat == 1 && bitsPerSample == 16) || (audioFormat == 3 && bitsPerSample == 32) else {
            return nil
        }

        let bytesPerSample = Int(bitsPerSample / 8)
        let bytesPerFrame = bytesPerSample * Int(numChannels)
        let frameCount = range.count / bytesPerFrame
        guard frameCount > 0,
              let srcFormat = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: AVAudioChannelCount(numChannels)),
              let buffer = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: AVAudioFrameCount(frameCount)),
              let channelData = buffer.floatChannelData else {
            return nil
        }
        buffer.frameLength = AVAudioFrameCount(frameCount)

        let chCount = Int(numChannels)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.advanced(by: range.lowerBound) else { return }
            if audioFormat == 1 {
                let ptr = base.assumingMemoryBound(to: Int16.self)
                for f in 0..<frameCount {
                    for ch in 0..<chCount {
                        let sample = Int16(littleEndian: ptr[f * chCount + ch])
                        channelData[ch][f] = Float(sample) / 32768.0
                    }
                }
            } else {
                let ptr = base.assumingMemoryBound(to: UInt32.self)
                for f in 0..<frameCount {
                    for ch in 0..<chCount {
                        let bits = UInt32(littleEndian: ptr[f * chCount + ch])
                        channelData[ch][f] = Float(bitPattern: bits)
                    }
                }
            }
        }
        return buffer
    }

    private static func convertToPlaybackFormat(_ src: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if src.format.sampleRate == playbackFormat.sampleRate,
           src.format.channelCount == playbackFormat.channelCount,
           src.format.commonFormat == playbackFormat.commonFormat,
           src.format.isInterleaved == playbackFormat.isInterleaved {
            return src
        }
        guard let conv = AVAudioConverter(from: src.format, to: playbackFormat) else { return nil }
        let ratio = playbackFormat.sampleRate / src.format.sampleRate
        let outCap = AVAudioFrameCount(Double(src.frameLength) * ratio + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: playbackFormat, frameCapacity: outCap) else { return nil }

        final class OnceBox: @unchecked Sendable {
            var fed = false
            let buf: AVAudioPCMBuffer
            init(_ b: AVAudioPCMBuffer) { self.buf = b }
        }
        let box = OnceBox(src)
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if box.fed {
                status.pointee = .noDataNow
                return nil
            }
            box.fed = true
            status.pointee = .haveData
            return box.buf
        }
        guard err == nil, out.frameLength > 0 else { return nil }
        return out
    }

    private static func floatBufferRMS(_ buf: AVAudioPCMBuffer) -> Double {
        guard buf.frameLength > 0, let ch = buf.floatChannelData?[0] else { return 0 }
        let n = Int(buf.frameLength)
        var sum = 0.0
        for i in 0..<n {
            let v = Double(ch[i])
            sum += v * v
        }
        return (sum / Double(n)).squareRoot()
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
