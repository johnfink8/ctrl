import CtrlCore
import CtrlLink
import Foundation

/// Turns sentences into audio, strictly in order, for the client to play.
///
/// ctrl counts as speaking from the moment a sentence is added until the client reports having played it or cut it off.
@MainActor
final class SpeechQueue {
    var send: (HostMessage) -> Void = { _ in }
    /// Called when the client has finished with everything there was to say.
    var onIdle: () -> Void = {}
    /// Called for everything that ended before it was heard to its end.
    var onUnheard: (UnheardSpeech) -> Void = { _ in }
    var onStatus: (String?) -> Void = { _ in }
    var speechServerKey: (HostSettings) -> String? = { _ in nil }

    var isActive: Bool { endedThrough < lastID }

    private struct Item {
        let line: SpokenLine
        let config: HostSettings
    }

    private let engines: [TTSBackendChoice: any SpeechEngine]
    private var pending: [Item] = []
    /// Everything the client has not finished with yet.
    private var unfinished: [(lines: [SpokenLine], isAnnouncement: Bool)] = []
    private var inFlight: Int?
    private var worker: Task<Void, Never>?
    private var lastID = 0
    private var endedThrough = 0
    private var preparing: (backend: TTSBackendChoice, task: Task<Void, Never>)?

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

    /// - Parameter engines: The in-process voice for each backend that has one.
    init(engines: [TTSBackendChoice: any SpeechEngine]) {
        self.engines = engines
    }

    // MARK: - Voice Lifecycle

    /// Loads the selected in-process voice in the background so the first reply speaks immediately, and unloads it
    /// when speech is off or another backend is selected.
    func prepare(for config: HostSettings) {
        let wanted = config.ttsEnabled ? config.ttsBackend : nil
        if let preparing, preparing.backend == wanted { return }
        if let preparing, let engine = engines[preparing.backend] {
            preparing.task.cancel()
            Task { await engine.unload() }
        }
        preparing = nil
        guard let wanted, let engine = engines[wanted] else {
            onStatus(nil)
            return
        }
        onStatus("Loading voice…")
        let task = Task { [weak self] in
            let failure: (any Error)?
            do {
                try await engine.prepare()
                failure = nil
            } catch {
                failure = error
            }
            guard let self, !Task.isCancelled else { return }
            if let failure {
                CtrlLogger.shared.error("tts", "Could not load \(wanted.displayName): \(failure.localizedDescription)")
                self.preparing = nil
                self.onStatus("Could not load voice: \(failure.localizedDescription)")
            } else {
                self.onStatus("Ready")
            }
        }
        preparing = (wanted, task)
    }

    // MARK: - Queue

    /// Queues sentences and returns the ones that can be said. Their audio follows later as `speechAudio` messages, so the
    /// caller must tell the client about the returned lines before giving up the main actor.
    @discardableResult
    func add(_ sentences: [String], config: HostSettings, isAnnouncement: Bool = false) -> [SpokenLine] {
        let speakable = sentences
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { text in
                // An emoji or bullet split off from its sentence has nothing for Paradee to say.
                config.ttsBackend == .paradee ? text.contains { $0.isLetter || $0.isNumber } : !text.isEmpty
            }
        guard !speakable.isEmpty else { return [] }
        if config.ttsBackend == .paradee, preparing == nil { prepare(for: config) }
        let lines = speakable.map { text in
            lastID += 1
            return SpokenLine(id: lastID, text: text)
        }
        pending += lines.map { Item(line: $0, config: config) }
        unfinished.append((lines, isAnnouncement))
        startWorker()
        return lines
    }

    /// The client has nothing left to play up to `id`. See `ClientMessage.speechEnded` for the rest.
    func ended(through id: Int, heard: Double, userSpoke: Bool = false) {
        guard isActive, id > endedThrough else { return }
        endedThrough = min(id, lastID)
        drop(through: id)
        let over = unfinished.prefix { $0.lines.last.map { $0.id <= id } ?? true }
        unfinished.removeFirst(over.count)
        for (lines, isAnnouncement) in over {
            let length = Double(lines.reduce(0) { $0 + $1.text.count })
            let played = lines.reduce(0.0) { $0 + Double($1.text.count) * min(max(heard - Double($1.id - 1), 0), 1) }
            guard let last = lines.last?.id, played < length else { continue }
            onUnheard(UnheardSpeech(
                text: lines.map(\.text).joined(separator: " "), isAnnouncement: isAnnouncement, lastSentence: last,
                heard: played / length, userSpoke: userSpoke
            ))
        }
        if !isActive { onIdle() }
    }

    /// Stops making speech and has the client go silent. Still active until the client confirms.
    func stop() {
        guard isActive else { return }
        drop(through: lastID)
        send(.stopSpeaking(through: lastID))
    }

    /// There is nobody left to play anything.
    func clientLeft() {
        ended(through: lastID, heard: Double(lastID))
    }

    private func drop(through id: Int) {
        pending.removeAll { $0.line.id <= id }
        guard let inFlight, inFlight <= id else { return }
        worker?.cancel()
        worker = nil
        self.inFlight = nil
        startWorker()
    }

    private func startWorker() {
        guard worker == nil, !pending.isEmpty else { return }
        worker = Task { [weak self] in
            while let self, !self.pending.isEmpty {
                let item = self.pending.removeFirst()
                self.inFlight = item.line.id
                let audio = await self.audio(for: item)
                // `drop` cancelled this worker and may have started another, whose state must be left alone.
                guard !Task.isCancelled else { return }
                self.inFlight = nil
                if case .failed(let reason) = audio {
                    CtrlLogger.shared.error("tts", "Speech synthesis failed: \(reason)")
                }
                self.send(.speechAudio(id: item.line.id, audio))
            }
            self?.worker = nil
        }
    }

    // MARK: - Synthesis

    private func audio(for item: Item) async -> SpeechAudio {
        let config = item.config
        switch config.ttsBackend {
        case .appleSystem:
            return .deviceVoice
        case .paradee:
            guard let engine = engines[config.ttsBackend] else {
                return .failed("No voice engine for \(config.ttsBackend.displayName)")
            }
            do {
                let wav = try await engine.synthesize(item.line.text, config: config)
                return .clip(wav: wav, rate: Float(min(max(config.ttsRate, 0.75), 1.65)))
            } catch {
                return .failed("\(config.ttsBackend.displayName): \(error.localizedDescription)")
            }
        case .openAICompatible:
            return await fetchFromServer(item.line.text, config: config)
        }
    }

    private func fetchFromServer(_ text: String, config: HostSettings) async -> SpeechAudio {
        guard let baseURL = config.ttsBaseURL else { return .failed(HostSettings.missingSpeechServer) }
        let endpoint = baseURL.appendingPathComponent("audio/speech")
        var req = URLRequest(url: endpoint, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey = APIEndpointAuth.normalizedAPIKey(speechServerKey(config)) {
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
            // The server has already applied `speed`.
            return .clip(wav: data, rate: 1)
        } catch {
            return .failed("Server TTS request error: \(error.localizedDescription)")
        }
    }
}
