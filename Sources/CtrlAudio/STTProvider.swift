import AVFoundation
import CtrlCore
import CtrlInference
import Foundation
import Speech

public struct STTResult: Equatable, Sendable {
    public var transcript: String
    public var elapsedMs: Double
    public var provider: String

    public init(transcript: String, elapsedMs: Double, provider: String) {
        self.transcript = transcript
        self.elapsedMs = elapsedMs
        self.provider = provider
    }
}

public enum STTError: Error, LocalizedError, CustomStringConvertible, Sendable {
    case unsupportedLocale(String)
    case assetUnavailable(String)
    case transcriptionFailed(String)

    public var errorDescription: String? { description }

    public var description: String {
        switch self {
        case .unsupportedLocale(let id): return "STT locale unsupported: \(id)"
        case .assetUnavailable(let detail): return "STT asset unavailable: \(detail)"
        case .transcriptionFailed(let detail): return "STT transcription failed: \(detail)"
        }
    }
}

/// Swappable Speech-to-Text provider protocol.
/// Default in v1 is `AppleDictationSTT` (macOS 26 ANE `DictationTranscriber`, ~28–68 ms post-EOS);
/// `SfnxSTTClient` remains available as an optional LAN backend.
public protocol STTProvider: Sendable {
    var name: String { get }
    func transcribe(audioFileURL: URL, hotwords: [String]) async throws -> STTResult
}

public struct STTLocaleOption: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { identifier }
    public let identifier: String
    public let displayName: String

    public init(identifier: String, displayName: String) {
        self.identifier = identifier
        self.displayName = displayName
    }
}

/// Native macOS 26 `DictationTranscriber` provider running on Apple Silicon Neural Engine
/// with dynamic `AnalysisContext.contextualStrings[.general]` hotword biasing (capped at 95 terms).
public final class AppleDictationSTT: STTProvider, Sendable {
    public static let maxContextualTerms = 95

    public let localeIdentifier: String
    public var name: String { "apple-dictation-ane" }

    public init(localeIdentifier: String = "en_US") {
        self.localeIdentifier = localeIdentifier
    }

    /// Queries the system's supported on-device `DictationTranscriber` locales sorted by display name.
    public static func supportedLocales() async -> [STTLocaleOption] {
        let locales = await DictationTranscriber.supportedLocales
        var seen = Set<String>()
        var options: [STTLocaleOption] = []
        for locale in locales {
            let id = locale.identifier
            guard seen.insert(id).inserted else { continue }
            let name = Locale.current.localizedString(forIdentifier: id) ?? id
            options.append(STTLocaleOption(identifier: id, displayName: name))
        }
        return options.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    /// Ensures the local Apple speech asset is installed before live dictation.
    public func ensureAssetsInstalled() async throws {
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: localeIdentifier)) else {
            throw STTError.unsupportedLocale(localeIdentifier)
        }
        let probe = DictationTranscriber(locale: locale, preset: .shortDictation)
        let status = await AssetInventory.status(forModules: [probe])
        if status == .supported {
            if let req = try await AssetInventory.assetInstallationRequest(supporting: [probe]) {
                try await req.downloadAndInstall()
            }
        } else if status == .unsupported {
            throw STTError.assetUnavailable("DictationTranscriber unsupported for \(locale.identifier)")
        }
    }

    public func transcribe(audioFileURL: URL, hotwords: [String] = []) async throws -> STTResult {
        guard let locale = await DictationTranscriber.supportedLocale(equivalentTo: Locale(identifier: localeIdentifier)) else {
            throw STTError.unsupportedLocale(localeIdentifier)
        }
        let mod = DictationTranscriber(locale: locale, preset: .shortDictation)
        let opts = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .processLifetime)
        let ctx = Self.makeAnalysisContext(hotwords: hotwords)
        let audioFile = try AVAudioFile(forReading: audioFileURL)

        let t0 = DispatchTime.now().uptimeNanoseconds
        let analyzer = try await SpeechAnalyzer(
            inputAudioFile: audioFile,
            modules: [mod],
            options: opts,
            analysisContext: ctx,
            finishAfterFile: true
        )
        var finals: [String] = []
        var latest = ""
        for try await r in mod.results {
            let s = String(r.text.characters)
            if r.isFinal {
                finals.append(s)
            } else if !s.isEmpty {
                latest = s
            }
        }
        _ = analyzer
        let elapsedMs = (Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000.0 * 10).rounded() / 10
        let transcript = (finals.isEmpty ? latest : finals.joined(separator: " "))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return STTResult(transcript: transcript, elapsedMs: elapsedMs, provider: name)
    }

    public static func makeAnalysisContext(hotwords: [String]) -> AnalysisContext {
        let ctx = AnalysisContext()
        var seen = Set<String>()
        var deduped: [String] = []
        for raw in hotwords {
            let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty else { continue }
            if seen.insert(term.lowercased()).inserted {
                deduped.append(term)
                if deduped.count >= maxContextualTerms { break }
            }
        }
        if !deduped.isEmpty {
            ctx.contextualStrings[.general] = deduped
        }
        return ctx
    }
}

/// Backward-compatible alias for `OpenAISTTClient`.
public typealias SfnxSTTClient = OpenAISTTClient

/// Optional OpenAI-compatible `/v1/audio/transcriptions` STT backend (local/LAN or cloud).
public final class OpenAISTTClient: STTProvider, @unchecked Sendable {
    public let baseURL: URL
    public let apiKey: String?
    public let model: String
    public let timeoutSeconds: TimeInterval
    public let session: URLSession
    public var name: String { "openai-stt(\(model))" }

    public init(
        baseURL: URL = Ctrl.defaultServerURL,
        apiKey: String? = nil,
        model: String = "whisper-1",
        timeoutSeconds: TimeInterval = 15,
        sessionConfiguration: URLSessionConfiguration? = nil
    ) {
        self.baseURL = baseURL
        self.apiKey = APIEndpointAuth.normalizedAPIKey(apiKey)
        self.model = model
        self.timeoutSeconds = timeoutSeconds
        self.session = URLSession(configuration: sessionConfiguration ?? OpenAIClient.makeSessionConfiguration(for: baseURL))
    }

    public func transcribe(audioFileURL: URL, hotwords: [String] = []) async throws -> STTResult {
        let audioData = try Data(contentsOf: audioFileURL)
        let boundary = "ctrl-stt-\(UUID().uuidString)"
        var body = Data()

        func addField(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }

        addField("model", model)
        if !hotwords.isEmpty {
            addField("prompt", hotwords.prefix(60).joined(separator: ", "))
        }
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"\(audioFileURL.lastPathComponent)\"\r\n".utf8))
        body.append(Data("Content-Type: audio/wav\r\n\r\n".utf8))
        body.append(audioData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var req = URLRequest(url: baseURL.appendingPathComponent("audio/transcriptions"), timeoutInterval: timeoutSeconds)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if let apiKey {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = body

        let t0 = DispatchTime.now().uptimeNanoseconds
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? -1
            throw InferenceError.httpStatus(code, String(decoding: data, as: UTF8.self))
        }
        struct ResponsePayload: Decodable { let text: String }
        let decoded = try JSONDecoder().decode(ResponsePayload.self, from: data)
        let elapsedMs = (Double(DispatchTime.now().uptimeNanoseconds &- t0) / 1_000_000.0 * 10).rounded() / 10
        return STTResult(
            transcript: decoded.text.trimmingCharacters(in: .whitespacesAndNewlines),
            elapsedMs: elapsedMs,
            provider: name
        )
    }
}
