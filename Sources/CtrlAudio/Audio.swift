import AudioToolbox
@preconcurrency import AVFoundation
import Synchronization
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

/// Collects converted microphone audio on the engine's tap thread until the main actor takes it.
final class MicAudioSink: @unchecked Sendable {
    private let lock = NSLock()
    private var converter: PCMConverter?
    private var chunker = PCMChunker()
    private var undelivered: [Data] = []
    private var closed = false
    private var reportedUnconvertible = false
    private var ready = false
    private var readyTaken = false
    private let onAudio: @Sendable (MicAudioSink) -> Void

    /// - Parameter onAudio: Called on any thread when the microphone became ready, or chunks available after there were none.
    init(onAudio: @escaping @Sendable (MicAudioSink) -> Void) {
        self.onAudio = onAudio
    }

    func receive(_ buf: AVAudioPCMBuffer) {
        lock.lock()
        guard !closed else {
            lock.unlock()
            return
        }
        if converter == nil { converter = PCMConverter(from: buf.format) }
        if converter == nil, !reportedUnconvertible {
            reportedUnconvertible = true
            CtrlLogger.shared.error("audio", "Cannot convert microphone audio from \(buf.format)")
        }
        let wasEmpty = undelivered.isEmpty
        var isNowReady = false
        if let samples = converter?.convert(buf) {
            undelivered += chunker.push(samples)
            isNowReady = !ready && samples.contains { $0 != 0 }
            if isNowReady { ready = true }
        }
        let becameAvailable = wasEmpty && !undelivered.isEmpty
        lock.unlock()
        if becameAvailable || isNowReady { onAudio(self) }
    }

    /// Reports that the microphone is ready ahead of its audio: a tap gathers 100 ms before passing any on.
    func becameReady() {
        lock.lock()
        let isNews = !closed && !ready
        if isNews { ready = true }
        lock.unlock()
        if isNews { onAudio(self) }
    }

    /// True once `becameReady()` was called or any sound arrived.
    var isReady: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ready
    }

    /// Returns `true` once, after the microphone became ready.
    func takeReady() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard ready, !readyTaken else { return false }
        readyTaken = true
        return true
    }

    func drain() -> [Data] {
        lock.lock()
        defer { lock.unlock() }
        let chunks = undelivered
        undelivered.removeAll(keepingCapacity: true)
        return chunks
    }

    /// Refuses further audio and returns everything not yet drained, oldest first.
    func close() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        closed = true
        var tail = Data()
        for chunk in undelivered { tail.append(chunk) }
        undelivered.removeAll()
        if let rest = chunker.flush() { tail.append(rest) }
        return tail.isEmpty ? nil : tail
    }
}

/// A running capture engine with ctrl's own playback on it. Creating one and tearing it down can each block for a long
/// time, so `MicStreamer` does both on its engine queue. In between, only the main actor uses it.
protocol MicEngine: AnyObject, Sendable {
    var isRunning: Bool { get }
    var voiceProcessingActive: Bool { get }
    var playbackRMS: Double { get }
    /// How much of the latest `playSpeech` has been played, from 0 to 1.
    var speechProgress: Double { get }
    func playSpeech(_ wav: Data, rate: Float, onFinished: @escaping @Sendable () -> Void) -> Bool
    func playCue(_ wav: Data, onFinished: @escaping @Sendable () -> Void) -> Bool
    func stopPlayback()
    func tearDown()
}

struct MicEngineOptions: Sendable {
    /// Core Audio input device ID; `nil` = system default input.
    var deviceID: UInt32?
    /// Enables Apple Voice Processing IO, whose hardware echo cancellation hands-free barge-in needs.
    var voiceProcessing: Bool
}

/// Starts an engine that feeds `sink`. `onConfigurationChange` is called on any thread when macOS stops the engine
/// because the audio route changed.
typealias MicEngineFactory = @Sendable (
    _ options: MicEngineOptions,
    _ sink: MicAudioSink,
    _ onConfigurationChange: @escaping @Sendable () -> Void
) throws -> any MicEngine

/// Microphone -> 24 kHz mono PCM16 chunks, with ctrl's speech played on the same engine so that hardware echo
/// cancellation removes it from the microphone stream.
///
/// macOS can take over a second to start the engine, so that happens on `engineQueue` and never holds up key events,
/// the kill switch, or the HUD.
@MainActor
public final class MicStreamer {
    private struct Capture {
        let engine: any MicEngine
        let sink: MicAudioSink
    }

