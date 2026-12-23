import AudioToolbox
@preconcurrency import AVFoundation
import CtrlCore
import Foundation
import Speech

/// Live streaming dictation session backed by macOS 26 `DictationTranscriber` (`.progressiveShortDictation`)
/// running on Apple Silicon Neural Engine with dynamic ≤95-term `AnalysisContext.contextualStrings`.
///
/// Accepts live microphone `AVAudioPCMBuffer`s via `append(_:)`, streams partial transcripts immediately
/// to the UI callback, and finalizes cleanly on `finish()` (~28–68 ms post-EOS).
public final class StreamingDictationSession: @unchecked Sendable {
    private let localeIdentifier: String
    private let hotwords: [String]
    private let onPartial: @Sendable (String, Bool) -> Void

    private let lock = NSLock()
    private var analyzer: SpeechAnalyzer?
    private var continuation: AsyncStream<AnalyzerInput>.Continuation?
    private var targetFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var converterInputFormat: AVAudioFormat?
    private var readerTask: Task<(String, Double), Error>?
    private var finished = false

    public init(
        localeIdentifier: String = "en_US",
        hotwords: [String] = [],
        onPartial: @escaping @Sendable (String, Bool) -> Void = { _, _ in }
    ) {
        self.localeIdentifier = localeIdentifier
        self.hotwords = hotwords
        self.onPartial = onPartial
    }

