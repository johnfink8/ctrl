import AppKit
import AVFoundation
import CtrlAgent
import CtrlAudio
import CtrlCore
import CtrlInference
import CtrlSystem
import CtrlTTS
import Foundation
import Observation

public enum HUDState: Equatable {
    case idle
    case listening(transcript: String, level: Double, liveMode: Bool)
    case thinking(status: String)
    case acting(status: String)
    case error(String)
}

public enum ServerConnectionState: Equatable {
    case connecting
    case ready
    case warning
    case error
}

/// Central `@MainActor` controller for `Ctrl.app`.
/// Owns Settings (`CtrlConfigStore`), SQLite (`CtrlStore`), `TurnCoordinator`, `GlobalInputMonitor`,
/// Push-to-Talk (`⌃ Control` default), Hands-Free Live VAD (`LocalEOSDetector`), and all HUD panels.
@MainActor
@Observable
final class AppController {
    // Persisted configuration & discovery state
    var config: CtrlConfig
    var discoveredModels: [ModelInfo] = []
    var serverStatusText: String = "Connecting…"
    var serverConnectionState: ServerConnectionState = .connecting
    var isServerReachable: Bool { serverConnectionState == .ready }
    var isDiscoveringModels: Bool = false
    var hasInferenceAPIKey: Bool = false
    var hasSTTAPIKey: Bool = false
    var hasTTSAPIKey: Bool = false
    var secretStoreError: String?

    // Live UI & voice state
    var hudState: HUDState = .idle
    /// Decoupled hands-free auto-scrolling Answer Feed (never wiped by listening/acting pills).
    var answerDeck = AnswerDeck(capacity: 12)
    /// Coalesces rapid follow-up voice utterances that arrive while a turn is already active.
    var utteranceQueue = UtteranceQueue()
    private struct PendingWatchWakeup {
        let watchLabel: String
        let eventDetail: String
        let instruction: String
        let taint: Bool
        var attempts: Int = 0
    }

    /// Tracks the strongest input source in `utteranceQueue` (explicit PTT/typed overrides `live-mic`).
    private var queuedTurnSource: TurnInputSource = .liveVoice
    /// Background `wakeup="agent"` watch triggers waiting for idle / retry.
    private var queuedWatchWakeups: [PendingWatchWakeup] = []
    private var watchWakeupTask: Task<Void, Never>?
    private var watchWakeupTaskID = UUID()
    private let watchWakeupIdleThresholdSeconds: Double = 2.0
    private let maxWatchWakeupAttempts = 5
    /// Live snapshot of active background watches (for the `⌃` menu bar).
    var activeWatches: [WatchSummary] = []
    var isLiveListening: Bool = false
    /// True when Live Mode is paused via `"pause control"` (ignores all speech except `"resume control"` / `"mute control"`).
    var isLivePaused: Bool = false
    /// H8: Ref-counted active turns so overlapping/queued turns never drop takeover protection early.
    private var activeTurnCount: Int = 0
    /// Currently executing tool name (so non-GUI `run_command` isn't killed by ordinary mouse/keyboard use).
    private var activeToolName: String? = nil
    var isTurnRunning: Bool { activeTurnCount > 0 }
    var isCapturingVoice: Bool { pttActive || liveSessionStarted }
    var hotkeysActive: Bool = false
    var hotkeysError: String?

    // Permissions & hardware state
    var hasAccessibility: Bool = false
    var hasScreenRecording: Bool = false
    var micPermission: AVAuthorizationStatus = .notDetermined
    var availableMicrophones: [AudioInputDevice] = []
    var availableSTTLocaleOptions: [STTLocaleOption] = []
    var availableTTSVoices: [TTSVoiceOption] = []
    var sttLocaleStatus: String?
    var ttsStatus: String?
    var micStatus: String?
    var inventory: SystemInventory

    /// True when core permissions needed for `⌃ Control` Push-to-Talk are still missing.
    var needsRequiredPermissions: Bool {
        !hasAccessibility || micPermission != .authorized
    }

    /// Human-readable summary of missing required permissions for the `⌃` menu.
    var missingRequiredPermissionsSummary: String? {
        var missing: [String] = []
        if !hasAccessibility { missing.append("Accessibility") }
        if micPermission != .authorized { missing.append("Microphone") }
        return missing.isEmpty ? nil : missing.joined(separator: " & ")
    }

    // Memory & traces inspector snapshots
    var profileText: String = ""
    var skills: [SkillMetadata] = []
    var pendingSkills: [PendingSkillDocument] = []
    var skillDiagnostics: [String] = []
    var legacyAppRules: [AppRuleRecord] = []
    private var migrationDiagnostics: [String] = []
    var hotwords: [HotwordRecord] = []
    var traces: [TraceRecord] = []
    var historyResults: [HistoryEntryRecord] = []

    // Backing services
    let configStore = CtrlConfigStore()
    let secretStore: SecretStore
    let skillStore = SkillStore()
    let watchManager: WatchManager
    let replyLog = ReplyLogWriter()
    let speaker = SpeechSpeaker(engines: [.paradee: ParadeeEngine()])
    /// Why there is no agent, so a reachable server is not reported as ready to use.
    private var agentInitError: String?
    /// Identifies the latest server check. An older one still waiting for its server must not report its result.
    private var serverCheck: UInt64 = 0
    private(set) var store: CtrlStore?
    private var coordinator: TurnCoordinator?
    private let inputMonitor: GlobalInputMonitor
    private let mic = MicStreamer()
    private var streamingSTT: StreamingDictationSession?
    private var streamingStartTask: Task<Void, Never>?
    /// Serial FIFO chain of in-flight STT finalizations so rapid back-to-back utterances never cancel each other.
    private var pendingFinalizations: [Task<Void, Never>] = []
    private var micWatchTask: Task<Void, Never>?
    private var micAudioWatch = MicrophoneAudioWatch(timeout: 3.0)
    private var idleCompactionTask: Task<Void, Never>?
    private var answerExpiryTask: Task<Void, Never>?
    private var isHUDHovered: Bool = false
    private var lastHistoryQuery: String = ""
    private let idleCompactionDelaySeconds: Double = 180
    private var voiceGeneration: UInt64 = 0
    private var hudGeneration: UInt64 = 0
    private var remoteSTTPCMBuffer = Data()
    private var preRoll = AudioPreRollBuffer(maxChunks: 20)
    private var eosDetector: LocalEOSDetector
    private var bargeInDetector = BargeInDetector()
    private let clock = SessionClock()
    private var pillDismissTask: Task<Void, Never>?
    private var pttActive = false
    private var pttPress: UInt64 = 0
    private var pttStartedAt: Double = 0
    /// Starting the microphone can take over a second, so a hold this long without audio means it is not working.
    private static let pttSilentMicSeconds = 3.0
    private var listeningGate = ListeningGate(
        chimeTimeoutSeconds: ReadyChime.durationSeconds + 0.4,
        silenceLimitSeconds: 1.0
    )
    private var liveSessionStarted = false
    private var liveHasTranscript = false

    // Panel visibility hooks wired by CtrlAppDelegate
    var onHUDStateChanged: ((HUDState) -> Void)?
    var onCommandBarToggle: (() -> Void)?
    var onStatusGlyphAccentChanged: ((Bool) -> Void)?
    var onOpenSettings: (() -> Void)?