    private final class StartRequest: @unchecked Sendable {
        private let lock = NSLock()
        private var _cancelled = false

        var cancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return _cancelled
        }

        func cancel() {
            lock.lock()
            _cancelled = true
            lock.unlock()
        }
    }

    public var onChunk: ((Data) -> Void)?
    /// Called once per started engine when its microphone can hear the user. Chunks of digital silence can come earlier:
    /// a Bluetooth headset sends them until its call link is up.
    public var onReady: (() -> Void)?
    /// Called after `AVAudioEngineConfigurationChange` when the engine restarted on the updated audio route.
    public var onConfigurationRecovered: (() -> Void)?
    /// Called if recovering from `AVAudioEngineConfigurationChange` failed so callers can surface the error and update state.
    public var onConfigurationError: ((Error) -> Void)?
    /// Core Audio input device ID used by the next `start()`; `nil` = system default input.
    public var deviceID: UInt32?

    private let makeEngine: MicEngineFactory
    private let engineQueue = DispatchQueue(label: "com.ctrl.mic-engine", qos: .userInitiated)
    private var capture: Capture?
    private var starting: (request: StartRequest, task: Task<Void, any Error>)?
    private var recovery: Task<Void, Never>?

    /// True once `start()` has finished and until `stop()`.
    public var running: Bool { capture != nil }
    /// False while a device change has stopped the engine and it has yet to be rebuilt, when `running` can still be true.
    public var engineRunning: Bool { capture?.engine.isRunning ?? false }
    /// Whether the running engine's microphone can hear the user, as `onReady` reports.
    public var isReady: Bool { capture?.sink.isReady ?? false }
    /// Whether macOS Voice Processing IO (hardware AEC) is actively enabled on the running engine.
    public var voiceProcessingActive: Bool { capture?.engine.voiceProcessingActive ?? false }
    public var currentPlaybackRMS: Double { capture?.engine.playbackRMS ?? 0 }
    /// How much of the latest `playWAVData` has been played, from 0 to 1.
    public var speechProgress: Double { capture?.engine.speechProgress ?? 0 }

    public convenience init() {
        self.init(makeEngine: { try VoiceMicEngine(options: $0, sink: $1, onConfigurationChange: $2) })
    }

    init(makeEngine: @escaping MicEngineFactory) {
        self.makeEngine = makeEngine
    }

    public nonisolated static var permission: AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    /// Returns once audio is being captured. A call made while another start is under way joins it.
    /// - Throws: `CancellationError` if `stop()` was called first, otherwise the reason the microphone could not start.
    public func start() async throws {
        guard capture == nil else { return }
        if let starting { return try await starting.task.value }
        let request = StartRequest()
        let deviceID = deviceID
        let task = Task { try await self.bringUp(request, deviceID: deviceID) }
        starting = (request, task)
        try await task.value
    }

    private func bringUp(_ request: StartRequest, deviceID: UInt32?) async throws {
        let sink = MicAudioSink { [weak self] sink in
            Task { @MainActor [weak self] in self?.deliver(from: sink) }
        }
        let onConfigurationChange: @Sendable () -> Void = { [weak self] in
            Task { @MainActor [weak self] in self?.recoverFromConfigurationChange(of: sink) }
        }
        let makeEngine = makeEngine
        let result: Result<any MicEngine, any Error> = await withCheckedContinuation { done in
            engineQueue.async {
                done.resume(returning: Result {
                    try Self.build(request, deviceID: deviceID) { try makeEngine($0, sink, onConfigurationChange) }
                })
            }
        }
        guard starting?.request === request else {
            switch result {
            case .success(let engine):
                release(Capture(engine: engine, sink: sink))
            case .failure(let error):
                if !(error is CancellationError) {
                    CtrlLogger.shared.warn("audio", "Microphone failed to start, after it was no longer wanted: \(error)")
                }
            }
            throw CancellationError()
        }
        starting = nil
        capture = Capture(engine: try result.get(), sink: sink)
        deliver(from: sink)
        // A device change before this point had no capture to recover yet.
        if !engineRunning { recoverFromConfigurationChange(of: sink) }
    }

    /// Runs on `engineQueue`. A start cancelled while waiting for the queue costs nothing, and one cancelled while the
    /// engine was starting leaves no microphone open.
    private nonisolated static func build(
        _ request: StartRequest,
        deviceID: UInt32?,
        make: (MicEngineOptions) throws -> any MicEngine
    ) throws -> any MicEngine {
        guard !request.cancelled else { throw CancellationError() }
        let engine: any MicEngine
        do {
            engine = try make(MicEngineOptions(deviceID: deviceID, voiceProcessing: true))
        } catch {
            guard !request.cancelled else { throw error }
            CtrlLogger.shared.warn("audio", "MicStreamer failed to start with VPIO AEC (\(error)); retrying without hardware AEC")
            engine = try make(MicEngineOptions(deviceID: deviceID, voiceProcessing: false))
        }
        guard !request.cancelled else {
            engine.tearDown()
            throw CancellationError()
        }
        return engine
    }

    private func deliver(from sink: MicAudioSink) {
        guard capture?.sink === sink else { return }
        if sink.takeReady() { onReady?() }
        for chunk in sink.drain() {
            guard capture?.sink === sink else { return }
            onChunk?(chunk)
        }
    }

    /// Stops capture, cancelling a start still under way, and returns the captured audio not yet passed to `onChunk` so
    /// Push-to-Talk can add it to the clip that is ending. The engine itself shuts down in the background.
    @discardableResult
    public func stop() -> Data? {
        recovery?.cancel()
        recovery = nil
        starting?.request.cancel()
        starting = nil
        guard let ending = capture else { return nil }
        capture = nil
        return release(ending)
    }

    /// Stops capture and waits for the engine to shut down, so quitting does not cut that short.
    public func stopBeforeQuit(timeoutSeconds: Double = 2) {
        stop()
        let idle = DispatchSemaphore(value: 0)
        engineQueue.async { idle.signal() }
        if idle.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            CtrlLogger.shared.warn("audio", "Quit while the audio engine was still busy after \(timeoutSeconds)s")
        }
    }

    @discardableResult
    private func release(_ capture: Capture) -> Data? {
        let tail = capture.sink.close()
        engineQueue.async { capture.engine.tearDown() }
        return tail
    }

    /// Rebuilds the engine after a CoreAudio route/sample-rate change (e.g. AirPods or headphones connected).
    private func recoverFromConfigurationChange(of sink: MicAudioSink) {
        guard capture?.sink === sink else { return }
        recovery?.cancel()
        recovery = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled, let self, let stopped = self.capture, stopped.sink === sink else { return }
            CtrlLogger.shared.info("audio", "AVAudioEngine configuration changed; rebuilding MicStreamer on updated route")
            self.capture = nil
            self.release(stopped)
            do {
                try await self.start()
                self.onConfigurationRecovered?()
            } catch is CancellationError {
                CtrlLogger.shared.info("audio", "MicStreamer was stopped while recovering from a route change")
            } catch {
                CtrlLogger.shared.error("audio", "MicStreamer recovery after route change failed: \(error)")
                self.onConfigurationError?(error)
            }
        }
    }

    /// Plays WAV audio through the capture engine so hardware AEC cancels speaker bleed directly from the microphone
    /// input. Returns `false` if the engine isn't running or decoding fails.
    public func playWAVData(_ data: Data, rate: Float, onFinished: @escaping @Sendable () -> Void) -> Bool {
        capture?.engine.playSpeech(data, rate: rate, onFinished: onFinished) ?? false
    }

    /// Plays a short WAV cue as `playWAVData` does, with lower latency and no speed control.
    public func playCue(_ data: Data, onFinished: @escaping @Sendable () -> Void) -> Bool {
        capture?.engine.playCue(data, onFinished: onFinished) ?? false
    }

    /// Immediately stops any integrated playback and invalidates pending completion callbacks.
    public func stopPlayback() {
        capture?.engine.stopPlayback()
    }
}