    public func start() async throws {
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: localeIdentifier)) else {
            throw STTError.unsupportedLocale(localeIdentifier)
        }
        let mod = DictationTranscriber(locale: locale, preset: .progressiveShortDictation)
        let opts = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .processLifetime)
        guard let fmt = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [mod]) else {
            throw STTError.assetUnavailable("No compatible audio format for DictationTranscriber")
        }

        let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
        let ctx = AppleDictationSTT.makeAnalysisContext(hotwords: hotwords)
        let analyzer = SpeechAnalyzer(inputSequence: stream, modules: [mod], options: opts, analysisContext: ctx)
        try await analyzer.prepareToAnalyze(in: fmt)

        let partialCb = self.onPartial
        let reader = Task<(String, Double), Error> {
            var finals: [String] = []
            var latestVolatile = ""
            for try await result in mod.results {
                let text = String(result.text.characters)
                if result.isFinal {
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        finals.append(text)
                    }
                    latestVolatile = ""
                    let combined = finals.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                    partialCb(combined, true)
                } else if !text.isEmpty {
                    latestVolatile = text
                    let combined = (finals + [latestVolatile]).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                    partialCb(combined, false)
                }
            }
            let doneNanos = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0
            let full = (finals.isEmpty ? latestVolatile : (finals + (latestVolatile.isEmpty ? [] : [latestVolatile])).joined(separator: " "))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (full, doneNanos)
        }

        lock.withLock {
            self.analyzer = analyzer
            self.continuation = cont
            self.targetFormat = fmt
            self.readerTask = reader
            self.finished = false
        }
    }

    /// Feeds one live microphone `AVAudioPCMBuffer` into the streaming SpeechAnalyzer.
    /// Converts formats cleanly on the audio tap thread and preserves the discrete-mic `channelMap` fix.
    public func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        guard !finished, let cont = continuation, let dstFormat = targetFormat else {
            lock.unlock()
            return
        }
        let converted = convertBufferLocked(buffer, to: dstFormat)
        lock.unlock()

        if let converted {
            cont.yield(AnalyzerInput(buffer: converted))
        }
    }

    /// Cancels and tears down the session cleanly (e.g. chord abort or Esc cancel).
    public func cancel() {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        let reader = readerTask
        continuation = nil
        readerTask = nil
        analyzer = nil
        lock.unlock()

        cont?.finish()
        reader?.cancel()
    }

    /// Signals end-of-speech, finalizes `DictationTranscriber`, and returns the final transcript + post-EOS ms.
    public func finish() async throws -> STTResult {
        let eosMs = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0
        let taken: (AsyncStream<AnalyzerInput>.Continuation?, SpeechAnalyzer?, Task<(String, Double), Error>?)? = lock.withLock {
            guard !finished else { return nil }
            finished = true
            let out = (continuation, analyzer, readerTask)
            continuation = nil
            analyzer = nil
            readerTask = nil
            return out
        }
        guard let (cont, activeAnalyzer, reader) = taken else {
            return STTResult(transcript: "", elapsedMs: 0, provider: "apple-dictation-ane")
        }

        cont?.finish()
        if let activeAnalyzer {
            try await activeAnalyzer.finalizeAndFinishThroughEndOfInput()
        }
        guard let reader else {
            return STTResult(transcript: "", elapsedMs: 0, provider: "apple-dictation-ane")
        }
        let (transcript, doneMs) = try await reader.value
        let postEOS = (max(0, doneMs - eosMs) * 10).rounded() / 10
        return STTResult(transcript: transcript, elapsedMs: postEOS, provider: "apple-dictation-ane")
    }

    private func convertBufferLocked(_ src: AVAudioPCMBuffer, to dstFormat: AVAudioFormat) -> AVAudioPCMBuffer? {
        if src.format == dstFormat {
            // Copy so caller buffer reuse never mutates queued AnalyzerInput data.
            guard let copy = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: src.frameLength) else { return nil }
            copy.frameLength = src.frameLength
            if let s = src.floatChannelData, let d = copy.floatChannelData {
                for ch in 0..<Int(dstFormat.channelCount) {
                    memcpy(d[ch], s[ch], Int(src.frameLength) * MemoryLayout<Float>.size)
                }
                return copy
            }
            if let s = src.int16ChannelData, let d = copy.int16ChannelData {
                let mult = dstFormat.isInterleaved ? Int(dstFormat.channelCount) : 1
                let channels = dstFormat.isInterleaved ? 1 : Int(dstFormat.channelCount)
                for ch in 0..<channels {
                    memcpy(d[ch], s[ch], Int(src.frameLength) * mult * MemoryLayout<Int16>.size)
                }
                return copy
            }
            return src
        }

        if converter == nil || converterInputFormat != src.format {
            guard let c = AVAudioConverter(from: src.format, to: dstFormat) else { return nil }
            if src.format.channelCount > 1,
               src.format.channelLayout?.layoutTag == (kAudioChannelLayoutTag_DiscreteInOrder | src.format.channelCount) {
                c.channelMap = [0]
            }
            converter = c
            converterInputFormat = src.format
        }
        guard let conv = converter else { return nil }
        let ratio = dstFormat.sampleRate / src.format.sampleRate
        let cap = AVAudioFrameCount(Double(src.frameLength) * ratio + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: dstFormat, frameCapacity: cap) else { return nil }

        final class OneShot: @unchecked Sendable {
            var fed = false
            let buf: AVAudioPCMBuffer
            init(_ buf: AVAudioPCMBuffer) { self.buf = buf }
        }
        let state = OneShot(src)
        var err: NSError?
        conv.convert(to: out, error: &err) { _, status in
            if state.fed {
                status.pointee = .noDataNow
                return nil
            }
            state.fed = true
            status.pointee = .haveData
            return state.buf
        }
        return (err == nil && out.frameLength > 0) ? out : nil
    }
}

/// Encodes raw 16-bit little-endian mono PCM into a standard RIFF WAV container (for `sfnx` STT uploads and trial recordings).
public enum WAVEncoder {
    public static func encodePCM16Mono(_ pcmData: Data, sampleRate: UInt32 = 24_000) -> Data {
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = numChannels * (bitsPerSample / 8)
        let dataSize = UInt32(pcmData.count)
        let riffSize = 36 + dataSize

        var wav = Data(capacity: 44 + pcmData.count)
        wav.append(contentsOf: "RIFF".utf8)
        wav.appendLE(riffSize)
        wav.append(contentsOf: "WAVE".utf8)
        wav.append(contentsOf: "fmt ".utf8)
        wav.appendLE(UInt32(16)) // PCM chunk size
        wav.appendLE(UInt16(1))  // PCM format
        wav.appendLE(numChannels)
        wav.appendLE(sampleRate)
        wav.appendLE(byteRate)
        wav.appendLE(blockAlign)
        wav.appendLE(bitsPerSample)
        wav.append(contentsOf: "data".utf8)
        wav.appendLE(dataSize)
        wav.append(pcmData)
        return wav
    }
}

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
}
