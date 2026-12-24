import AVFoundation
import CtrlCore
import Darwin
import Foundation

public struct TTSVoiceOption: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { identifier }
    public let identifier: String
    public let name: String
    public let language: String
    public let qualityRank: Int
    public let qualityLabel: String

    public var displayName: String {
        let lang = Locale.current.localizedString(forIdentifier: language) ?? language
        return qualityLabel.isEmpty ? "\(name) — \(lang)" : "\(name) (\(qualityLabel)) — \(lang)"
    }

    public init(identifier: String, name: String, language: String, qualityRank: Int, qualityLabel: String) {
        self.identifier = identifier
        self.name = name
        self.language = language
        self.qualityRank = qualityRank
        self.qualityLabel = qualityLabel
    }
}

public struct PocketTTSVariant: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { language }
    public let language: String
    public let label: String

    public static let all: [PocketTTSVariant] = [
        PocketTTSVariant(language: "english_18m_2026-10", label: "English 18M (Fast, Recommended)"),
        PocketTTSVariant(language: "english_18m_refl_2026-10", label: "English 18M (Reward-Tuned)"),
        PocketTTSVariant(language: "english_7m_2026-10", label: "English 7M (Tiny)"),
        PocketTTSVariant(language: "english", label: "English 100M (Full)"),
    ]
}

/// Native macOS TTS engine supporting:
/// 1. Local managed Kyutai **Pocket TTS** (`pocket-tts serve` on `127.0.0.1:18421`, ~260 ms CPU synthesis, 18M–100M),
/// 2. Built-in macOS `AVSpeechSynthesizer` (Premium / Enhanced voices),
/// 3. Optional OpenAI-compatible `/v1/audio/speech` server.
///
/// Uses a strict FIFO synthesis queue + pipelined `AVAudioPlayer` (with pitch-preserving `enableRate`)
/// so streamed sentences play in exact order with zero gaps, instant barge-in, and echo-tail gating.
@MainActor
public final class SpeechSpeaker: NSObject {
    public static let pocketTTSVoices: [String] = [
        "mary", "alba", "anna", "vera", "jane", "eve",
        "fantine", "cosette", "eponine", "azelma",
        "marius", "javert", "jean", "charles", "paul", "george", "michael",
    ]

    public static let defaultPocketPort = 18421
    private var pocketPort: Int = defaultPocketPort
    private var pocketBaseURL: URL { URL(string: "http://127.0.0.1:\(pocketPort)")! }

    public private(set) var isSpeaking: Bool = false
    /// Monotonic uptime timestamp (`ProcessInfo.processInfo.systemUptime`) when speech last ended,
    /// used by Live VAD to ignore brief acoustic speaker tail after speech finishes.
    public private(set) var lastSpeechEndedUptime: Double = 0
    public private(set) var backendStatus: String?
    public var onSpeakingStateChanged: ((Bool) -> Void)?
    public var onStatusChanged: ((String?) -> Void)?
    /// Called when TTS synthesis or playback fails for a non-cancelled utterance so callers can display the text instead of dropping it silently.
    public var onSpeechFailed: ((_ text: String, _ reason: String) -> Void)?

    /// Optional VPIO-coupled playback engine (e.g. `MicStreamer`) so TTS audio routes through the
    /// same `AVAudioEngine` as the microphone for hardware Acoustic Echo Cancellation during barge-in.
    public var playIntegratedWAV: ((Data, Float, @escaping @Sendable () -> Void) -> Bool)?
    public var stopIntegratedPlayback: (() -> Void)?
    public var integratedPlaybackRMS: (() -> Double)?

    /// True ONLY when the active audio is playing through the VPIO-integrated `AVAudioEngine`
    /// (false for Apple `AVSpeechSynthesizer` and standalone `AVAudioPlayer` fallback).
    public var isPlayingIntegratedVPIO: Bool { playingIntegrated }

    /// True while any utterance is queued, synthesizing, or actively playing.
    public var hasPendingSpeech: Bool {
        !pendingRequests.isEmpty || synthesizingInFlight || !audioQueue.isEmpty ||
            audioPlayer != nil || playingIntegrated || pendingAppleUtterances > 0 || synthesizer.isSpeaking
    }

    /// Current playback RMS amplitude (`0...1`) used as an additional reference for barge-in detection.
    public var currentOutputRMS: Double {
        if playingIntegrated {
            return integratedPlaybackRMS?() ?? 0
        }
        return 0
    }