/// Watches the microphone audio an I/O audio unit renders and reports once when the microphone is ready: at its first
/// audio, or with `needsSound` at the first that is not digital silence.
final class MicReadyWatch: @unchecked Sendable {
    /// Element 1 is the microphone side of an I/O unit, and element 0 the speaker side.
    private static let microphoneBus: UInt32 = 1
    private static let callback: AURenderCallback = { context, flags, _, bus, _, audio in
        guard bus == microphoneBus, flags.pointee.contains(.unitRenderAction_PostRender),
              !flags.pointee.contains(.unitRenderAction_PostRenderError), let audio else { return noErr }
        Unmanaged<MicReadyWatch>.fromOpaque(context).takeUnretainedValue().rendered(audio)
        return noErr
    }

    /// Looks only at the first channel, the processed microphone. With voice processing on, the others can carry what the
    /// speakers are playing.
    static func hasSound(_ audio: UnsafePointer<AudioBufferList>) -> Bool {
        let first = audio.pointee.mBuffers
        guard audio.pointee.mNumberBuffers > 0, let data = first.mData else { return false }
        let samples = UnsafeRawBufferPointer(start: data, count: Int(first.mDataByteSize)).bindMemory(to: Float.self)
        return samples.contains { $0 != 0 }
    }

    private let seen = Atomic<Bool>(false)
    /// Hands the report off the realtime audio thread, which must not block or allocate.
    private let signal = DispatchSource.makeUserDataOrSource(queue: .global(qos: .userInteractive))
    private let unit: AudioUnit
    private let needsSound: Bool