    init(secretStore: SecretStore = KeychainSecretStore()) {
        self.secretStore = CachingSecretStore(secretStore)
        let initialConfig = configStore.load()
        self.config = initialConfig
        self.inventory = SystemInventory.capture()
        self.eosDetector = LocalEOSDetector(
            sensitivity: initialConfig.vadSensitivity,
            silenceTimeoutMs: initialConfig.vadSilenceMs
        )
        self.inputMonitor = GlobalInputMonitor(
            clock: clock,
            trigger: initialConfig.pushToTalkTrigger,
            holdThresholdMs: initialConfig.modifierHoldThresholdMs,
            commandBarShortcut: initialConfig.commandBarShortcut,
            pointerTolerance: initialConfig.pointerTolerance
        )

        var openedStore: CtrlStore? = nil
        do {
            let db = try CtrlStore()
            openedStore = db
            self.store = db
        } catch {
            self.serverConnectionState = .error
            self.serverStatusText = "DB error: \(error)"
            self.agentInitError = "DB error: \(error)"
            CtrlLogger.shared.error("app", "Failed to open CtrlStore: \(error)")
        }
        self.watchManager = WatchManager(store: openedStore)

        if let db = openedStore {
            if let builtInSkillsDir = PromptLoader.skillsDirectory() {
                do {
                    let seeded = try skillStore.seedBuiltInSkills(from: builtInSkillsDir)
                    if !seeded.isEmpty {
                        CtrlLogger.shared.info("skills", "Seeded built-in skill(s): \(seeded.joined(separator: ", "))")
                    }
                } catch {
                    CtrlLogger.shared.warn("skills", "Failed to seed built-in skills from \(builtInSkillsDir.path): \(error)")
                }
            }
            do {
                let migration = try skillStore.migrateLegacyAppRules(
                    from: db,
                    excludedBundleIDs: initialConfig.excludedBundleIDs
                )
                if migration.migratedCount > 0 {
                    CtrlLogger.shared.info("skills", "Migrated \(migration.migratedCount) legacy SQLite app_rule(s) into \(skillStore.rootDirectory.path)")
                }
                self.migrationDiagnostics = migration.failures
                for fail in migration.failures {
                    CtrlLogger.shared.warn("skills", "Legacy rule migration issue: \(fail)")
                }
            } catch {
                let msg = "Legacy app_rules migration failed: \(error)"
                self.migrationDiagnostics = [msg]
                CtrlLogger.shared.warn("skills", msg)
            }
            reloadMemorySnapshots()
        }

        refreshSavedKeys()
        refreshPermissionsAndDevices()
        rebuildCoordinator()
        reloadMemorySnapshots()
        wireInputMonitor()
        speaker.resolveOpenAITTSAPIKey = { [weak self] cfg in
            guard let server = cfg.ttsBaseURL else { return nil }
            return self?.savedKey { try $0.speechKey(.ttsAPIKey, for: server) }
        }
        speaker.onSpeakingStateChanged = { [weak self] speaking in
            guard let self else { return }
            self.onStatusGlyphAccentChanged?(self.isTurnRunning || self.isLiveListening || speaking)
            if !speaking {
                self.flushQueuedUtterancesIfReady()
            }
        }
        speaker.onStatusChanged = { [weak self] status in
            self?.ttsStatus = status
        }
        speaker.onSpeechFailed = { [weak self] failedText, reason in
            guard let self else { return }
            let clean = failedText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return }
            CtrlLogger.shared.warn("tts", "Surfacing unspoken reply in panel after TTS failure: \(reason)")
            self.answerDeck.finishTurn(turnID: UUID(), prompt: "Spoken reply (audio unavailable)", finalText: clean)
            self.ensureAnswerExpiryTimer()
            self.notifyHUDUpdated()
        }
        speaker.playIntegratedWAV = { [weak self] data, rate, onFinished in
            guard let self else { return false }
            return self.mic.playWAVData(data, rate: rate, onFinished: onFinished)
        }
        speaker.stopIntegratedPlayback = { [weak self] in
            self?.mic.stopPlayback()
        }
        speaker.integratedPlaybackRMS = { [weak self] in
            self?.mic.currentPlaybackRMS ?? 0
        }
        mic.onConfigurationRecovered = { [weak self] in
            guard let self else { return }
            self.speaker.integratedPlaybackInterrupted()
            self.refreshPermissionsAndDevices()
            self.eosDetector.reset()
            self.bargeInDetector.reset()
            self.micAudioWatch.start(now: self.clock.now())
        }
        mic.onConfigurationError = { [weak self] error in
            guard let self else { return }
            self.speaker.integratedPlaybackInterrupted()
            self.liveMicFailed("Audio device changed and mic failed to restart: \(error.localizedDescription)")
        }
        migrateLegacyMicrophoneIDIfNeeded()
    }

    // MARK: - Lifecycle & Live Settings Apply

    func start() {
        hotkeysActive = inputMonitor.start()
        hotkeysError = inputMonitor.error
        speaker.prepareBackend(for: config)
        Task {
            await watchManager.setEventHandler { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.handleWatchEvent(event)
                }
            }
            // Finding #10: Restore persisted timers, announce overdue timers, and report dropped non-timers.
            let restored = await watchManager.restorePersistedWatches()
            self.refreshActiveWatches()
            if !restored.droppedNonTimers.isEmpty {
                let labels = restored.droppedNonTimers.map(\.label).joined(separator: ", ")
                let msg = restored.droppedNonTimers.count == 1
                    ? "Background watch was dropped when ctrl restarted: \(labels)."
                    : "\(restored.droppedNonTimers.count) background watches were dropped when ctrl restarted: \(labels)."
                self.announceDirectNotice(promptLabel: "Watches dropped on restart", message: msg)
            }
            self.availableSTTLocaleOptions = await AppleDictationSTT.supportedLocales()
            // M10: Ensure macOS 26 Apple Dictation ANE assets are installed proactively.
            if config.sttBackend == .appleDictation {
                await ensureSTTLocaleAssets(config.sttLocaleIdentifier)
            }
            await discoverAndWarmUp()
            for overdue in restored.overdueTimerEvents {
                self.handleWatchEvent(overdue)
            }
            if config.liveVADEnabled {
                startLiveListening()
            }
        }
    }

    func shutdown() {
        // M1: App quit stops the mic WITHOUT flipping persisted `config.liveVADEnabled` off!
        cancelIdleCompaction()
        stopAnswerExpiryTimer()
        stopMicWatchdog()
        speaker.stop()
        watchWakeupTask?.cancel()
        watchWakeupTask = nil
        utteranceQueue.clear()
        queuedWatchWakeups.removeAll()
        voiceGeneration &+= 1
        cancelAllPendingFinalizations()
        stopLiveListening(disablePersisted: false)
        cancelVoiceCapture()
        mic.stopBeforeQuit()
        inputMonitor.stop()
        // Finding #10: Stop in-memory tasks WITHOUT deleting persisted SQLite rows so timers survive restarts.
        Task { await watchManager.stopAllForShutdown() }
        if let store {
            do {
                _ = try store.indexUnindexedThreads(excludingThreadID: nil)
            } catch {
                CtrlLogger.shared.error("db", "Failed to index active session on shutdown: \(error)")
            }
        }
        if let coord = coordinator {
            Task { await coord.cancelAllTurns(reason: "app quitting") }
        }
    }

    /// Saves updated settings immediately and live-applies them without restarting `Ctrl.app`.
    func applyConfig(_ mutate: (inout CtrlConfig) -> Void) {
        let oldProtocol = config.apiProtocol
        let oldURL = config.serverBaseURL
        let oldModel = config.modelID
        let oldThinkingParamStyle = config.thinkingParameterStyle
        let oldSTTURL = config.sttServerURL
        let oldTTSURL = config.ttsServerURL
        let oldLive = config.liveVADEnabled
        let oldMicUID = config.microphoneDeviceUID
        let oldMicID = config.microphoneDeviceID
        let oldTrigger = config.pushToTalkTrigger
        let oldLocale = config.sttLocaleIdentifier
        let oldSTTBackend = config.sttBackend
        let oldTTSEnabled = config.ttsEnabled
        let oldTTSBackend = config.ttsBackend
        mutate(&config)
        do {
            try configStore.save(config)
        } catch {
            CtrlLogger.shared.error("app", "Failed to save config: \(error)")
        }

        if oldURL != config.serverBaseURL || oldSTTURL != config.sttServerURL || oldTTSURL != config.ttsServerURL {
            refreshSavedKeys()
        }

        // M12: Changing PTT trigger mid-hold cancels active PTT capture so the mic is never stranded.
        if oldTrigger != config.pushToTalkTrigger && pttActive {
            cancelVoiceCapture()
            setHUD(.idle)
        }

        inputMonitor.updateSettings(
            trigger: config.pushToTalkTrigger,
            holdThresholdMs: config.modifierHoldThresholdMs,
            commandBarShortcut: config.commandBarShortcut,
            pointerTolerance: config.pointerTolerance
        )
        eosDetector.sensitivity = config.vadSensitivity
        eosDetector.silenceTimeoutSeconds = Double(max(200, config.vadSilenceMs)) / 1000.0
        mic.deviceID = resolvedMicrophoneDeviceID()

        // M9: Switching microphone device while Live is running restarts the audio tap onto the new device.
        // If switching fails, roll back to the previous device — or turn Live off so UI never lies about being live.
        let micChanged = (oldMicUID != config.microphoneDeviceUID) || (oldMicID != config.microphoneDeviceID)
        if micChanged && isLiveListening && !pttActive {
            speaker.stop()
            mic.stop()
            switchLiveMicrophone(revertingTo: (oldMicUID, oldMicID))
        }

        if oldProtocol != config.apiProtocol || oldURL != config.serverBaseURL || oldThinkingParamStyle != config.thinkingParameterStyle {
            if oldProtocol != config.apiProtocol || oldURL != config.serverBaseURL {
                discoveredModels = []
            }
            // #7: Cancel any active/queued turns on the old coordinator before swapping it out
            // so Esc Esc and Stop never lose control of an orphaned turn.
            let previousCoordinator = coordinator
            rebuildCoordinator()
            Task {
                await previousCoordinator?.cancelAllTurns(reason: "server connection changed")
                await discoverAndWarmUp()
            }
        } else if let coord = coordinator {
            let latest = config
            let needsThreadReset = (oldModel != config.modelID) || (oldTTSEnabled != config.ttsEnabled)
            Task {
                await coord.updateConfig(latest)
                if needsThreadReset {
                    await resetThreadAndWarmUp()
                }
            }
        }

        if oldLocale != config.sttLocaleIdentifier {
            availableTTSVoices = SpeechSpeaker.availableAppleVoices(preferredLocaleIdentifier: config.sttLocaleIdentifier)
        }
        let switchedToAppleSTT = (oldSTTBackend != .appleDictation && config.sttBackend == .appleDictation)
        if config.sttBackend == .appleDictation && (oldLocale != config.sttLocaleIdentifier || switchedToAppleSTT) {
            let nextLocale = config.sttLocaleIdentifier
            Task { await ensureSTTLocaleAssets(nextLocale) }
        }
        if !config.ttsEnabled || oldTTSBackend != config.ttsBackend {
            speaker.stop()
        }
        speaker.prepareBackend(for: config)

        if oldLive != config.liveVADEnabled {
            if config.liveVADEnabled {
                startLiveListening()
            } else {
                stopLiveListening(disablePersisted: false)
            }
        }
    }

    func refreshPermissionsAndDevices() {
        hasAccessibility = AXPermission.trusted
        hasScreenRecording = ScreenCapturer.hasPermission
        micPermission = MicStreamer.permission
        availableMicrophones = AudioDeviceCatalog.inputDevices()
        _ = resolvedMicrophoneDeviceID()
        availableTTSVoices = SpeechSpeaker.availableAppleVoices(preferredLocaleIdentifier: config.sttLocaleIdentifier)
        if !hotkeysActive && hasAccessibility {
            hotkeysActive = inputMonitor.start()
            hotkeysError = inputMonitor.error
        }
    }

    // MARK: - API Key Management (Keychain)

    private func server(for key: SecretKey) -> URL? {
        switch key {
        case .inferenceAPIKey: return config.serverBaseURL
        case .sttAPIKey: return config.sttBaseURL
        case .ttsAPIKey: return config.ttsBaseURL
        }
    }

    private func hasSavedKey(_ key: SecretKey) -> Bool {
        guard let server = server(for: key) else { return false }
        return savedKey { try $0.read(key, for: server) } != nil
    }

    /// Reads a saved key, showing a Keychain failure in Settings.
    private func savedKey(_ read: (SecretStore) throws -> String?) -> String? {
        do {
            return try read(secretStore)
        } catch {
            secretStoreError = error.localizedDescription
            CtrlLogger.shared.error("auth", "Failed to read API key: \(error)")
            return nil
        }
    }

    /// Updates which keys Settings shows as saved for the servers now selected.
    private func refreshSavedKeys() {
        secretStoreError = nil
        hasInferenceAPIKey = hasSavedKey(.inferenceAPIKey)
        hasSTTAPIKey = hasSavedKey(.sttAPIKey)
        hasTTSAPIKey = hasSavedKey(.ttsAPIKey)
    }

    /// Saves or clears a key for the server it is currently used with.
    @discardableResult
    func setAPIKey(_ value: String?, for key: SecretKey) -> Bool {
        guard let server = server(for: key) else {
            secretStoreError = CtrlConfig.missingSpeechServer
            return false
        }
        guard writeKey(value, key, for: server) else { return false }
        refreshSavedKeys()
        if key == .inferenceAPIKey { reconnect(reason: "API key changed") }
        return true
    }

    private func writeKey(_ value: String?, _ key: SecretKey, for server: URL) -> Bool {
        do {
            try secretStore.write(value, key, for: server)
            return true
        } catch {
            secretStoreError = error.localizedDescription
            CtrlLogger.shared.error("auth", "Failed to write \(key.rawValue) to Keychain: \(error)")
            return false
        }
    }

    /// Replaces the agent so its next request uses the current server, protocol and key, then checks the server.
    private func reconnect(reason: String) {
        let previousCoordinator = coordinator
        rebuildCoordinator()
        Task {
            await previousCoordinator?.cancelAllTurns(reason: reason)
            await discoverAndWarmUp()
        }
    }

    private func saveConfig() {
        do {
            try configStore.save(config)
        } catch {
            CtrlLogger.shared.error("app", "Failed to save config: \(error)")
        }
    }

    func applyProviderPreset(_ preset: APIProviderPreset) {
        applyConfig {
            $0.apiProtocol = preset.apiProtocol
            $0.serverBaseURL = preset.baseURL
            $0.thinkingParameterStyle = preset.thinkingParameterStyle
        }
    }

    private func makeInferenceClient() -> any InferenceClient & InferenceBackend {
        let apiKey = savedKey { try $0.read(.inferenceAPIKey, for: config.serverBaseURL) }
        switch config.apiProtocol {
        case .openAICompatible:
            return OpenAIClient(
                baseURL: config.serverBaseURL,
                apiKey: apiKey,
                thinkingParameterStyle: config.thinkingParameterStyle
            )
        case .anthropic:
            return AnthropicClient(
                baseURL: config.serverBaseURL,
                apiKey: apiKey
            )
        }
    }

    /// Applies the Base URL, model ID and an optional new API key for that URL together, then checks the server once.
    @discardableResult
    func updateServerConnection(url: URL, modelID: String, newAPIKey: String?) -> Bool {
        if let newAPIKey, !writeKey(newAPIKey, .inferenceAPIKey, for: url) { return false }

        let cleanModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlChanged = url != config.serverBaseURL
        let modelChanged = cleanModel != config.modelID
        if urlChanged { config.connect(to: url) }
        config.modelID = cleanModel
        if urlChanged || modelChanged { saveConfig() }
        refreshSavedKeys()

        if urlChanged || newAPIKey != nil {
            if urlChanged { discoveredModels = [] }
            reconnect(reason: "server connection changed")
        } else {
            let latest = config
            let coord = coordinator
            Task {
                if modelChanged, let coord {
                    await coord.updateConfig(latest)
                }
                await discoverAndWarmUp()
            }
        }
        return true
    }

    /// Extracts a concise, human-readable error message from HTTP JSON error payloads (Anthropic/OpenAI).
    private static func conciseServerError(_ error: Error) -> String {
        if case InferenceError.httpStatus(let code, let body) = error {
            if let data = body.data(using: .utf8),
               let json = try? JSONDecoder().decode(JSONValue.self, from: data),
               let root = json.objectValue {
                if let msg = root["error"]?.objectValue?["message"]?.stringValue, !msg.isEmpty {
                    return "HTTP \(code): \(msg)"
                }
                if let msg = root["message"]?.stringValue, !msg.isEmpty {
                    return "HTTP \(code): \(msg)"
                }
            }
            return "HTTP \(code): \(body.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
        return "\(error)"
    }

    // MARK: - Server Discovery & Real-Root Pre-Warm

    private func beginServerCheck(_ status: String) -> UInt64 {
        serverCheck &+= 1
        isDiscoveringModels = false
        serverConnectionState = .connecting
        serverStatusText = status
        return serverCheck
    }

    private func report(_ state: ServerConnectionState, _ text: String) {
        serverConnectionState = state
        serverStatusText = text
    }

    func discoverAndWarmUp() async {
        let server = config.serverBaseURL
        let check = beginServerCheck("Probing \(server.host() ?? "server")…")
        isDiscoveringModels = true
        defer { if check == serverCheck { isDiscoveringModels = false } }
        let client = makeInferenceClient()
        do {
            let models: [ModelInfo]
            do {
                models = try await client.listModels(timeoutSeconds: 6)
            } catch InferenceError.httpStatus(let code, _) where (code == 404 || code == 405) && !trimmedModelID.isEmpty {
                // Some OpenAI-compatible gateways omit `/models`, so let the warm-up below test the configured model.
                models = []
            }
            if server == config.serverBaseURL { discoveredModels = models }
            guard check == serverCheck else { return }

            if trimmedModelID.isEmpty {
                guard let only = models.first(where: { $0.status == "loaded" }) ?? (models.count == 1 ? models[0] : nil) else {
                    report(.warning, models.isEmpty ? "Connected — enter a model ID" : "Connected — choose from Models (\(models.count))")
                    return
                }
                config.modelID = only.id
                saveConfig()
                await coordinator?.updateConfig(config)
                guard check == serverCheck else { return }
            } else if !models.isEmpty, !models.contains(where: { $0.id == trimmedModelID }) {
                // M5: Never silently swap the user's configured model; report a clear status warning if missing.
                let avail = models.map(\.id).prefix(3).joined(separator: ", ")
                CtrlLogger.shared.warn("app", "Model '\(trimmedModelID)' is not in the server's list (which starts: \(avail))")
                // Cloud providers accept names they do not list, such as aliases, so there the warm-up decides.
                guard !APIEndpointAuth.isLocalOrLANHost(server) else {
                    report(.warning, "Model '\(trimmedModelID)' not found — select from Models (\(models.count))")
                    return
                }
            }

            guard let coord = coordinator else {
                report(.error, agentInitError ?? "Agent not initialized")
                return
            }
            let model = config.modelID
            let warm = try await coord.warmUpThread()
            guard check == serverCheck else { return }
            let ttft = warm.ttftMs.map { String(format: "%.0fms", $0) } ?? "ready"
            report(.ready, "\(model) • Ready (warmed \(ttft))")
            CtrlLogger.shared.info("app", "Connected to \(server.absoluteString): \(model) warmed in \(ttft)")
        } catch {
            guard check == serverCheck else { return }
            CtrlLogger.shared.warn("app", "Server check failed at \(server.absoluteString): \(error)")
            let msg = Self.conciseServerError(error)
            if case InferenceError.httpStatus(let code, _) = error, code == 401 || code == 403 {
                report(.error, hasInferenceAPIKey
                    ? "Authentication failed (HTTP \(code)) — check API key"
                    : "No API key saved for \(server.host() ?? "this server") (HTTP \(code))")
            } else if APIEndpointAuth.isLocalOrLANHost(server),
                msg.localizedCaseInsensitiveContains("offline") || msg.localizedCaseInsensitiveContains("not permitted") {
                report(.error, "Local Network blocked or offline (check System Settings > Privacy & Security > Local Network)")
            } else {
                report(.error, msg)
            }
        }
    }

    private var trimmedModelID: String { config.modelID.trimmingCharacters(in: .whitespacesAndNewlines) }

    func resetThreadAndWarmUp() async {
        cancelIdleCompaction()
        utteranceQueue.clear()
        guard let coord = coordinator else { return }
        let check = beginServerCheck("Warming up \(config.modelID)…")
        do {
            try await coord.resetThread()
            reloadMemorySnapshots()
            let warm = try await coord.warmUpThread()
            guard check == serverCheck else { return }
            let ttft = warm.ttftMs.map { String(format: "%.0fms", $0) } ?? "ok"
            serverConnectionState = .ready
            serverStatusText = "\(config.modelID) • New thread (\(ttft))"
            setHUD(.idle)
        } catch {
            guard check == serverCheck else { return }
            serverConnectionState = .error
            serverStatusText = "Reset failed: \(Self.conciseServerError(error))"
            CtrlLogger.shared.warn("app", "Thread reset/warmup failed: \(error)")
        }
    }

    // MARK: - Running Commands (Voice or Command Bar)

    func submitUserRequest(_ rawText: String, source: TurnInputSource = .commandBar) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        // Instant local voice recourse (works in both Live Mode and Push-to-Talk).
        if let cmd = LiveVoiceCommand.match(text) {
            switch cmd {
            case .dismissHUD:
                dismissHUD()
                flushQueuedUtterancesIfReady()
                return
            case .pause:
                pauseLiveListening(cancelActiveTurn: true)
                return
            case .resume where isLiveListening:
                resumeLiveListening()
                flushQueuedUtterancesIfReady()
                return
            case .stopLive where isLiveListening:
                haltInFlightWork(reason: "voice mute command")
                stopLiveListening(disablePersisted: true)
                setHUD(.acting(status: "Live listening off"))
                scheduleAutoDismiss(after: 1.2)
                return
            default:
                break
            }
        }

        // Tier 0 `"stop"` / `"cancel"` / `"be quiet"` ALWAYS preempts immediately ahead of excluded-app checks!
        if Tier0Matcher.match(text) == .cancel {
            utteranceQueue.clear()
            watchWakeupTask?.cancel()
            watchWakeupTask = nil
            queuedWatchWakeups.removeAll()
            queuedTurnSource = .liveVoice
            speaker.stop()
            if let coord = coordinator {
                Task { await coord.cancelCurrentTurn(reason: "Tier 0 stop command") }
            }
            setHUD(.acting(status: "Stopped"))
            scheduleAutoDismiss(after: 1.0)
            return
        }

        guard let coord = coordinator else {
            setHUD(.error("Agent not initialized (check prompts/system.md and DB)."))
            return
        }

        // Mid-turn context injection: when a turn is already running (and we aren't waiting on TTS playback),
        // inject the new context directly into the active turn's tool-boundary mailbox without interrupting!
        if isTurnRunning && !speaker.isSpeaking && !speaker.hasPendingSpeech {
            let capturedAt = Date()
            Task { [weak self] in
                guard let self else { return }
                let injected = await coord.injectMidTurnContext(text, source: source, timestamp: capturedAt)
                if injected {
                    if !self.isCapturingVoice {
                        self.setHUD(.acting(status: "Added context: \(text.prefix(48))"))
                    }
                    self.notifyHUDUpdated()
                } else {
                    // Turn finished right as we injected — fall back to fresh queue/dispatch cleanly.
                    self.enqueueOrDispatchFollowUp(text, source: source, timestamp: capturedAt, coordinator: coord)
                }
            }
            return
        }

        // If a spoken reply is still playing/synthesizing, queue follow-ups with timestamps cleanly.
        if isTurnRunning || speaker.isSpeaking || speaker.hasPendingSpeech {
            if utteranceQueue.isEmpty || source != .liveVoice {
                queuedTurnSource = source
            }
            utteranceQueue.enqueue(text, at: Date())
            notifyHUDUpdated()
            return
        }

        // Preserve strict chronological order if earlier follow-ups are still sitting in the queue.
        if !utteranceQueue.isEmpty {
            let effectiveSource = (source != .liveVoice) ? source : queuedTurnSource
            utteranceQueue.enqueue(text, at: Date())
            queuedTurnSource = .liveVoice
            let drained = utteranceQueue.drainFresh()
            if !drained.droppedTexts.isEmpty {
                let msg = "Skipped old queued request(s): \(drained.droppedTexts.joined(separator: "; "))"
                CtrlLogger.shared.warn("app", msg)
                announceDirectNotice(promptLabel: "Skipped old request", message: msg)
            }
            if let merged = drained.text {
                notifyHUDUpdated()
                dispatchTurn(merged, source: effectiveSource, coordinator: coord)
            }
            return
        }

        dispatchTurn(text, source: source, coordinator: coord)
    }

    private func enqueueOrDispatchFollowUp(_ text: String, source: TurnInputSource, timestamp: Date, coordinator coord: TurnCoordinator) {
        if isTurnRunning || speaker.isSpeaking || speaker.hasPendingSpeech {
            if utteranceQueue.isEmpty || source != .liveVoice {
                queuedTurnSource = source
            }
            utteranceQueue.enqueue(text, at: timestamp)
            notifyHUDUpdated()
        } else {
            dispatchTurn(text, source: source, coordinator: coord)
        }
    }

    private func flushQueuedUtterancesIfReady() {
        guard !isTurnRunning, !pttActive, !liveSessionStarted,
              !speaker.isSpeaking, !speaker.hasPendingSpeech,
              let coord = coordinator else { return }
        let drained = utteranceQueue.drainFresh()
        if !drained.droppedTexts.isEmpty {
            let msg = "Skipped old queued request(s): \(drained.droppedTexts.joined(separator: "; "))"
            CtrlLogger.shared.warn("app", msg)
            announceDirectNotice(promptLabel: "Skipped old request", message: msg)
        }
        if let merged = drained.text {
            let source = queuedTurnSource
            queuedTurnSource = .liveVoice
            notifyHUDUpdated()
            dispatchTurn(merged, source: source, coordinator: coord)
            return
        }
        if !queuedWatchWakeups.isEmpty {
            scheduleWatchWakeupFlush()
        }
    }

    private func enqueueWatchWakeup(_ wakeup: PendingWatchWakeup) {
        if queuedWatchWakeups.count >= 8 {
            let msg = "Watch follow-up dropped (too many pending follow-ups): \(wakeup.watchLabel)."
            CtrlLogger.shared.warn("watch", msg)
            announceDirectNotice(promptLabel: "Watch follow-up dropped", message: msg)
            return
        }
        queuedWatchWakeups.append(wakeup)
        scheduleWatchWakeupFlush()
    }

    /// Finding #3: Waits until the user is idle (>= 2s since last mouse/keyboard event), not capturing voice,
    /// not speaking, and not focused on an Excluded App before launching a background `wakeup="agent"` turn.
    private func scheduleWatchWakeupFlush() {
        guard !queuedWatchWakeups.isEmpty else {
            watchWakeupTask?.cancel()
            watchWakeupTask = nil
            return
        }
        guard watchWakeupTask == nil else { return }
        let taskID = UUID()
        watchWakeupTaskID = taskID
        watchWakeupTask = Task { [weak self] in
            defer {
                if let self, self.watchWakeupTaskID == taskID {
                    self.watchWakeupTask = nil
                }
            }
            var missingCoordChecks = 0
            while !Task.isCancelled {
                guard let self, !self.queuedWatchWakeups.isEmpty else { return }
                guard let coord = self.coordinator else {
                    missingCoordChecks += 1
                    if missingCoordChecks >= 20 {
                        let dropped = self.queuedWatchWakeups.removeFirst()
                        let msg = "Watch follow-up dropped (agent not initialized): \(dropped.watchLabel)."
                        CtrlLogger.shared.error("watch", msg)
                        self.announceDirectNotice(promptLabel: "Watch follow-up dropped", message: msg)
                        missingCoordChecks = 0
                    }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    continue
                }
                missingCoordChecks = 0

                let frontExcluded: Bool = {
                    guard let frontBundle = Apps.frontmost?.bundleIdentifier else { return false }
                    return SafetyGate.isExcluded(
                        bundleID: frontBundle,
                        appName: Apps.frontmost?.localizedName,
                        excludedBundleIDs: self.config.excludedBundleIDs
                    )
                }()
                let ready = !self.isTurnRunning
                    && !self.pttActive
                    && !self.liveSessionStarted
                    && !self.speaker.isSpeaking
                    && !self.speaker.hasPendingSpeech
                    && self.utteranceQueue.isEmpty
                    && !frontExcluded
                    && self.inputMonitor.idleForSeconds >= self.watchWakeupIdleThresholdSeconds

                if ready {
                    let next = self.queuedWatchWakeups.removeFirst()
                    self.dispatchTurn(
                        next.instruction,
                        source: .watch,
                        taintUntrustedContent: next.taint,
                        watchEventDetail: "[Background Watch Triggered: \(next.watchLabel)] \(next.eventDetail)",
                        watchWakeup: next,
                        coordinator: coord
                    )
                    return
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    private func announceDirectNotice(promptLabel: String, message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        do {
            try replyLog.append(prompt: promptLabel, reply: trimmed)
        } catch {
            CtrlLogger.shared.error("replies", "Failed to append watch notification to reply log: \(error)")
        }
        let userTalkingNow = isCapturingVoice
        let showPanel = !config.ttsEnabled || config.showAnswerPanelWithTTS || userTalkingNow
        if showPanel {
            answerDeck.finishTurn(turnID: UUID(), prompt: promptLabel, finalText: trimmed)
            ensureAnswerExpiryTimer()
            notifyHUDUpdated()
        }
        if config.ttsEnabled && !userTalkingNow {
            let cleaned = SpeechTextSanitizer.cleanForSpeech(trimmed)
            if !cleaned.isEmpty {
                speaker.speakSentence(cleaned, config: config)
            }
        }
    }

    private func handleWatchEvent(_ event: WatchEvent) {
        refreshActiveWatches()
        if event.kind == .triggered && event.watch.wakeup == .agent {
            let instruction = event.watch.onTrigger?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            enqueueWatchWakeup(PendingWatchWakeup(
                watchLabel: event.watch.label,
                eventDetail: event.detail,
                instruction: instruction,
                taint: event.carriesUntrustedContent
            ))
            return
        }

        // Zero-LLM direct notification (`wakeup == .notify`, `.timedOut`, or `.failed`).
        announceDirectNotice(promptLabel: "Watch: \(event.watch.label)", message: event.detail)
    }

    func refreshActiveWatches() {
        Task { [weak self] in
            guard let self else { return }
            let list = await self.watchManager.listWatches()
            self.activeWatches = list
        }
    }

    func cancelAllWatches() {
        Task { [weak self] in
            guard let self else { return }
            let count = await self.watchManager.cancelAllWatches()
            self.activeWatches = []
            self.watchWakeupTask?.cancel()
            self.watchWakeupTask = nil
            self.queuedWatchWakeups.removeAll()
            self.setHUD(.acting(status: count == 1 ? "Cancelled 1 watch" : "Cancelled \(count) watches"))
            self.scheduleAutoDismiss(after: 1.5)
        }
    }

    private func dispatchTurn(
        _ text: String,
        source: TurnInputSource,
        taintUntrustedContent: Bool = false,
        watchEventDetail: String? = nil,
        watchWakeup: PendingWatchWakeup? = nil,
        coordinator coord: TurnCoordinator
    ) {
        // Respect excluded apps (e.g. password managers) before touching AX or posting input!
        if let frontBundle = Apps.frontmost?.bundleIdentifier,
           SafetyGate.isExcluded(bundleID: frontBundle, appName: Apps.frontmost?.localizedName, excludedBundleIDs: config.excludedBundleIDs) {
            if let wakeup = watchWakeup {
                // Finding #3: Never silently drop a watch follow-up when an Excluded App is momentarily focused.
                queuedWatchWakeups.insert(wakeup, at: 0)
                scheduleWatchWakeupFlush()
                return
            }
            setHUD(.error("Paused: \(Apps.frontmost?.localizedName ?? frontBundle) is in Excluded Apps."))
            scheduleAutoDismiss(after: 2.5)
            return
        }

        cancelIdleCompaction()
        pillDismissTask?.cancel()
        speaker.stop()
        activeTurnCount += 1
        let turnID = UUID()
        onStatusGlyphAccentChanged?(true)
        setHUD(.acting(status: watchWakeup.map { "Watch: \($0.watchLabel)" } ?? text))

        Task {
            defer {
                self.activeToolName = nil
                self.activeTurnCount = max(0, self.activeTurnCount - 1)
                self.onStatusGlyphAccentChanged?(self.isTurnRunning || self.isLiveListening || self.speaker.isSpeaking)
                self.flushQueuedUtterancesIfReady()
            }
            let result = await coord.runTurn(
                userText: text,
                captureAX: true,
                inputSource: source,
                taintUntrustedContent: taintUntrustedContent,
                watchEventDetail: watchEventDetail,
                onEvent: { [weak self] event in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        switch event {
                        case .textDelta:
                            // Final output is structured JSON validated before display/speech; never render raw deltas.
                            break
                        case .toolStarted(let name, _):
                            self.activeToolName = name
                            self.setHUD(.acting(status: Self.friendlyToolStatus(name)))
                        case .toolFinished(_, _, _):
                            self.activeToolName = nil
                        case .status(let s):
                            self.setHUD(.acting(status: s))
                        case .reasoning(let s):
                            self.setHUD(.thinking(status: s))
                        }
                    }
                }
            )

            self.reloadTraces()
            self.reloadSkills()
            self.refreshActiveWatches()
            self.scheduleIdleCompaction()

            if !result.unconsumedInjections.isEmpty {
                for inj in result.unconsumedInjections {
                    if self.utteranceQueue.isEmpty || inj.source != .liveVoice {
                        self.queuedTurnSource = inj.source
                    }
                    self.utteranceQueue.enqueue(inj.text, at: inj.timestamp)
                }
            }
            if !result.droppedStaleInjections.isEmpty {
                let msg = "Skipped an old request: \(result.droppedStaleInjections.joined(separator: "; "))"
                self.announceDirectNotice(promptLabel: "Skipped old request", message: msg)
            }

            switch result.status {
            case .completed:
                let showPanel = !self.config.ttsEnabled || self.config.showAnswerPanelWithTTS
                let userTalkingNow = self.isCapturingVoice
                let willSpeak = self.config.ttsEnabled && !result.speakText.isEmpty && !userTalkingNow
                // If a reply lands while the user is actively speaking (Live or PTT), NEVER talk over
                // them or clobber their open dictation session — surface the reply visually instead.
                let fallbackPrintForVoiceCollision = self.config.ttsEnabled && !result.speakText.isEmpty && userTalkingNow
                let panelText: String = {
                    if fallbackPrintForVoiceCollision {
                        return result.printText.isEmpty ? result.speakText : result.answerText
                    }
                    return result.printText
                }()
                let willPrint = (showPanel || fallbackPrintForVoiceCollision) && !panelText.isEmpty

                if willPrint {
                    self.answerDeck.finishTurn(turnID: turnID, prompt: text, finalText: panelText)
                    self.ensureAnswerExpiryTimer()
                } else {
                    self.answerDeck.stopStreaming(turnID: turnID)
                    self.ensureAnswerExpiryTimer()
                }

                if willSpeak {
                    var sentenceBuf = SentenceStreamBuffer()
                    var sentences = sentenceBuf.append(result.speakText)
                    sentences.append(contentsOf: sentenceBuf.flushRemaining())
                    if sentences.isEmpty {
                        let cleaned = SpeechTextSanitizer.cleanForSpeech(result.speakText)
                        if !cleaned.isEmpty {
                            sentences = [cleaned]
                        }
                    }
                    for sentence in sentences {
                        self.speaker.speakSentence(sentence, config: self.config)
                    }
                }

                if !result.answerText.isEmpty {
                    do {
                        try self.replyLog.append(prompt: text, reply: result.answerText)
                    } catch {
                        CtrlLogger.shared.error("replies", "Failed to append reply log: \(error)")
                    }
                }

                if userTalkingNow {
                    // Keep the active `.listening` HUD undisturbed while the user finishes speaking.
                    self.notifyHUDUpdated()
                } else if willPrint || willSpeak {
                    self.setHUD(.idle)
                } else {
                    self.setHUD(.acting(status: "Done"))
                    self.scheduleAutoDismiss(after: 1.0)
                }
            case .ignored:
                // Non-ctrl room audio in Live Mode: disappear invisibly with zero "Done" flash, speech, or panel.
                self.answerDeck.stopStreaming(turnID: turnID)
                self.ensureAnswerExpiryTimer()
                if !self.isCapturingVoice {
                    self.setHUD(.idle)
                }
            case .tier0Executed:
                self.answerDeck.stopStreaming(turnID: turnID)
                self.ensureAnswerExpiryTimer()
                self.setHUD(.acting(status: result.answerText))
                self.scheduleAutoDismiss(after: 0.9)
            case .cancelled:
                self.speaker.stop()
                self.answerDeck.stopStreaming(turnID: turnID)
                self.ensureAnswerExpiryTimer()
                if var interruptedWakeup = watchWakeup, result.error == "user takeover" {
                    // Finding #3: User touched mouse/keyboard during a background watch follow-up — re-queue for next idle!
                    interruptedWakeup.attempts += 1
                    if interruptedWakeup.attempts < self.maxWatchWakeupAttempts {
                        self.queuedWatchWakeups.insert(interruptedWakeup, at: 0)
                        self.setHUD(.acting(status: "Paused watch follow-up — will retry when idle"))
                        self.scheduleAutoDismiss(after: 1.8)
                    } else {
                        self.announceDirectNotice(
                            promptLabel: "Watch follow-up interrupted",
                            message: "Watch follow-up '\(interruptedWakeup.watchLabel)' was interrupted \(interruptedWakeup.attempts) times and was dropped."
                        )
                    }
                } else {
                    self.utteranceQueue.clear()
                    if result.error?.contains("pause_listening") == true || self.isLivePaused {
                        self.setHUD(.acting(status: self.isLiveListening ? "Paused — say \"resume control\"" : "Paused"))
                        self.scheduleAutoDismiss(after: 1.4)
                    } else if result.error?.contains("stop_listening") == true {
                        self.setHUD(.acting(status: "Live listening off"))
                        self.scheduleAutoDismiss(after: 1.2)
                    } else {
                        self.setHUD(.acting(status: "Stopped"))
                        self.scheduleAutoDismiss(after: 1.0)
                    }
                }
            case .failed, .limitReached, .stuckAborted:
                self.answerDeck.stopStreaming(turnID: turnID)
                self.ensureAnswerExpiryTimer()
                self.setHUD(.error(result.error ?? "Action failed"))
                self.scheduleAutoDismiss(after: 3.0)
            }
        }
    }

    func toggleTTS() {
        applyConfig { $0.ttsEnabled.toggle() }
    }

    func testTTSVoice() {
        speaker.stop()
        speaker.speakSentence("Hey, I'm control. Ready when you are.", config: config)
    }

    func dismissHUD() {
        pillDismissTask?.cancel()
        stopAnswerExpiryTimer()
        speaker.stop()
        isHUDHovered = false
        answerDeck.dismiss()
        if !isTurnRunning && !isCapturingVoice {
            setHUD(.idle)
        } else {
            notifyHUDUpdated()
        }
    }

    func reopenLastAnswer() {
        answerDeck.reopenLatest()
        ensureAnswerExpiryTimer()
        notifyHUDUpdated()
    }

    func setHUDHovered(_ hovered: Bool) {
        isHUDHovered = hovered
    }

    private func ensureAnswerExpiryTimer() {
        guard answerDeck.hasExpiringEntries else {
            stopAnswerExpiryTimer()
            return
        }
        guard answerExpiryTask == nil else { return }
        answerExpiryTask = Task { [weak self] in
            let tickSeconds = 0.4
            let tickNanos = UInt64(tickSeconds * 1_000_000_000)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: tickNanos)
                guard !Task.isCancelled, let self else { break }
                if self.isHUDHovered {
                    self.answerDeck.shiftExpirations(by: tickSeconds)
                } else if self.answerDeck.pruneExpired(at: Date()) {
                    self.notifyHUDUpdated()
                }
                if !self.answerDeck.isVisible {
                    break
                }
            }
            await MainActor.run { [weak self] in
                self?.answerExpiryTask = nil
            }
        }
    }

    private func stopAnswerExpiryTimer() {
        answerExpiryTask?.cancel()
        answerExpiryTask = nil
    }

    func openRepliesLog() {
        let url = replyLog.fileURL
        if !FileManager.default.fileExists(atPath: url.path) {
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? Data("# ctrl Replies Log\n\n".utf8).write(to: url)
        }
        NSWorkspace.shared.open(url)
    }

    // MARK: - Voice Input: Push-to-Talk (`⌃ Control`) & Hands-Free Live Mode

    func toggleLiveListening() {
        if isLiveListening {
            stopLiveListening(disablePersisted: true)
        } else {
            if !config.liveVADEnabled {
                config.liveVADEnabled = true
                try? configStore.save(config)
            }
            startLiveListening()
        }
    }

    /// H5: Single unified audio chunk router for both Push-to-Talk and Hands-Free Live Mode
    /// so holding `⌃` while Live is active smoothly takes over the mic without dropping frames.
    private func configureMicRouter() {
        mic.deviceID = resolvedMicrophoneDeviceID()
        mic.onReady = { [weak self] in
            guard let self, self.pttActive, self.listeningGate.micBecameReady(at: self.clock.now()) else { return }
            self.playReadyChime()
        }
        mic.onChunk = { [weak self] pcm in
            guard let self else { return }
            _ = self.micAudioWatch.pcm(now: self.clock.now())
            if self.pttActive {
                self.handlePTTChunk(pcm)
            } else if self.isLiveListening {
                self.handleLiveVADChunk(pcm)
            }
        }
    }

    /// Restarts Live Mode on the microphone now selected in `config`, going back to `previous` if that one cannot start.
    private func switchLiveMicrophone(revertingTo previous: (uid: String?, id: UInt32?)) {
        let wanted = (uid: config.microphoneDeviceUID, id: config.microphoneDeviceID)
        configureMicRouter()
        Task {
            do {
                try await mic.start()
                if isLiveListening { startMicWatchdog() }
            } catch is CancellationError {
                CtrlLogger.shared.info("audio", "Microphone switch superseded before it finished")
            } catch {
                CtrlLogger.shared.error("audio", "Failed to switch microphone: \(error)")
                guard isLiveListening else { return }
                // The user may have picked yet another microphone while this one was starting. If so, that is the one to try.
                let reverting = wanted == (config.microphoneDeviceUID, config.microphoneDeviceID)
                if reverting {
                    config.microphoneDeviceUID = previous.uid
                    config.microphoneDeviceID = previous.id
                    do {
                        try configStore.save(config)
                    } catch {
                        CtrlLogger.shared.error("app", "Failed to save config: \(error)")
                    }
                }
                configureMicRouter()
                do {
                    try await mic.start()
                    guard isLiveListening else { return }
                    startMicWatchdog()
                    if reverting {
                        setHUD(.error("Microphone switch failed; reverted to previous mic."))
                        scheduleAutoDismiss(after: 3.0)
                    }
                } catch is CancellationError {
                    CtrlLogger.shared.info("audio", "Second microphone switch superseded before it finished")
                } catch {
                    CtrlLogger.shared.error("audio", "Second microphone switch failed: \(error)")
                    liveMicFailed("Microphone switch failed: \(error.localizedDescription)")
                }
            }
        }
    }

    /// Turns Live Mode off, without changing the saved preference, because its microphone could not be started.
    private func liveMicFailed(_ message: String) {
        isLiveListening = false
        isLivePaused = false
        stopMicWatchdog()
        onStatusGlyphAccentChanged?(isTurnRunning)
        setHUD(.error(message))
        scheduleAutoDismiss(after: 3.5)
    }

    private func migrateLegacyMicrophoneIDIfNeeded() {
        if config.microphoneDeviceUID == nil, let legacyID = config.microphoneDeviceID,
           let uid = AudioDeviceCatalog.deviceUID(forID: legacyID) {
            config.microphoneDeviceUID = uid
            try? configStore.save(config)
        }
        _ = resolvedMicrophoneDeviceID()
    }

    /// Resolves persisted `microphoneDeviceUID` to its current runtime CoreAudio `AudioDeviceID`.
    /// Surfaces a clear notice in `micStatus` if the selected microphone is currently disconnected.
    func resolvedMicrophoneDeviceID() -> UInt32? {
        guard let uid = config.microphoneDeviceUID?.trimmingCharacters(in: .whitespacesAndNewlines), !uid.isEmpty else {
            micStatus = nil
            return nil
        }
        if let id = AudioDeviceCatalog.deviceID(forUID: uid) {
            micStatus = nil
            return id
        }
        micStatus = "Selected microphone is not connected — using System Default."
        CtrlLogger.shared.warn("audio", "Saved microphone UID '\(uid)' not found; falling back to System Default")
        return nil
    }

    private func startMicWatchdog() {
        stopMicWatchdog()
        micAudioWatch.start(now: clock.now())
        micWatchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled, let self else { break }
                guard self.isLiveListening && !self.pttActive && self.mic.running else { continue }
                if self.micAudioWatch.check(now: self.clock.now()) {
                    CtrlLogger.shared.warn("audio", "Microphone PCM stream stalled for >3s; restarting MicStreamer")
                    self.speaker.stop()
                    self.mic.stop()
                    self.configureMicRouter()
                    do {
                        try await self.mic.start()
                        // Live may have been turned off during the restart, which also ends this watchdog.
                        guard !Task.isCancelled else { break }
                        self.micAudioWatch.start(now: self.clock.now())
                    } catch is CancellationError {
                        CtrlLogger.shared.info("audio", "Microphone was stopped during stall recovery")
                    } catch {
                        CtrlLogger.shared.error("audio", "Microphone stall recovery failed: \(error)")
                        self.liveMicFailed("Microphone stalled and failed to restart: \(error.localizedDescription)")
                        break
                    }
                }
            }
        }
    }

    private func stopMicWatchdog() {
        micWatchTask?.cancel()
        micWatchTask = nil
        micAudioWatch.stop()
    }

    private func playReadyChime() {
        let press = pttPress
        let started = mic.playCue(ReadyChime.wavData) { [weak self] in
            Task { @MainActor [weak self] in self?.handleReadyChimeEnded(press: press) }
        }
        guard !started else { return }
        guard mic.engineRunning else {
            // An audio device change stops the engine and `MicStreamer` rebuilds it, so chime once that one is ready.
            CtrlLogger.shared.warn("audio", "Audio engine stopped before the ready chime; waiting for it to restart")
            pttPress = listeningGate.arm()
            return
        }
        CtrlLogger.shared.error("audio", "Ready chime failed to play; listening without it")
        handleReadyChimeEnded(press: press)
    }

    private func handleReadyChimeEnded(press: UInt64) {
        guard listeningGate.chimeEnded(press: press) else { return }
        showPTTListening()
    }

    private func showPTTListening() {
        let ms = Int(((clock.now() - pttStartedAt) * 1000).rounded())
        CtrlLogger.shared.info("audio", "Push-to-Talk listening \(ms)ms after hold threshold")
        setHUD(.listening(transcript: "Listening…", level: 0, liveMode: false))
    }

    private func handlePTTChunk(_ pcm: Data) {
        switch listeningGate.audioArrived(at: clock.now(), micReady: mic.isReady) {
        case .drop:
            return
        case .playChime:
            playReadyChime()
            return
        case .playChimeDespiteSilence:
            CtrlLogger.shared.warn(
                "audio", "Microphone sent only silence for \(listeningGate.silenceLimitSeconds)s; it may be muted"
            )
            playReadyChime()
            return
        case .keepAfterStall:
            CtrlLogger.shared.warn("audio", "Ready chime never reported finishing; listening anyway")
            showPTTListening()
        case .keepAfterChime:
            showPTTListening()
        case .keep:
            break
        }
        if config.sttBackend == .openAICompatible {
            remoteSTTPCMBuffer.append(pcm)
        } else {
            streamingSTT?.appendPCM24kMono(pcm)
        }
        let samples = pcm.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let lvl = AudioLevel.level(samples)
        if case .listening(let txt, _, let live) = hudState {
            setHUD(.listening(transcript: txt, level: lvl, liveMode: live))
        }
    }

    func startLiveListening() {
        guard !isLiveListening else { return }
        guard MicStreamer.permission == .authorized else {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor [weak self] in
                    self?.refreshPermissionsAndDevices()
                    if granted { self?.startLiveListening() }
                }
            }
            return
        }
        isLiveListening = true
        isLivePaused = false
        liveSessionStarted = false
        liveHasTranscript = false
        eosDetector.reset()
        preRoll = AudioPreRollBuffer(maxChunks: 20)
        onStatusGlyphAccentChanged?(true)

        configureMicRouter()
        onHUDStateChanged?(hudState)
        Task {
            do {
                try await mic.start()
                if isLiveListening { startMicWatchdog() }
            } catch is CancellationError {
                CtrlLogger.shared.info("audio", "Live Mode's microphone was stopped before it was ready")
            } catch {
                CtrlLogger.shared.error("audio", "startLiveListening mic.start failed: \(error)")
                guard isLiveListening else { return }
                liveMicFailed("Microphone error: \(error.localizedDescription)")
            }
        }
    }

    private func haltInFlightWork(reason: String) {
        utteranceQueue.clear()
        watchWakeupTask?.cancel()
        watchWakeupTask = nil
        queuedTurnSource = .liveVoice
        speaker.stop()
        if let coord = coordinator {
            Task { await coord.cancelCurrentTurn(reason: reason) }
        }
    }

    func pauseLiveListening(cancelActiveTurn: Bool = true) {
        if cancelActiveTurn {
            haltInFlightWork(reason: "voice pause command")
        } else {
            utteranceQueue.clear()
            watchWakeupTask?.cancel()
            watchWakeupTask = nil
            speaker.stop()
        }
        voiceGeneration &+= 1
        cancelAllPendingFinalizations()
        if isLiveListening {
            isLivePaused = true
            liveSessionStarted = false
            liveHasTranscript = false
            streamingSTT?.cancel()
            streamingSTT = nil
            streamingStartTask?.cancel()
            streamingStartTask = nil
            eosDetector.reset()
            onStatusGlyphAccentChanged?(isTurnRunning)
            setHUD(.acting(status: "Paused — say \"resume control\""))
            scheduleAutoDismiss(after: 1.4)
        } else {
            setHUD(.acting(status: "Paused"))
            scheduleAutoDismiss(after: 1.2)
        }
    }

    func resumeLiveListening() {
        guard isLiveListening, isLivePaused else { return }
        voiceGeneration &+= 1
        cancelAllPendingFinalizations()
        isLivePaused = false
        liveSessionStarted = false
        liveHasTranscript = false
        streamingSTT?.cancel()
        streamingSTT = nil
        streamingStartTask?.cancel()
        streamingStartTask = nil
        eosDetector.reset()
        onStatusGlyphAccentChanged?(true)
        setHUD(.acting(status: "Resumed"))
        scheduleAutoDismiss(after: 1.0)
    }

    /// Stops Hands-Free Live Mode. Pass `disablePersisted: true` for explicit user stop actions
    /// (`Stop` button, `Esc Esc`, `"stop listening"` / `"mute control"`, menu toggle) and `false`
    /// for app shutdown (M1: quitting preserves the user's saved Live preference).
    func stopLiveListening(disablePersisted: Bool = true) {
        let wasLive = isLiveListening
        isLiveListening = false
        isLivePaused = false
        liveSessionStarted = false
        liveHasTranscript = false
        if disablePersisted && config.liveVADEnabled {
            config.liveVADEnabled = false
            try? configStore.save(config)
        }
        guard wasLive else { return }
        if !pttActive {
            stopMicWatchdog()
            streamingSTT?.cancel()
            streamingSTT = nil
            streamingStartTask?.cancel()
            streamingStartTask = nil
            speaker.stop()
            mic.stop()
            onStatusGlyphAccentChanged?(isTurnRunning)
        }
        if case .listening = hudState {
            setHUD(.idle)
        } else {
            onHUDStateChanged?(hudState)
        }
    }

    private func handleLiveVADChunk(_ pcm: Data) {
        let samples = pcm.withUnsafeBytes { raw -> [Int16] in
            let ptr = raw.bindMemory(to: Int16.self)
            return Array(ptr)
        }
        let rms = AudioLevel.rms(samples)
        let level = AudioLevel.level(samples)
        let now = clock.now()
        let paused = isLivePaused

        // Voice barge-in while ctrl is actively speaking:
        // Hardware Voice Processing IO (AEC) cancels ctrl's own playback from the mic ONLY when
        // playing through the integrated VPIO engine (`speaker.isPlayingIntegratedVPIO`).
        if speaker.isSpeaking {
            if paused {
                bargeInDetector.reset()
                eosDetector.reset()
                preRoll = AudioPreRollBuffer(maxChunks: 20)
                return
            }

            // If an existing live dictation session is somehow already open, keep feeding it!
            if liveSessionStarted {
                if config.sttBackend == .openAICompatible {
                    remoteSTTPCMBuffer.append(pcm)
                } else {
                    streamingSTT?.appendPCM24kMono(pcm)
                }
            } else {
                // Keep a tight ~240 ms (6-chunk) rolling buffer of the user's interrupting onset.
                if preRoll.maxChunks != 6 {
                    preRoll = AudioPreRollBuffer(maxChunks: 6)
                }
                preRoll.append(pcm)
            }
            bargeInDetector.aecEnabled = mic.voiceProcessingActive && speaker.isPlayingIntegratedVPIO

            if bargeInDetector.feed(
                rms: rms,
                ambientNoiseFloor: eosDetector.noiseFloorRMS,
                playbackRMS: speaker.currentOutputRMS,
                isSpeaking: true,
                at: now
            ) {
                CtrlLogger.shared.info(
                    "voice",
                    "Voice barge-in triggered (rms=\(String(format: "%.4f", rms)), aec=\(bargeInDetector.aecEnabled)); interrupting speech"
                )
                cancelIdleCompaction()
                utteranceQueue.clear()
                speaker.stop(skipEchoCooldown: true)

                // Continue an already-open dictation session, or open one carrying the pre-roll onset frames.
                if !liveSessionStarted {
                    eosDetector.forceStartSpeaking(at: now)
                    liveSessionStarted = true
                    liveHasTranscript = false
                    remoteSTTPCMBuffer.removeAll(keepingCapacity: true)
                    var preRollBytes = Data()
                    for chunk in preRoll.drain() {
                        remoteSTTPCMBuffer.append(chunk)
                        preRollBytes.append(chunk)
                    }
                    preRoll = AudioPreRollBuffer(maxChunks: 20)
                    setHUD(.listening(transcript: "Listening…", level: level, liveMode: true))
                    if config.sttBackend == .appleDictation {
                        startStreamingDictation(liveMode: true, preRollPCM: preRollBytes, silentWhilePaused: false)
                    }
                }
            }
            return
        }

        // Brief post-speech room-reverb tail guard after TTS finishes naturally (bypassed on active barge-in).
        // Keep filling preRoll during this short window so quick replies right after ctrl finishes never lose their first word!
        let tailCooldown = mic.voiceProcessingActive ? 0.18 : 0.35
        if speaker.isWithinEchoGuard(cooldownSeconds: tailCooldown) {
            bargeInDetector.reset()
            if !liveSessionStarted {
                if preRoll.maxChunks != 6 {
                    preRoll = AudioPreRollBuffer(maxChunks: 6)
                }
                preRoll.append(pcm)
            }
            return
        }

        bargeInDetector.reset()
        eosDetector.vpioActive = mic.voiceProcessingActive
        if preRoll.maxChunks != 20 {
            preRoll = AudioPreRollBuffer(maxChunks: 20)
        }

        if !liveSessionStarted {
            preRoll.append(pcm)
        } else {
            if config.sttBackend == .openAICompatible {
                remoteSTTPCMBuffer.append(pcm)
            } else {
                streamingSTT?.appendPCM24kMono(pcm)
            }
        }

        let ev = eosDetector.feed(rms: rms, at: now)
        switch ev {
        case .speechStarted:
            CtrlLogger.shared.info("audio", "VAD onset (rms=\(String(format: "%.4f", rms)), floor=\(String(format: "%.4f", eosDetector.noiseFloorRMS)), thr=\(String(format: "%.4f", eosDetector.speechThresholdRMS)))")
            cancelIdleCompaction()
            liveSessionStarted = true
            liveHasTranscript = false
            remoteSTTPCMBuffer.removeAll(keepingCapacity: true)
            var preRollBytes = Data()
            for chunk in preRoll.drain() {
                remoteSTTPCMBuffer.append(chunk)
                preRollBytes.append(chunk)
            }
            // While paused, never show a listening pill or react visually — only listen locally for "resume control".
            if !paused {
                setHUD(.listening(transcript: "Listening…", level: level, liveMode: true))
            }
            if config.sttBackend == .appleDictation {
                startStreamingDictation(liveMode: true, preRollPCM: preRollBytes, silentWhilePaused: paused)
            }
        case .speechEnded:
            liveSessionStarted = false
            let hadText = liveHasTranscript
            liveHasTranscript = false
            finalizeVoiceAndDispatch(liveMode: true, hadLivePartial: hadText, wasPaused: paused)
        case .falseTriggerDiscarded:
            liveSessionStarted = false
            liveHasTranscript = false
            streamingSTT?.cancel()
            streamingSTT = nil
            streamingStartTask?.cancel()
            streamingStartTask = nil
            remoteSTTPCMBuffer.removeAll(keepingCapacity: true)
            if !paused {
                setHUD(.idle)
            }
            flushQueuedUtterancesIfReady()
        case .none:
            if !paused, liveSessionStarted, case .listening(let partial, _, _) = hudState {
                setHUD(.listening(transcript: partial, level: level, liveMode: true))
            }
        }
    }

    private func handlePTTBeginPreCapture() {
        // M2: Do NOT start the microphone on initial modifier-down (<180ms hold threshold) so
        // ordinary `Ctrl+C`, `Ctrl+R`, and `Ctrl+Click` never touch the mic or flash the orange dot.
    }

    private func handlePTTCancelPreCapture() {
        // H7: Also handles slow-chord cancellation (e.g. hold Control > 180ms then press C or click).
        guard pttActive else { return }
        cancelVoiceCapture()
        setHUD(.idle)
        flushQueuedUtterancesIfReady()
    }

    private func handlePTTStartListening() {
        pttStartedAt = clock.now()
        cancelIdleCompaction()
        speaker.stop()
        guard MicStreamer.permission == .authorized else {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor [weak self] in self?.refreshPermissionsAndDevices() }
            }
            setHUD(.error("Grant Microphone access to use Push-to-Talk."))
            scheduleAutoDismiss(after: 2.5)
            return
        }

        // H5: If Live Mode had a partial utterance in flight, cleanly yield the mic to Push-to-Talk.
        if liveSessionStarted {
            liveSessionStarted = false
            liveHasTranscript = false
            streamingSTT?.cancel()
            streamingSTT = nil
            streamingStartTask?.cancel()
            streamingStartTask = nil
            eosDetector.reset()
        }

        configureMicRouter()
        // Speech starts after the ready chime, so audio buffered before it never joins this clip.
        preRoll = AudioPreRollBuffer(maxChunks: 20)
        pttActive = true
        onStatusGlyphAccentChanged?(true)
        pillDismissTask?.cancel()
        remoteSTTPCMBuffer.removeAll(keepingCapacity: true)
        pttPress = listeningGate.arm()
        setHUD(.acting(status: "Get ready…"))

        if config.sttBackend == .appleDictation {
            startStreamingDictation(liveMode: false)
        }
        if !mic.running { startMicForPress(pttPress) }
    }

    /// Starts the microphone while the rest of the app keeps running, so a release or `Esc Esc` during the start takes
    /// effect at once by cancelling it.
    private func startMicForPress(_ press: UInt64) {
        Task {
            do {
                try await mic.start()
            } catch {
                guard pttActive, pttPress == press else { return }
                // M5: Fail loudly instead of displaying "Listening…" when the mic cannot start.
                CtrlLogger.shared.error("audio", "Push-to-Talk mic.start failed: \(error)")
                cancelVoiceCapture()
                setHUD(.error("Microphone failed to start: \(error.localizedDescription)"))
                scheduleAutoDismiss(after: 3.0)
                flushQueuedUtterancesIfReady()
            }
        }
    }

    private func handlePTTFinishListening() {
        guard pttActive else { return }
        guard listeningGate.isOpen else {
            let heldSeconds = clock.now() - pttStartedAt
            let micSilent = listeningGate.isAwaitingAudio && heldSeconds >= Self.pttSilentMicSeconds
            handlePTTCancelPreCapture()
            if micSilent {
                CtrlLogger.shared.error("audio", "Microphone delivered no audio in \(Int(heldSeconds))s of Push-to-Talk")
                setHUD(.error("The microphone sent no audio."))
                scheduleAutoDismiss(after: 3.0)
            } else {
                CtrlLogger.shared.info("audio", "Push-to-Talk released before the ready chime finished; nothing captured")
            }
            return
        }
        if !isLiveListening {
            // Flush final buffered PCM samples into this capture BEFORE clearing `pttActive`
            // so the end of one clip is never dropped or leaked into the next PTT press.
            if let tail = mic.stop(), !tail.isEmpty {
                handlePTTChunk(tail)
            }
            preRoll = AudioPreRollBuffer(maxChunks: 20)
        } else {
            eosDetector.reset()
        }
        pttActive = false
        listeningGate.close()
        finalizeVoiceAndDispatch(liveMode: false, hadLivePartial: true)
    }

    private func cancelVoiceCapture() {
        pttActive = false
        listeningGate.close()
        liveSessionStarted = false
        liveHasTranscript = false
        streamingSTT?.cancel()
        streamingSTT = nil
        streamingStartTask?.cancel()
        streamingStartTask = nil
        if !isLiveListening {
            mic.stop()
            preRoll = AudioPreRollBuffer(maxChunks: 20)
            onStatusGlyphAccentChanged?(isTurnRunning)
        } else {
            eosDetector.reset()
        }
        remoteSTTPCMBuffer.removeAll(keepingCapacity: true)
    }

    private func startStreamingDictation(liveMode: Bool, preRollPCM: Data = Data(), silentWhilePaused: Bool = false) {
        // Never block audio startup on a synchronous AX tree walk (up to 250ms); use fast in-memory hotwords.
        let terms = silentWhilePaused
            ? ["resume control", "resume ctrl", "mute control", "stop listening"]
            : HotwordBuilder.build(
                store: store,
                inventory: inventory,
                activeAXElements: [],
                profileText: profileText
            )
        let session = StreamingDictationSession(
            localeIdentifier: config.sttLocaleIdentifier,
            hotwords: terms,
            preRollPCM24kMono: preRollPCM
        ) { [weak self] text, isFinal in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if liveMode {
                    self.eosDetector.noteTranscriptUpdate(isFinal: isFinal)
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.liveHasTranscript = true
                    }
                    // Immediate deterministic wake/pause/resume reaction on high-confidence streaming partials
                    // so saying "pause control" / "paw control" / "resume control" acts in ~100 ms instead of waiting for EOS.
                    if let immediate = LiveVoiceCommand.matchImmediatePartial(text) {
                        if silentWhilePaused || self.isLivePaused {
                            switch immediate {
                            case .resume where self.isLiveListening:
                                CtrlLogger.shared.info("voice", "Immediate partial voice command: resume (\"\(text)\")")
                                self.resumeLiveListening()
                                self.flushQueuedUtterancesIfReady()
                                return
                            case .stopLive where self.isLiveListening:
                                CtrlLogger.shared.info("voice", "Immediate partial voice command: stopLive (\"\(text)\")")
                                self.haltInFlightWork(reason: "voice mute command")
                                self.stopLiveListening(disablePersisted: true)
                                self.setHUD(.acting(status: "Live listening off"))
                                self.scheduleAutoDismiss(after: 1.2)
                                return
                            case .pause, .dismissHUD:
                                break
                            default:
                                break
                            }
                        } else if self.isLiveListening {
                            switch immediate {
                            case .pause:
                                CtrlLogger.shared.info("voice", "Immediate partial voice command: pause (\"\(text)\")")
                                self.pauseLiveListening(cancelActiveTurn: true)
                                return
                            case .stopLive:
                                CtrlLogger.shared.info("voice", "Immediate partial voice command: stopLive (\"\(text)\")")
                                self.haltInFlightWork(reason: "voice mute command")
                                self.stopLiveListening(disablePersisted: true)
                                self.setHUD(.acting(status: "Live listening off"))
                                self.scheduleAutoDismiss(after: 1.2)
                                return
                            case .resume, .dismissHUD:
                                break
                            }
                        }
                    }
                }
                if !silentWhilePaused, !text.isEmpty, case .listening(_, let lvl, let lm) = self.hudState {
                    self.setHUD(.listening(transcript: text, level: lvl, liveMode: lm))
                }
            }
        }
        self.streamingSTT = session
        self.streamingStartTask = Task {
            do {
                try await session.start()
            } catch {
                CtrlLogger.shared.error("stt", "StreamingDictationSession start failed: \(error)")
                let endsPress = !liveMode && self.pttActive && self.streamingSTT === session
                if endsPress { self.cancelVoiceCapture() }
                if !silentWhilePaused {
                    self.setHUD(.error("Dictation unavailable: \(error.localizedDescription)"))
                    self.scheduleAutoDismiss(after: 2.5)
                }
                if endsPress { self.flushQueuedUtterancesIfReady() }
            }
        }
    }

    private func cancelAllPendingFinalizations() {
        for t in pendingFinalizations {
            t.cancel()
        }
        pendingFinalizations.removeAll()
    }

    private func finalizeVoiceAndDispatch(liveMode: Bool, hadLivePartial: Bool, wasPaused: Bool = false) {
        let backend = config.sttBackend
        let activeSession = streamingSTT
        let startTask = streamingStartTask
        streamingSTT = nil
        streamingStartTask = nil
        let capturedPCM = remoteSTTPCMBuffer
        remoteSTTPCMBuffer.removeAll(keepingCapacity: true)
        let gen = voiceGeneration
        // Chain behind any earlier in-flight finalization so rapid back-to-back utterances
        // finish and submit in strict FIFO order without cancelling each other.
        let previousFinalization = pendingFinalizations.last

        let task = Task { [weak self] in
            guard let self else { return }
            do {
                let sttResult: STTResult
                switch backend {
                case .appleDictation:
                    await startTask?.value
                    guard !Task.isCancelled && self.voiceGeneration == gen else {
                        activeSession?.cancel()
                        return
                    }
                    if let activeSession {
                        sttResult = try await activeSession.finish()
                    } else {
                        sttResult = STTResult(transcript: "", elapsedMs: 0, provider: "apple-dictation-ane")
                    }
                case .openAICompatible:
                    guard !capturedPCM.isEmpty else {
                        await previousFinalization?.value
                        guard !Task.isCancelled && self.voiceGeneration == gen else { return }
                        if !wasPaused, case .listening = self.hudState { self.setHUD(.idle) }
                        self.flushQueuedUtterancesIfReady()
                        return
                    }
                    let wav = WAVEncoder.encodePCM16Mono(capturedPCM, sampleRate: 24_000)
                    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ctrl-utt-\(UUID().uuidString).wav")
                    try wav.write(to: tmp)
                    defer { try? FileManager.default.removeItem(at: tmp) }
                    let hotwordsList = HotwordBuilder.build(store: self.store, inventory: self.inventory, profileText: self.profileText)
                    guard let sttBaseURL = self.config.sttBaseURL else {
                        throw STTError.transcriptionFailed(CtrlConfig.missingSpeechServer)
                    }
                    let sttKey = self.savedKey { try $0.speechKey(.sttAPIKey, for: sttBaseURL) }
                    let client = OpenAISTTClient(
                        baseURL: sttBaseURL,
                        apiKey: sttKey,
                        model: self.config.sttModelID,
                        timeoutSeconds: self.config.sttTimeoutSeconds
                    )
                    sttResult = try await client.transcribe(audioFileURL: tmp, hotwords: hotwordsList)
                }

                // Wait for any earlier utterance's transcription to submit first so order is strictly preserved.
                await previousFinalization?.value

                // B3: Drop speech that finished finalizing after an `Esc Esc` kill switch!
                guard !Task.isCancelled && self.voiceGeneration == gen else { return }

                let text = sttResult.transcript.trimmingCharacters(in: .whitespacesAndNewlines)

                // While Live Mode is paused, silently drop ALL speech (zero logging, zero HUD, zero LLM)
                // unless the user explicitly says "resume control" or "mute control"!
                if liveMode && (wasPaused || self.isLivePaused) {
                    if let cmd = LiveVoiceCommand.match(text) {
                        switch cmd {
                        case .resume:
                            self.resumeLiveListening()
                            self.flushQueuedUtterancesIfReady()
                        case .stopLive:
                            self.stopLiveListening(disablePersisted: true)
                            self.setHUD(.acting(status: "Live listening off"))
                            self.scheduleAutoDismiss(after: 1.2)
                        case .pause, .dismissHUD:
                            break
                        }
                    }
                    return
                }

                if text.isEmpty {
                    self.onStatusGlyphAccentChanged?(self.isTurnRunning || (self.isLiveListening && !self.isLivePaused))
                    if case .listening = self.hudState { self.setHUD(.idle) }
                    self.flushQueuedUtterancesIfReady()
                    return
                }
                // H4: Suppress pure noise triggers in Live Mode if transcriber produced only punctuation.
                if liveMode && !hadLivePartial && text.unicodeScalars.allSatisfy({ !CharacterSet.alphanumerics.contains($0) }) {
                    self.onStatusGlyphAccentChanged?(self.isTurnRunning || (self.isLiveListening && !self.isLivePaused))
                    if case .listening = self.hudState { self.setHUD(.idle) }
                    self.flushQueuedUtterancesIfReady()
                    return
                }
                CtrlLogger.shared.info("stt", "provider=\(sttResult.provider) post_eos=\(sttResult.elapsedMs)ms chars=\(text.count) text=\"\(text)\"")
                self.submitUserRequest(text, source: liveMode ? .liveVoice : .pushToTalk)
            } catch is CancellationError {
                return
            } catch {
                await previousFinalization?.value
                guard !Task.isCancelled && self.voiceGeneration == gen else { return }
                if !wasPaused {
                    self.onStatusGlyphAccentChanged?(self.isTurnRunning || (self.isLiveListening && !self.isLivePaused))
                    self.setHUD(.error("STT error: \(error.localizedDescription)"))
                    self.scheduleAutoDismiss(after: 2.5)
                }
                // Never strand previously queued follow-ups after a dictation error.
                self.flushQueuedUtterancesIfReady()
            }
        }
        pendingFinalizations.append(task)
        Task { [weak self] in
            await task.value
            await MainActor.run { [weak self] in
                self?.pendingFinalizations.removeAll { $0 == task }
            }
        }
    }

    // MARK: - Memory & Traces Management (Settings UI)

    func reloadMemorySnapshots() {
        reloadSkills()
        guard let store else { return }
        do { profileText = try store.loadProfile() } catch {
            CtrlLogger.shared.error("db", "Failed to load profile: \(error)")
        }
        do { legacyAppRules = try store.listAppRules() } catch {
            CtrlLogger.shared.error("db", "Failed to load legacy app rules: \(error)")
        }
        do { hotwords = try store.rankedHotwords(limit: 200) } catch {
            CtrlLogger.shared.error("db", "Failed to load hotwords: \(error)")
        }
        do { traces = try store.listTraces(limit: 50) } catch {
            CtrlLogger.shared.error("db", "Failed to load traces: \(error)")
        }
        searchHistory(lastHistoryQuery)
    }

    func reloadSkills() {
        let zone1 = skillStore.loadZone1Context()
        skills = zone1.allSkills
        pendingSkills = skillStore.listPendingSkills()
        skillDiagnostics = migrationDiagnostics + zone1.diagnostics
    }

    func openSkillsFolder() {
        let resolved = skillStore.resolvedRootDirectory
        try? FileManager.default.createDirectory(at: resolved, withIntermediateDirectories: true)
        NSWorkspace.shared.open(resolved)
    }

    func openSkillFile(_ meta: SkillMetadata) {
        guard !meta.filePath.isEmpty else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: meta.filePath))
    }

    func approvePendingSkill(name: String) {
        do {
            _ = try skillStore.approvePendingSkill(name: name, excludedBundleIDs: config.excludedBundleIDs)
            reloadSkills()
        } catch {
            CtrlLogger.shared.error("skills", "Failed to approve pending skill '\(name)': \(error)")
            skillDiagnostics.append("Failed to approve '\(name)': \(error)")
        }
    }

    func rejectPendingSkill(name: String) {
        do {
            try skillStore.rejectPendingSkill(name: name)
            reloadSkills()
        } catch {
            CtrlLogger.shared.error("skills", "Failed to discard pending skill '\(name)': \(error)")
        }
    }

    func deleteSkill(name: String) {
        do {
            try skillStore.deleteSkill(name: name)
            reloadSkills()
        } catch {
            CtrlLogger.shared.error("skills", "Failed to delete skill '\(name)': \(error)")
        }
    }

    func retryLegacyMigration() {
        guard let store else { return }
        do {
            let res = try skillStore.migrateLegacyAppRules(from: store, excludedBundleIDs: config.excludedBundleIDs)
            migrationDiagnostics = res.failures
            reloadMemorySnapshots()
        } catch {
            migrationDiagnostics = ["Legacy migration failed: \(error)"]
            reloadMemorySnapshots()
        }
    }

    func deleteLegacyRule(id: Int64) {
        try? store?.deleteAppRule(id: id)
        reloadMemorySnapshots()
    }

    func reloadTraces() {
        guard let store else { return }
        do { traces = try store.listTraces(limit: 50) } catch {
            CtrlLogger.shared.error("db", "Failed to load traces: \(error)")
        }
        searchHistory(lastHistoryQuery)
    }

    func saveProfile(_ newText: String) {
        profileText = newText
        try? store?.saveProfile(newText)
    }

    /// Cancels the active task and clears queued follow-ups without turning off Live Listening.
    func stopCurrentTask() {
        utteranceQueue.clear()
        watchWakeupTask?.cancel()
        watchWakeupTask = nil
        queuedWatchWakeups.removeAll()
        queuedTurnSource = .liveVoice
        speaker.stop()
        if let coord = coordinator {
            Task { await coord.cancelAllTurns(reason: "stopped by user") }
        }
        setHUD(.acting(status: "Stopped"))
        scheduleAutoDismiss(after: 1.0)
    }

    func addHotword(term: String, pinned: Bool = true) {
        try? store?.upsertHotword(term: term, source: "user", pinned: pinned)
        reloadMemorySnapshots()
    }

    func togglePinHotword(_ rec: HotwordRecord) {
        try? store?.setHotwordPinned(term: rec.term, pinned: !rec.pinned)
        reloadMemorySnapshots()
    }

    func deleteHotword(term: String) {
        try? store?.deleteHotword(term: term)
        reloadMemorySnapshots()
    }

    func searchHistory(_ query: String) {
        lastHistoryQuery = query
        guard let store else {
            historyResults = []
            return
        }
        do {
            historyResults = try store.searchHistory(query: query, limit: 25)
        } catch {
            CtrlLogger.shared.error("db", "Failed to search history: \(error)")
            historyResults = []
        }
    }

    private func ensureSTTLocaleAssets(_ localeID: String) async {
        sttLocaleStatus = "Checking on-device speech assets…"
        do {
            try await AppleDictationSTT(localeIdentifier: localeID).ensureAssetsInstalled()
            sttLocaleStatus = nil
        } catch {
            sttLocaleStatus = "Speech asset error: \(error)"
            CtrlLogger.shared.warn("stt", "Apple Dictation asset check failed for \(localeID): \(error)")
        }
    }

    private func cancelIdleCompaction() {
        idleCompactionTask?.cancel()
        idleCompactionTask = nil
    }

    private func scheduleIdleCompaction() {
        cancelIdleCompaction()
        guard let coord = coordinator else { return }
        let delayNanos = UInt64(max(1.0, idleCompactionDelaySeconds) * 1_000_000_000)
        idleCompactionTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNanos)
            guard !Task.isCancelled else { return }
            guard let self else { return }
            guard !self.isTurnRunning, !self.pttActive, !self.liveSessionStarted else { return }
            guard await coord.needsIdleCompaction else { return }
            do {
                if let res = try await coord.compactAndReflect() {
                    CtrlLogger.shared.info(
                        "compaction",
                        "Compacted \(res.oldThreadID) -> \(res.newThreadID): entries=\(res.episodicEntriesInserted) hotwords=\(res.hotwordsLearned) skills=\(res.skillsUpdated) failedSkills=\(res.failedSkillUpdates.count)"
                    )
                    if !res.failedSkillUpdates.isEmpty {
                        for fail in res.failedSkillUpdates {
                            CtrlLogger.shared.warn("compaction", "Unapplied skill note: \(fail)")
                        }
                        self.answerDeck.finishTurn(
                            turnID: UUID(),
                            prompt: "Compaction skill note warning",
                            finalText: "Some learned notes couldn't be saved to disk (carried into the new thread summary):\n"
                                + res.failedSkillUpdates.map { "- \($0)" }.joined(separator: "\n")
                        )
                        self.ensureAnswerExpiryTimer()
                        self.notifyHUDUpdated()
                    }
                    self.reloadMemorySnapshots()
                }
            } catch is CancellationError {
                return
            } catch {
                CtrlLogger.shared.error("compaction", "Idle compaction failed: \(error)")
            }
        }
    }

    // MARK: - Internals

    private func rebuildCoordinator() {
        guard let store else { return }
        do {
            let systemPrompt = try PromptLoader.load("system.md")
            let client = makeInferenceClient()
            let env = LiveDesktopEnvironment(dryRun: false) { [weak self] action, reason in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    CtrlLogger.shared.info("voice", "pause tool executed: \(action.rawValue)\(reason.map { " (\($0))" } ?? "")")
                    switch action {
                    case .pauseListening:
                        self.pauseLiveListening(cancelActiveTurn: false)
                    case .interrupt:
                        self.utteranceQueue.clear()
                        self.speaker.stop()
                        self.setHUD(.acting(status: "Stopped"))
                        self.scheduleAutoDismiss(after: 1.0)
                    case .stopListening:
                        self.utteranceQueue.clear()
                        self.speaker.stop()
                        self.stopLiveListening(disablePersisted: true)
                        self.setHUD(.acting(status: "Live listening off"))
                        self.scheduleAutoDismiss(after: 1.2)
                    }
                }
            }
            self.coordinator = try TurnCoordinator(
                inference: client,
                environment: env,
                store: store,
                skillStore: skillStore,
                watchManager: watchManager,
                config: config,
                systemPrompt: systemPrompt,
                inventory: inventory
            )
        } catch {
            serverConnectionState = .error
            serverStatusText = "Prompt/Init error: \(error)"
            agentInitError = serverStatusText
            CtrlLogger.shared.error("app", "Failed to build TurnCoordinator: \(error)")
        }
    }

    private func wireInputMonitor() {
        inputMonitor.agentBusy = { [weak self] in
            guard let self else { return false }
            // #8: Ordinary mouse/keyboard activity shouldn't kill a non-GUI `run_command` execution;
            // Esc Esc, voice "stop", and Stop Current Task still cancel immediately.
            return MainActor.assumeIsolated { self.isTurnRunning && self.activeToolName != "run_command" }
        }
        inputMonitor.onPTTBeginPreCapture = { [weak self] in
            Task { @MainActor [weak self] in self?.handlePTTBeginPreCapture() }
        }
        inputMonitor.onPTTCancelPreCapture = { [weak self] in
            Task { @MainActor [weak self] in self?.handlePTTCancelPreCapture() }
        }
        inputMonitor.onPTTStartListening = { [weak self] in
            Task { @MainActor [weak self] in self?.handlePTTStartListening() }
        }
        inputMonitor.onPTTFinishListening = { [weak self] in
            Task { @MainActor [weak self] in self?.handlePTTFinishListening() }
        }
        inputMonitor.onCommandBarToggle = { [weak self] in
            Task { @MainActor [weak self] in self?.onCommandBarToggle?() }
        }
        inputMonitor.onEscape = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.speaker.isSpeaking || self.speaker.hasPendingSpeech {
                    self.speaker.stop()
                }
                if self.answerDeck.isVisible {
                    self.dismissHUD()
                }
            }
        }
        inputMonitor.onKillSwitch = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasLive = self.isLiveListening
                // B3: Bump generation, cancel finalizing speech, stop Live, and flush ALL queued turns!
                self.cancelIdleCompaction()
                self.speaker.stop()
                self.watchWakeupTask?.cancel()
                self.watchWakeupTask = nil
                self.utteranceQueue.clear()
                self.queuedWatchWakeups.removeAll()
                self.voiceGeneration &+= 1
                self.cancelAllPendingFinalizations()
                self.stopLiveListening(disablePersisted: true)
                self.cancelVoiceCapture()
                // Finding #12: Kill switch cancels autonomous `wakeup="agent"` watches while keeping plain `notify` reminders!
                let cancelledAgentWatches = await self.watchManager.cancelWatches(wakeup: .agent)
                self.refreshActiveWatches()
                if let coord = self.coordinator {
                    await coord.cancelAllTurns(reason: "Esc Esc kill switch")
                }
                let watchSuffix = cancelledAgentWatches.isEmpty
                    ? ""
                    : " & cancelled \(cancelledAgentWatches.count) agent watch\(cancelledAgentWatches.count == 1 ? "" : "es")"
                self.setHUD(.acting(status: wasLive ? "Live listening off\(watchSuffix) (Esc Esc)" : "Stopped\(watchSuffix) (Esc Esc)"))
                self.scheduleAutoDismiss(after: 1.2)
            }
        }
        inputMonitor.onUserTakeover = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isTurnRunning else { return }
                self.utteranceQueue.clear()
                if let coord = self.coordinator {
                    await coord.cancelCurrentTurn(reason: "user takeover")
                }
            }
        }
    }

    private func notifyHUDUpdated() {
        onHUDStateChanged?(hudState)
    }

    private func setHUD(_ next: HUDState) {
        hudGeneration &+= 1
        hudState = next
        onHUDStateChanged?(next)
    }

    private func scheduleAutoDismiss(after seconds: Double) {
        pillDismissTask?.cancel()
        let expectedGen = hudGeneration
        pillDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.hudGeneration == expectedGen else { return }
                self.setHUD(.idle)
            }
        }
    }

    private static func friendlyToolStatus(_ name: String) -> String {
        switch name {
        case "open_app": return "Opening app…"
        case "open_url": return "Opening link…"
        case "ax_press": return "Pressing control…"
        case "ax_set_value": return "Entering text…"
        case "ax_text": return "Editing text…"
        case "key_chord": return "Sending shortcut…"
        case "type_text": return "Typing…"
        case "scroll": return "Scrolling…"
        case "query_app": return "Reading app state…"
        case "run_command": return "Running command…"
        case "get_ax_elements": return "Scanning window…"
        case "menu_bar": return "Using menu bar…"
        case "windows": return "Managing windows…"
        case "browser": return "Using browser…"
        case "look_at_screen": return "Looking at screen…"
        case "capture_image": return "Capturing image…"
        case "pointer": return "Using pointer…"
        case "clipboard": return "Using clipboard…"
        case "read_clipboard": return "Reading clipboard…"
        case "set_clipboard": return "Copying to clipboard…"
        case "search_history": return "Searching history…"
        case "skill": return "Using skills…"
        case "watch": return "Setting up watch…"
        case "pause": return "Pausing…"
        default: return "Running \(name)…"
        }
    }
}