    /// Optional resolver returning the Bearer API key for `.openAICompatible` `/v1/audio/speech` requests.
    public var resolveOpenAITTSAPIKey: ((CtrlConfig) -> String?)?

    private let synthesizer = AVSpeechSynthesizer()
    private var audioPlayer: AVAudioPlayer?
    private var playingIntegrated: Bool = false
    private var synthesizingInFlight: Bool = false
    private var audioQueue: [(data: Data, rate: Float, text: String)] = []
    private var pendingRequests: [(gen: UInt64, text: String, config: CtrlConfig)] = []
    private var workerTask: Task<Void, Never>?
    private var pendingAppleUtterances: Int = 0
    private var generation: UInt64 = 0

    // Managed local `pocket-tts serve` child process
    private var pocketProcess: Process?
    private var pocketRunningLanguage: String?
    private var pocketDefaultVoice: String?
    private var pocketBootTask: Task<Bool, Never>?
    private var pocketConfirmedHealthy: Bool = false

    private let lanSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.timeoutIntervalForRequest = 20
        return URLSession(configuration: cfg)
    }()

    private let remoteSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 20
        return URLSession(configuration: cfg)
    }()

    public override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Returns true while speaking OR within `cooldownSeconds` of finishing (prevents Live VAD echo triggers).
    public func isWithinEchoGuard(cooldownSeconds: Double = 0.35) -> Bool {
        if isSpeaking { return true }
        guard lastSpeechEndedUptime > 0 else { return false }
        return (ProcessInfo.processInfo.systemUptime - lastSpeechEndedUptime) < cooldownSeconds
    }

    // MARK: - Pocket TTS Managed Local Server Lifecycle

    /// Pre-warms `pocket-tts serve` in the background when Pocket TTS is active so first reply speaks immediately.
    public func prepareBackend(for config: CtrlConfig) {
        guard config.ttsEnabled && config.ttsBackend == .pocketTTS else {
            stopPocketServer()
            setStatus(nil)
            return
        }
        _ = ensurePocketServerReady(language: config.ttsPocketLanguage, defaultVoice: config.ttsPocketVoice)
    }

    /// Shuts down the managed `pocket-tts` subprocess cleanly (call on app termination).
    public func shutdown() {
        stop()
        stopPocketServer()
    }

    private func ensurePocketServerReady(language: String, defaultVoice: String) -> Task<Bool, Never> {
        if let proc = pocketProcess, proc.isRunning, pocketRunningLanguage == language {
            if pocketConfirmedHealthy {
                return Task { true }
            }
            if let existing = pocketBootTask {
                return existing
            }
            // Previous startup timed out (e.g. slow first download) while the server kept loading:
            // re-probe `/health` on OUR port instead of staying permanently disabled!
            let port = pocketPort
            let recheck = startPocketHealthPoll(proc: proc, port: port, language: language, defaultVoice: defaultVoice, timeoutSeconds: 15)
            pocketBootTask = recheck
            return recheck
        }

        // Language changed or process exited: tear down the full process tree cleanly before relaunching.
        stopPocketServer()

        guard let uvxPath = Self.resolveUVXPath() else {
            let msg = "Pocket TTS requires `uvx` (install uv via Homebrew: brew install uv)."
            CtrlLogger.shared.error("tts", msg)
            setStatus(msg)
            return Task { false }
        }

        // Pick a guaranteed-free loopback port (preferring 18421) so `/health` can NEVER match a leftover server.
        let chosenPort = Self.chooseFreeLoopbackPort(preferred: Self.defaultPocketPort)
        pocketPort = chosenPort

        setStatus("Starting Pocket TTS (\(language))…")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: uvxPath)
        proc.arguments = [
            "--python", "3.12",
            "pocket-tts", "serve",
            "--host", "127.0.0.1",
            "--port", "\(chosenPort)",
            "--language", language,
            "--default-voice", defaultVoice,
        ]
        var env = ProcessInfo.processInfo.environment
        let extraPath = "/opt/homebrew/bin:/usr/local/bin:\(NSHomeDirectory())/.local/bin"
        env["PATH"] = extraPath + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        proc.environment = env

        let stderrPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = stderrPipe
        proc.terminationHandler = { [weak self] terminated in
            Task { @MainActor [weak self] in
                guard let self, self.pocketProcess === terminated else { return }
                self.pocketProcess = nil
                self.pocketRunningLanguage = nil
                self.pocketBootTask = nil
                self.pocketConfirmedHealthy = false
                if terminated.terminationStatus != 0 && terminated.terminationReason == .exit {
                    let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                    let snippet = String(decoding: errData, as: UTF8.self)
                        .split(separator: "\n")
                        .suffix(3)
                        .joined(separator: " | ")
                    CtrlLogger.shared.error("tts", "pocket-tts exited (\(terminated.terminationStatus)): \(snippet)")
                    self.setStatus("Pocket TTS stopped (\(terminated.terminationStatus))")
                }
            }
        }

        do {
            try proc.run()
        } catch {
            let msg = "Failed to launch Pocket TTS: \(error.localizedDescription)"
            CtrlLogger.shared.error("tts", msg)
            setStatus(msg)
            return Task { false }
        }

        pocketProcess = proc
        pocketRunningLanguage = language
        pocketDefaultVoice = defaultVoice
        pocketConfirmedHealthy = false

        let boot = startPocketHealthPoll(proc: proc, port: chosenPort, language: language, defaultVoice: defaultVoice, timeoutSeconds: 60)
        pocketBootTask = boot
        return boot
    }

    private func startPocketHealthPoll(
        proc: Process,
        port: Int,
        language: String,
        defaultVoice: String,
        timeoutSeconds: TimeInterval
    ) -> Task<Bool, Never> {
        let healthURL = URL(string: "http://127.0.0.1:\(port)/health")!
        return Task<Bool, Never> { [weak self] in
            let deadline = Date().addingTimeInterval(timeoutSeconds)
            while Date() < deadline && !Task.isCancelled {
                guard let self else { return false }
                if self.pocketProcess !== proc || !proc.isRunning {
                    self.pocketBootTask = nil
                    return false
                }
                do {
                    let (_, resp) = try await self.lanSession.data(from: healthURL)
                    if let http = resp as? HTTPURLResponse, http.statusCode == 200, proc.isRunning {
                        self.pocketConfirmedHealthy = true
                        self.pocketBootTask = nil
                        CtrlLogger.shared.info("tts", "Pocket TTS ready on 127.0.0.1:\(port) (\(language), voice=\(defaultVoice))")
                        self.setStatus("Ready (\(language))")
                        return true
                    }
                } catch {
                    // Still booting / loading weights
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            if let self, self.pocketProcess === proc {
                // Clear failed boot task so subsequent turns can re-check `/health` once slow downloads finish!
                self.pocketBootTask = nil
                CtrlLogger.shared.warn("tts", "Pocket TTS still starting after \(Int(timeoutSeconds))s on port \(port); will retry health check on next reply")
                self.setStatus("Pocket TTS still loading…")
            }
            return false
        }
    }

    private func stopPocketServer() {
        pocketBootTask?.cancel()
        pocketBootTask = nil
        pocketConfirmedHealthy = false
        if let proc = pocketProcess {
            let pid = proc.processIdentifier
            pocketProcess = nil
            pocketRunningLanguage = nil
            pocketDefaultVoice = nil
            if proc.isRunning {
                Self.terminateProcessTree(rootPID: pid)
            }
        }
    }

    /// Picks `preferred` if unbound on `127.0.0.1`, else asks the kernel for a guaranteed-free ephemeral port.
    private static func chooseFreeLoopbackPort(preferred: Int) -> Int {
        func tryBind(_ port: UInt16) -> Int? {
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            defer { Darwin.close(fd) }
            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bound = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0 else { return nil }
            var assigned = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let got = withUnsafeMutablePointer(to: &assigned) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.getsockname(fd, sa, &len)
                }
            }
            guard got == 0 else { return nil }
            return Int(UInt16(bigEndian: assigned.sin_port))
        }
        if let p = tryBind(UInt16(preferred)) { return p }
        if let p = tryBind(0) { return p }
        return preferred
    }

    /// Cleanly terminates `uvx` and any child `python pocket-tts` processes so no orphaned server holds a port.
    /// Note: on macOS Darwin, `proc_listchildpids` returns the NUMBER of PIDs (NOT bytes!).
    private static func terminateProcessTree(rootPID: pid_t) {
        guard rootPID > 0 else { return }
        var visited = Set<pid_t>()
        func collectDescendants(of pid: pid_t) -> [pid_t] {
            guard visited.insert(pid).inserted else { return [] }
            var buf = [pid_t](repeating: 0, count: 128)
            let returned = proc_listchildpids(pid, &buf, Int32(buf.count * MemoryLayout<pid_t>.size))
            guard returned > 0 else { return [] }
            let count = min(Int(returned), buf.count)
            var all: [pid_t] = []
            for child in buf.prefix(count) where child > 0 && child != pid {
                all.append(contentsOf: collectDescendants(of: child))
                all.append(child)
            }
            return all
        }
        let targets = collectDescendants(of: rootPID) + [rootPID]
        for pid in targets {
            _ = Darwin.kill(pid, SIGTERM)
        }
        let deadline = Date().addingTimeInterval(0.4)
        while Date() < deadline {
            if targets.allSatisfy({ Darwin.kill($0, 0) != 0 }) {
                return
            }
            usleep(20_000)
        }
        for pid in targets where Darwin.kill(pid, 0) == 0 {
            _ = Darwin.kill(pid, SIGKILL)
        }
    }

    private static func resolveUVXPath() -> String? {
        let candidates = [
            "/opt/homebrew/bin/uvx",
            "/usr/local/bin/uvx",
            NSHomeDirectory() + "/.local/bin/uvx",
            "/usr/bin/uvx",
        ]
        let fm = FileManager.default
        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    // MARK: - Voice Discovery (macOS Built-in)

    /// Lists installed macOS speech voices sorted by quality (Premium → Enhanced → Default) and name.
    public static func availableAppleVoices(preferredLocaleIdentifier: String = "en_US") -> [TTSVoiceOption] {
        let preferredLang = preferredLocaleIdentifier
            .replacingOccurrences(of: "_", with: "-")
            .split(separator: "-")
            .first
            .map { String($0).lowercased() } ?? "en"

        let options: [TTSVoiceOption] = AVSpeechSynthesisVoice.speechVoices().compactMap { voice in
            if voice.voiceTraits.contains(.isNoveltyVoice) { return nil }
            let (rank, label): (Int, String)
            switch voice.quality {
            case .premium: (rank, label) = (3, "Premium")
            case .enhanced: (rank, label) = (2, "Enhanced")
            default: (rank, label) = (1, "")
            }
            return TTSVoiceOption(
                identifier: voice.identifier,
                name: voice.name,
                language: voice.language,
                qualityRank: rank,
                qualityLabel: label
            )
        }

        return options.sorted { a, b in
            let aMatches = a.language.lowercased().hasPrefix(preferredLang)
            let bMatches = b.language.lowercased().hasPrefix(preferredLang)
            if aMatches != bMatches { return aMatches }
            if a.qualityRank != b.qualityRank { return a.qualityRank > b.qualityRank }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    /// Picks the highest-quality installed macOS voice for `localeIdentifier` when user selects "Auto".
    public static func bestInstalledAppleVoice(for localeIdentifier: String) -> AVSpeechSynthesisVoice? {
        let normalized = localeIdentifier.replacingOccurrences(of: "_", with: "-").lowercased()
        let langPrefix = normalized.split(separator: "-").first.map(String.init) ?? "en"
        let preferredNames = ["zoe", "ava", "evan", "nathan", "nicky", "siri", "stephanie", "daniel", "samantha"]

        let all = AVSpeechSynthesisVoice.speechVoices().filter { !$0.voiceTraits.contains(.isNoveltyVoice) }
        let matchingLang = all.filter { $0.language.lowercased().hasPrefix(langPrefix) }
        let pool = matchingLang.isEmpty ? all : matchingLang

        return pool.max { a, b in
            let qa = qualityScore(a.quality)
            let qb = qualityScore(b.quality)
            if qa != qb { return qa < qb }
            let exactA = a.language.lowercased() == normalized
            let exactB = b.language.lowercased() == normalized
            if exactA != exactB { return !exactA && exactB }
            let rankA = preferredNames.firstIndex(of: a.name.lowercased()) ?? Int.max
            let rankB = preferredNames.firstIndex(of: b.name.lowercased()) ?? Int.max
            if rankA != rankB { return rankA > rankB }
            return a.name > b.name
        } ?? AVSpeechSynthesisVoice(language: localeIdentifier.replacingOccurrences(of: "_", with: "-"))
    }

    private static func qualityScore(_ q: AVSpeechSynthesisVoiceQuality) -> Int {
        switch q {
        case .premium: return 3
        case .enhanced: return 2
        default: return 1
        }
    }

    // MARK: - Enqueue & Barge-In Stop

    /// Enqueues one clean spoken sentence in strict FIFO order using the active `CtrlConfig`.
    public func speakSentence(_ sentence: String, config: CtrlConfig) {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        switch config.ttsBackend {
        case .appleSystem:
            speakApple(trimmed, config: config)
        case .pocketTTS, .openAICompatible:
            pendingRequests.append((generation, trimmed, config))
            markSpeakingStarted()
            startWorkerIfNeeded()
        }
    }

    /// Stops all active and queued speech immediately (barge-in on user speech, PTT, Esc, or new turn).
    /// Pass `skipEchoCooldown: true` on active voice barge-in so Live VAD captures the interrupting utterance immediately.
    public func stop(skipEchoCooldown: Bool = false) {
        generation &+= 1
        workerTask?.cancel()
        workerTask = nil
        synthesizingInFlight = false
        pendingRequests.removeAll()
        audioQueue.removeAll()
        if playingIntegrated {
            playingIntegrated = false
            stopIntegratedPlayback?()
        }
        if let player = audioPlayer {
            player.stop()
            audioPlayer = nil
        }
        pendingAppleUtterances = 0
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        if isSpeaking {
            lastSpeechEndedUptime = skipEchoCooldown ? 0 : ProcessInfo.processInfo.systemUptime
            isSpeaking = false
            onSpeakingStateChanged?(false)
        } else if skipEchoCooldown {
            lastSpeechEndedUptime = 0
        }
    }

    // MARK: - Serial FIFO Synthesis Worker (Pocket TTS & OpenAI-Compatible)

    private enum SynthOutcome {
        case audio(Data)
        case failed(String)
    }

    private func startWorkerIfNeeded() {
        guard workerTask == nil else { return }
        workerTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.pendingRequests.isEmpty else { break }
                let req = self.pendingRequests.removeFirst()
                guard req.gen == self.generation else { continue }

                self.synthesizingInFlight = true
                let synthResult: SynthOutcome
                let playbackRate: Float
                switch req.config.ttsBackend {
                case .pocketTTS:
                    synthResult = await self.fetchPocketTTS(text: req.text, config: req.config)
                    playbackRate = Float(min(max(req.config.ttsRate, 0.75), 1.65))
                case .openAICompatible:
                    synthResult = await self.fetchOpenAITTS(text: req.text, config: req.config)
                    playbackRate = 1.0 // server handles `speed` natively
                case .appleSystem:
                    synthResult = .failed("unexpected apple backend in worker")
                    playbackRate = 1.0
                }
                self.synthesizingInFlight = false

                guard !Task.isCancelled, req.gen == self.generation else {
                    continue
                }
                switch synthResult {
                case .audio(let data):
                    self.audioQueue.append((data, playbackRate, req.text))
                    if self.audioPlayer == nil && !self.playingIntegrated {
                        self.playNextQueuedAudio()
                    }
                case .failed(let reason):
                    CtrlLogger.shared.error("tts", "Speech synthesis failed: \(reason)")
                    self.onSpeechFailed?(req.text, reason)
                    self.markSpeakingFinishedIfIdle()
                }
            }
            if let self {
                self.synthesizingInFlight = false
                self.workerTask = nil
                if !self.pendingRequests.isEmpty && !Task.isCancelled {
                    self.startWorkerIfNeeded()
                } else {
                    self.markSpeakingFinishedIfIdle()
                }
            }
        }
    }

    private func fetchPocketTTS(text: String, config: CtrlConfig) async -> SynthOutcome {
        let ready = await ensurePocketServerReady(language: config.ttsPocketLanguage, defaultVoice: config.ttsPocketVoice).value
        guard !Task.isCancelled else { return .failed("cancelled") }
        guard ready else {
            return .failed(backendStatus ?? "Pocket TTS is not ready")
        }

        let endpoint = pocketBaseURL.appendingPathComponent("tts")
        var req = URLRequest(url: endpoint, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")

        var formPairs: [(String, String)] = [("text", text)]
        if config.ttsPocketVoice != pocketDefaultVoice {
            formPairs.append(("voice_url", config.ttsPocketVoice))
        }
        let bodyStr = formPairs
            .map { "\(Self.urlEncodeForm($0.0))=\(Self.urlEncodeForm($0.1))" }
            .joined(separator: "&")
        req.httpBody = Data(bodyStr.utf8)

        do {
            let (data, resp) = try await lanSession.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                return .failed("Pocket TTS HTTP \(code) for voice=\(config.ttsPocketVoice)")
            }
            return .audio(data)
        } catch is CancellationError {
            return .failed("cancelled")
        } catch {
            return .failed("Pocket TTS request error: \(error.localizedDescription)")
        }
    }

    private func fetchOpenAITTS(text: String, config: CtrlConfig) async -> SynthOutcome {
        guard let baseURL = config.ttsBaseURL else { return .failed(CtrlConfig.missingSpeechServer) }
        let endpoint = baseURL.appendingPathComponent("audio/speech")
        var req = URLRequest(url: endpoint, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey = APIEndpointAuth.normalizedAPIKey(resolveOpenAITTSAPIKey?(config)) {
            req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        let payload: [String: Any] = [
            "model": config.ttsServerModel,
            "voice": config.ttsServerVoice,
            "input": text,
            "speed": min(max(config.ttsRate, 0.5), 2.0),
            "response_format": "wav",
        ]
        let session = APIEndpointAuth.isLocalOrLANHost(baseURL) ? lanSession : remoteSession
        do {
            req.httpBody = try JSONSerialization.data(withJSONObject: payload)
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode), !data.isEmpty else {
                let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
                return .failed("Server TTS HTTP \(code) at \(endpoint.absoluteString)")
            }
            return .audio(data)
        } catch is CancellationError {
            return .failed("cancelled")
        } catch {
            return .failed("Server TTS request error: \(error.localizedDescription)")
        }
    }

    private func playNextQueuedAudio() {
        guard !audioQueue.isEmpty else {
            audioPlayer = nil
            playingIntegrated = false
            markSpeakingFinishedIfIdle()
            return
        }
        let next = audioQueue.removeFirst()

        // Prefer VPIO-integrated playback when the mic engine is active so macOS hardware AEC cancels speaker echo.
        if let playIntegrated = playIntegratedWAV {
            let expectedGen = generation
            let started = playIntegrated(next.data, next.rate) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == expectedGen, self.playingIntegrated else { return }
                    self.playingIntegrated = false
                    self.playNextQueuedAudio()
                }
            }
            if started {
                playingIntegrated = true
                markSpeakingStarted()
                return
            }
        }

        do {
            let player = try AVAudioPlayer(data: next.data)
            player.delegate = self
            if abs(next.rate - 1.0) > 0.01 {
                player.enableRate = true
                player.rate = next.rate
            }
            audioPlayer = player
            markSpeakingStarted()
            player.play()
        } catch {
            CtrlLogger.shared.error("tts", "AVAudioPlayer failed to decode audio: \(error)")
            onSpeechFailed?(next.text, "Audio playback failed: \(error.localizedDescription)")
            playNextQueuedAudio()
        }
    }

    // MARK: - Apple AVSpeechSynthesizer Backend

    private func speakApple(_ text: String, config: CtrlConfig) {
        let utterance = AVSpeechUtterance(string: text)
        if let explicitID = config.ttsVoiceIdentifier,
           let voice = AVSpeechSynthesisVoice(identifier: explicitID) {
            utterance.voice = voice
        } else {
            utterance.voice = Self.bestInstalledAppleVoice(for: config.sttLocaleIdentifier)
        }

        let multiplier = Float(min(max(config.ttsRate, 0.7), 1.5))
        let scaled = AVSpeechUtteranceDefaultSpeechRate * multiplier
        utterance.rate = min(max(scaled, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        utterance.postUtteranceDelay = 0.06

        pendingAppleUtterances += 1
        markSpeakingStarted()
        synthesizer.speak(utterance)
    }

    // MARK: - Helpers

    private func markSpeakingStarted() {
        if !isSpeaking {
            isSpeaking = true
            onSpeakingStateChanged?(true)
        }
    }

    private func markSpeakingFinishedIfIdle() {
        if !hasPendingSpeech {
            pendingAppleUtterances = 0
            if isSpeaking {
                lastSpeechEndedUptime = ProcessInfo.processInfo.systemUptime
                isSpeaking = false
                onSpeakingStateChanged?(false)
            }
        }
    }

    private func setStatus(_ text: String?) {
        backendStatus = text
        onStatusChanged?(text)
    }

    private static func urlEncodeForm(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}

extension SpeechSpeaker: AVSpeechSynthesizerDelegate {
    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pendingAppleUtterances = max(0, self.pendingAppleUtterances - 1)
            self.markSpeakingFinishedIfIdle()
        }
    }

    nonisolated public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.pendingAppleUtterances = max(0, self.pendingAppleUtterances - 1)
            self.markSpeakingFinishedIfIdle()
        }
    }
}

extension SpeechSpeaker: AVAudioPlayerDelegate {
    nonisolated public func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finishedID = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, let current = self.audioPlayer, ObjectIdentifier(current) == finishedID else { return }
            self.audioPlayer = nil
            self.playNextQueuedAudio()
        }
    }
}