    init?(unit: AudioUnit, needsSound: Bool, report: @escaping @Sendable () -> Void) {
        self.unit = unit
        self.needsSound = needsSound
        signal.setEventHandler(handler: report)
        signal.activate()
        let status = AudioUnitAddRenderNotify(unit, Self.callback, Unmanaged.passUnretained(self).toOpaque())
        guard status == noErr else {
            CtrlLogger.shared.warn("audio", "Cannot watch for the microphone to be ready (OSStatus \(status)); the ready chime will be later")
            signal.cancel()
            return nil
        }
    }

    func rendered(_ audio: UnsafePointer<AudioBufferList>) {
        guard !seen.load(ordering: .relaxed), !needsSound || Self.hasSound(audio),
              !seen.exchange(true, ordering: .relaxed) else { return }
        signal.or(data: 1)
    }

    /// Call after rendering stopped. The engine may have replaced its unit since, and then the watched one is gone.
    func detach(from current: AudioUnit?) {
        if current == unit {
            AudioUnitRemoveRenderNotify(unit, Self.callback, Unmanaged.passUnretained(self).toOpaque())
        }
        signal.cancel()
    }
}

/// `MicEngine` on `AVAudioEngine`: a microphone tap, macOS Voice Processing IO (hardware Acoustic Echo Cancellation), and
/// an `AVAudioPlayerNode` -> `AVAudioUnitTimePitch` playback chain on the same engine so TTS playback is directly
/// cancelled from the microphone stream for hands-free voice barge-in.
final class VoiceMicEngine: MicEngine, @unchecked Sendable {
    /// Fixed canonical playback format for integrated VPIO echo-cancelled TTS output (24 kHz mono, as Paradee produces).
    private static let playbackFormat = AVAudioFormat(
        standardFormatWithSampleRate: 24_000,
        channels: 1
    )!

    /// Released in `tearDown()` so that the engine, slow to dispose of, goes away on the queue that calls it.
    private var engine: AVAudioEngine?
    private let playerNode = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    /// Skips `timePitch`, whose 85 ms latency delays the end of every sound.
    private let cuePlayer = AVAudioPlayerNode()
    private var configChangeObserver: NSObjectProtocol?
    private var readyWatch: MicReadyWatch?
    private let playbackLock = NSLock()
    private var playbackGeneration: UInt64 = 0
    private var _playbackRMS: Double = 0
    private var speechFrames: AVAudioFrameCount = 0
    let voiceProcessingActive: Bool

    var playbackRMS: Double {
        playbackLock.lock()
        defer { playbackLock.unlock() }
        return _playbackRMS
    }

    var speechProgress: Double {
        guard speechFrames > 0, let rendered = playerNode.lastRenderTime,
              let time = playerNode.playerTime(forNodeTime: rendered) else { return 0 }
        return min(max(Double(time.sampleTime) / Double(speechFrames), 0), 1)
    }

    var isRunning: Bool { engine?.isRunning ?? false }

    init(
        options: MicEngineOptions,
        sink: MicAudioSink,
        onConfigurationChange: @escaping @Sendable () -> Void
    ) throws {
        let eng = AVAudioEngine()
        // Touch mainMixerNode BEFORE enabling VoiceProcessingIO so macOS connects mainMixerNode -> outputNode
        // in standard stereo 48 kHz; otherwise kAUInitialize fails with -10875 on Apple Silicon VPIO.
        let _ = eng.mainMixerNode
        let input = eng.inputNode
        var vpActive = false

        if options.voiceProcessing {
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

        var microphoneID = AudioDeviceCatalog.defaultInputDeviceID()
        if var id = options.deviceID, let unit = input.audioUnit {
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
                microphoneID = id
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
        eng.attach(playerNode)
        eng.attach(timePitch)
        eng.connect(playerNode, to: timePitch, format: Self.playbackFormat)
        eng.connect(timePitch, to: eng.mainMixerNode, format: Self.playbackFormat)
        eng.attach(cuePlayer)
        eng.connect(cuePlayer, to: eng.mainMixerNode, format: Self.playbackFormat)

        let fmt = Self.tapFormat(hardware: input.inputFormat(forBus: 0), node: input.outputFormat(forBus: 0))
        input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { buf, _ in
            sink.receive(buf)
        }
        voiceProcessingActive = vpActive
        if let unit = input.audioUnit {
            // The built-in microphone has no link to wait for, and making it prove itself with sound delays the chime 0.1 s.
            let builtIn = microphoneID.map(AudioDeviceCatalog.isBuiltIn) ?? false
            readyWatch = MicReadyWatch(unit: unit, needsSound: !builtIn) { sink.becameReady() }
        }
        do {
            try eng.start()
        } catch {
            input.removeTap(onBus: 0)
            eng.stop()
            readyWatch?.detach(from: input.audioUnit)
            throw error
        }
        engine = eng
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: eng,
            queue: nil
        ) { _ in
            onConfigurationChange()
        }
        CtrlLogger.shared.info("audio", "MicStreamer started (aec=\(vpActive), agc=\(input.isVoiceProcessingAGCEnabled), sampleRate=\(Int(fmt.sampleRate))Hz, ch=\(fmt.channelCount))")
    }

    private static func tapFormat(hardware: AVAudioFormat, node: AVAudioFormat) -> AVAudioFormat {
        hardware.sampleRate > 0 && hardware.channelCount > 0 ? hardware : node
    }

    func tearDown() {
        stopPlayback()
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }
        if let eng = engine {
            eng.inputNode.removeTap(onBus: 0)
            eng.stop()
            readyWatch?.detach(from: eng.inputNode.audioUnit)
            readyWatch = nil
        }
        engine = nil
    }

    func playSpeech(_ wav: Data, rate: Float, onFinished: @escaping @Sendable () -> Void) -> Bool {
        timePitch.rate = min(max(rate, 0.5), 2.0)
        return play(wav, on: playerNode, onFinished: onFinished)
    }

    func playCue(_ wav: Data, onFinished: @escaping @Sendable () -> Void) -> Bool {
        play(wav, on: cuePlayer, onFinished: onFinished)
    }

    private func play(_ data: Data, on player: AVAudioPlayerNode, onFinished: @escaping @Sendable () -> Void) -> Bool {
        guard isRunning else { return false }
        guard let buffer = Self.decodeWAVToCanonicalFloatBuffer(data) else {
            return false
        }
        if player === playerNode { speechFrames = buffer.frameLength }

        let rms = Self.floatBufferRMS(buffer)
        playbackLock.lock()
        playbackGeneration &+= 1
        let gen = playbackGeneration
        _playbackRMS = rms
        playbackLock.unlock()

        player.stop()
        player.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { [weak self] _ in
            guard let self else { return }
            self.playbackLock.lock()
            let isCurrent = (self.playbackGeneration == gen)
            if isCurrent {
                self._playbackRMS = 0
            }
            self.playbackLock.unlock()
            if isCurrent {
                onFinished()
            }
        }
        player.play()
        return true
    }

    func stopPlayback() {
        playbackLock.lock()
        playbackGeneration &+= 1
        _playbackRMS = 0
        playbackLock.unlock()
        playerNode.stop()
        cuePlayer.stop()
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
