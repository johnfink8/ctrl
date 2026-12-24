import AppKit
import AVFoundation
import CtrlAudio
import CtrlCore
import CtrlHost
import CtrlHotkeys
import CtrlLink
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

extension GlobalInputMonitor: UserPresence {}

/// The client half of ctrl: microphone, dictation, playback, hotkeys, and what the panels and setup screens show.
///
/// The agent and everything it touches live in a core: an `AgentHost` in this app, or one on another machine. This class
/// opens it and closes it (AppController+Core.swift), and otherwise only exchanges messages with it over `connection`.
@MainActor
@Observable
final class AppController {
    /// The client's own settings, plus a copy of the core's.
    var config: CtrlConfig
    var core = HostState()

    // Which core
    /// The core on another machine ctrl is paired with, whether or not it is in use.
    var pairedCore: PairedCore?
    /// Nil while the core runs in this app.
    var linkState: LinkClient.State?
    var isPairing = false
    var pairingError: String?

    // What the core remembers
    private(set) var profileText: String = ""
    private(set) var skills = SkillsReport()
    private(set) var legacyAppRules: [AppRuleRecord] = []
    private(set) var hotwords: [HotwordRecord] = []
    private(set) var traces: [TraceRecord] = []
    private(set) var historyResults: [HistoryEntryRecord] = []
    private(set) var inventoryText: String = ""
    /// Words dictation should expect.
    private var vocabulary: [String] = []

    // Live UI & voice state
    var hudState: HUDState = .idle
    /// Decoupled hands-free auto-scrolling Answer Feed (never wiped by listening/acting pills).
    var answerDeck = AnswerDeck(capacity: 12)
    var isLiveListening: Bool = false
    /// True when Live Mode is paused via `"pause control"` (ignores all speech except `"resume control"` / `"mute control"`).
    var isLivePaused: Bool = false
    var isCapturingVoice: Bool { pttActive || liveSessionStarted }
    var hotkeysActive: Bool = false
    var hotkeysError: String?

    // Permissions & hardware state
    /// Hotkeys need it on this Mac. The core needs it where it runs, to control apps.
    private(set) var accessibilityGranted = false
    var coreLacksAccessibility: Bool { isCoreConnected && !core.hasAccessibility }
    var micPermission: AVAuthorizationStatus = .notDetermined
    var availableMicrophones: [AudioInputDevice] = []
    var availableSTTLocaleOptions: [STTLocaleOption] = []
    var availableTTSVoices: [TTSVoiceOption] = []
    var sttLocaleStatus: String?
    var micStatus: String?
    var hasSTTAPIKey: Bool = false
    var sttKeyError: String?

    /// True when core permissions needed for `⌃ Control` Push-to-Talk are still missing.
    var needsRequiredPermissions: Bool {
        !accessibilityGranted || coreLacksAccessibility || micPermission != .authorized
    }

    /// Human-readable summary of missing required permissions for the `⌃` menu.
    var missingRequiredPermissionsSummary: String? {
        var missing: [String] = []
        if !accessibilityGranted || (coreLacksAccessibility && !usesRemoteCore) { missing.append("Accessibility") }
        if coreLacksAccessibility && usesRemoteCore { missing.append("Accessibility on \(coreName)") }
        if micPermission != .authorized { missing.append("Microphone") }
        return missing.isEmpty ? nil : missing.joined(separator: " & ")
    }

    /// Reaches whichever core is in use. Replaced along with it.
    var connection = HostConnection { _ in false }
    var localCore: AgentHost?
    var remoteCore: LinkClient?
    /// A request to stop that the core did not get, for when it is back.
    var stopOwed: ClientMessage?
    let makeLocalCore: @MainActor (HostSettings, any UserPresence) -> AgentHost
    let vault: any LinkVault
    let configStore: CtrlConfigStore
    private let secretStore: any SecretStore
    let speaker = SpeechPlayer()
    let inputMonitor: GlobalInputMonitor
    private let mic = MicStreamer()
    private var streamingSTT: StreamingDictationSession?
    private var streamingStartTask: Task<Void, Never>?
    /// Serial FIFO chain of in-flight STT finalizations so rapid back-to-back utterances never cancel each other.
    private var pendingFinalizations: [Task<Void, Never>] = []
    private var micWatchTask: Task<Void, Never>?
    private var micAudioWatch = MicrophoneAudioWatch(timeout: 3.0)
    private var answerExpiryTask: Task<Void, Never>?
    private var isHUDHovered: Bool = false
    private var voiceGeneration: UInt64 = 0
    private var hudGeneration: UInt64 = 0
    private var remoteSTTPCMBuffer = Data()
    private var preRoll = AudioPreRollBuffer(maxChunks: 20)
    private var eosDetector: LocalEOSDetector
    private var bargeInDetector = BargeInDetector()
    private let clock = SessionClock()
    private var pillDismissTask: Task<Void, Never>?
    private var pttActive = false {
        didSet { reportCapturingVoice(before: oldValue || liveSessionStarted) }
    }
    private var pttPress: UInt64 = 0
    private var pttStartedAt: Double = 0
    /// Starting the microphone can take over a second, so a hold this long without audio means it is not working.
    private static let pttSilentMicSeconds = 3.0
    private var listeningGate = ListeningGate(
        chimeTimeoutSeconds: ReadyChime.durationSeconds + 0.4,
        silenceLimitSeconds: 1.0
    )
    private var liveSessionStarted = false {
        didSet { reportCapturingVoice(before: pttActive || oldValue) }
    }
    private var liveHasTranscript = false

    // Panel visibility hooks wired by CtrlAppDelegate
    var onHUDStateChanged: ((HUDState) -> Void)?
    var onCommandBarToggle: (() -> Void)?
    var onStatusGlyphAccentChanged: ((Bool) -> Void)?
    var onOpenSettings: (() -> Void)?

    /// - Parameter makeLocalCore: Makes the core for this Mac. By default a real one, kept in the user's home folder.
    init(
        configStore: CtrlConfigStore = CtrlConfigStore(),
        secretStore keychain: any SecretStore = KeychainSecretStore(),
        vault: any LinkVault = KeychainLinkVault(),
        makeLocalCore: (@MainActor (HostSettings, any UserPresence) -> AgentHost)? = nil
    ) {
        let secretStore = CachingSecretStore(keychain)
        let initialConfig = configStore.load()
        let inputMonitor = GlobalInputMonitor(
            clock: clock,
            trigger: initialConfig.pushToTalkTrigger,
            holdThresholdMs: initialConfig.modifierHoldThresholdMs,
            commandBarShortcut: initialConfig.commandBarShortcut
        )
        self.configStore = configStore
        self.secretStore = secretStore
        self.config = initialConfig
        self.inputMonitor = inputMonitor
        self.vault = vault
        self.makeLocalCore = makeLocalCore ?? { settings, presence in
            AgentHost(settings: settings, services: .live(
                presence: presence,
                secretStore: secretStore,
                engines: [.paradee: ParadeeEngine()],
                saveSettings: { settings in try configStore.update { $0.host = settings } }
            ))
        }
        self.eosDetector = LocalEOSDetector(
            sensitivity: initialConfig.vadSensitivity,
            silenceTimeoutMs: initialConfig.vadSilenceMs
        )

        openCore()
        refreshSTTKey()
        refreshPermissionsAndDevices()
        wireInputMonitor()
        wireSpeaker()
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

    private func wireSpeaker() {
        speaker.deviceVoice = { [weak self] in
            guard let self else { return DeviceVoice() }
            return DeviceVoice(
                identifier: self.config.ttsVoiceIdentifier,
                localeIdentifier: self.config.sttLocaleIdentifier,
                rate: self.config.ttsRate
            )
        }
        speaker.onSpeakingStateChanged = { [weak self] _ in self?.refreshStatusGlyph() }
        speaker.onEnded = { [weak self] id, interrupted in
            self?.connection.send(.speechEnded(through: id, interrupted: interrupted))
        }
        speaker.onSpeechFailed = { [weak self] failedText, reason in
            guard let self else { return }
            let clean = failedText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return }
            CtrlLogger.shared.warn("tts", "Surfacing unspoken reply in panel after TTS failure: \(reason)")
            self.showInPanel(prompt: "Spoken reply (audio unavailable)", clean)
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
    }

    // MARK: - Lifecycle & Live Settings Apply

    func start() {
        hotkeysActive = inputMonitor.start()
        hotkeysError = inputMonitor.error
        Task {
            async let coreStarted: Void = startCore()
            availableSTTLocaleOptions = await AppleDictationSTT.supportedLocales()
            // M10: Ensure macOS 26 Apple Dictation ANE assets are installed proactively.
            if config.sttBackend == .appleDictation {
                await ensureSTTLocaleAssets(config.sttLocaleIdentifier)
            }
            await coreStarted
            if config.liveVADEnabled {
                startLiveListening()
            }
        }
    }

    func shutdown() {
        // Goes first: a core that still had requests waiting would start one as soon as the speaker falls silent.
        closeCore()
        stopAnswerExpiryTimer()
        stopMicWatchdog()
        speaker.stop()
        voiceGeneration &+= 1
        cancelAllPendingFinalizations()
        // M1: App quit stops the mic WITHOUT flipping persisted `config.liveVADEnabled` off!
        stopLiveListening(disablePersisted: false)
        cancelVoiceCapture()
        mic.stopBeforeQuit()
        inputMonitor.stop()
    }

    /// Saves updated settings immediately and live-applies them without restarting `Ctrl.app`.
    func applyConfig(_ mutate: (inout CtrlConfig) -> Void) {
        let old = config
        mutate(&config)
        saveConfig()
        if old.host != config.host, !connection.send(.changeSettings(config.host)) {
            config.host = old.host
            sayUnreachable("Not changed")
        }
        if old.sttBaseURL != config.sttBaseURL { refreshSTTKey() }

        // M12: Changing PTT trigger mid-hold cancels active PTT capture so the mic is never stranded.
        if old.pushToTalkTrigger != config.pushToTalkTrigger && pttActive {
            cancelVoiceCapture()
            setHUD(.idle)
        }

        inputMonitor.updateSettings(
            trigger: config.pushToTalkTrigger,
            holdThresholdMs: config.modifierHoldThresholdMs,
            commandBarShortcut: config.commandBarShortcut
        )
        eosDetector.sensitivity = config.vadSensitivity
        eosDetector.silenceTimeoutSeconds = Double(max(200, config.vadSilenceMs)) / 1000.0
        mic.deviceID = resolvedMicrophoneDeviceID()

        // M9: Switching microphone device while Live is running restarts the audio tap onto the new device.
        // If switching fails, roll back to the previous device — or turn Live off so UI never lies about being live.
        let micChanged = (old.microphoneDeviceUID != config.microphoneDeviceUID) || (old.microphoneDeviceID != config.microphoneDeviceID)
        if micChanged && isLiveListening && !pttActive {
            speaker.stop()
            mic.stop()
            switchLiveMicrophone(revertingTo: (old.microphoneDeviceUID, old.microphoneDeviceID))
        }

        let localeChanged = old.sttLocaleIdentifier != config.sttLocaleIdentifier
        if localeChanged {
            availableTTSVoices = SpeechPlayer.availableAppleVoices(preferredLocaleIdentifier: config.sttLocaleIdentifier)
        }
        if config.sttBackend == .appleDictation && (localeChanged || old.sttBackend != .appleDictation) {
            let nextLocale = config.sttLocaleIdentifier
            Task { await ensureSTTLocaleAssets(nextLocale) }
        }

        if old.liveVADEnabled != config.liveVADEnabled {
            if config.liveVADEnabled {
                startLiveListening()
            } else {
                stopLiveListening(disablePersisted: false)
            }
        }
    }

    /// Saves the client's own settings. The core saves the rest.
    func saveConfig() {
        do {
            try configStore.update { stored in
                let host = stored.host
                stored = config
                stored.host = host
            }
        } catch {
            CtrlLogger.shared.error("app", "Failed to save config: \(error)")
        }
    }

    func refreshPermissionsAndDevices() {
        connection.send(.refreshPermissions)
        accessibilityGranted = AXPermission.trusted
        micPermission = MicStreamer.permission
        availableMicrophones = AudioDeviceCatalog.inputDevices()
        _ = resolvedMicrophoneDeviceID()
        availableTTSVoices = SpeechPlayer.availableAppleVoices(preferredLocaleIdentifier: config.sttLocaleIdentifier)
        if !hotkeysActive && accessibilityGranted {
            hotkeysActive = inputMonitor.start()
            hotkeysError = inputMonitor.error
        }
    }

    func applyProviderPreset(_ preset: APIProviderPreset) {
        applyConfig {
            $0.apiProtocol = preset.apiProtocol
            $0.serverBaseURL = preset.baseURL
            $0.thinkingParameterStyle = preset.thinkingParameterStyle
        }
    }

    // MARK: - Dictation Server Key (Keychain)

    /// Reads a saved key, showing a Keychain failure in Settings.
    private func savedKey(_ read: (any SecretStore) throws -> String?) -> String? {
        do {
            return try read(secretStore)
        } catch {
            sttKeyError = error.localizedDescription
            CtrlLogger.shared.error("auth", "Failed to read API key: \(error)")
            return nil
        }
    }

    /// Updates whether Settings shows a key as saved for the dictation server now selected.
    private func refreshSTTKey() {
        sttKeyError = nil
        guard let server = config.sttBaseURL else {
            hasSTTAPIKey = false
            return
        }
        hasSTTAPIKey = savedKey { try $0.read(.sttAPIKey, for: server) } != nil
    }

    /// Saves or clears the key for the dictation server now selected.
    @discardableResult
    func setSTTKey(_ value: String?) -> Bool {
        guard let server = config.sttBaseURL else {
            sttKeyError = CtrlConfig.missingSpeechServer
            return false
        }
        do {
            try secretStore.write(value, .sttAPIKey, for: server)
        } catch {
            sttKeyError = error.localizedDescription
            CtrlLogger.shared.error("auth", "Failed to write \(SecretKey.sttAPIKey.rawValue) to Keychain: \(error)")
            return false
        }
        refreshSTTKey()
        return true
    }

    // MARK: - Asking the Core

    func submitUserRequest(_ rawText: String, source: TurnInputSource = .commandBar) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        // Instant local voice recourse (works in both Live Mode and Push-to-Talk).
        if let cmd = LiveVoiceCommand.match(text) {
            switch cmd {
            case .dismissHUD:
                dismissHUD()
                connection.send(.resumeQueue)
                return
            case .pause:
                pauseLiveListening()
                return
            case .resume where isLiveListening:
                resumeLiveListening()
                connection.send(.resumeQueue)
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
        if !connection.send(.submit(text: text, source: source)) {
            showInPanel(prompt: "Not sent", "\(text)\n\n\(core.connectionText)")
            sayUnreachable("Not sent")
        }
    }

    /// Cancels the active task and clears queued follow-ups without turning off Live Listening.
    func stopCurrentTask() {
        let reached = tellCoreToStop(.stopTask)
        speaker.stop()
        guard reached else { return sayStopIsOwed() }
        setHUD(.acting(status: "Stopped"))
        scheduleAutoDismiss(after: 1.0)
    }

    private func haltInFlightWork(reason: String) {
        // In this order, or the core would start the next request when the speaker falls silent.
        tellCoreToStop(.haltTask(reason: reason))
        speaker.stop()
    }

    func cancelAllWatches() {
        Task {
            guard case .count(let count) = await connection.request(.cancelAllWatches) else {
                return sayUnreachable("Watches not cancelled")
            }
            setHUD(.acting(status: count == 1 ? "Cancelled 1 watch" : "Cancelled \(count) watches"))
            scheduleAutoDismiss(after: 1.5)
        }
    }

    func startNewThread() async {
        if await connection.request(.newThread) == nil { sayUnreachable("No new thread") }
    }

    /// Saves or clears a key the core uses, for the server it is currently used with.
    @discardableResult
    func setKey(_ key: HostKey, _ value: String?) async -> Bool {
        await connection.request(.setKey(key, value: value)) == .done(true)
    }

    /// Applies the Base URL, model ID and an optional new API key for that URL together, then checks the server once.
    func connect(to url: URL, modelID: String, newKey: String?) async -> Bool {
        await connection.request(.connect(url: url, modelID: modelID, newKey: newKey)) == .done(true)
    }

    func edit(_ edit: MemoryEdit) {
        connection.send(.edit(edit))
    }

    func saveProfile(_ text: String) {
        profileText = text
        edit(.saveProfile(text))
    }

    func open(_ file: HostFile) {
        guard connection.send(.open(file)) else { return sayUnreachable("Not opened") }
        if usesRemoteCore {
            setHUD(.acting(status: "Opened on \(coreName)"))
            scheduleAutoDismiss(after: 2.0)
        }
    }

    func askForScreenRecording() {
        connection.send(.askForScreenRecording)
    }

    func toggleTTS() {
        applyConfig { $0.ttsEnabled.toggle() }
    }

    func testTTSVoice() {
        connection.send(.testVoice)
    }

    private func reportCapturingVoice(before: Bool) {
        if before != isCapturingVoice { connection.send(.capturingVoice(isCapturingVoice)) }
    }

    // MARK: - Hearing from the Core

    func handle(_ message: HostMessage) {
        switch message {
        case .state(let state):
            let previous = core
            core = state
            if previous.isTurnRunning != state.isTurnRunning { refreshStatusGlyph() }
            if previous.queuedPreview != state.queuedPreview { notifyHUDUpdated() }
        case .settings(let settings):
            config.host = settings
            refreshSTTKey()
        case .vocabulary(let words):
            vocabulary = words
        case .memory(let update):
            remember(update)
        case .turnStarted(let status):
            pillDismissTask?.cancel()
            setHUD(.acting(status: status))
        case .turnProgress(.thinking(let status)):
            setHUD(.thinking(status: status))
        case .turnProgress(.acting(let status)):
            setHUD(.acting(status: status))
        case .turnEnded(let outcome):
            show(outcome)
        case .contextAdded(let text):
            if !isCapturingVoice { setHUD(.acting(status: "Added context: \(text.prefix(48))")) }
        case .notice(let notice):
            let spoken = expectSpeech(notice.speech)
            if !spoken || notice.alwaysShow || config.showAnswerPanelWithTTS {
                showInPanel(id: notice.id, prompt: notice.title, notice.text)
            }
        case .flash(let flash):
            setHUD(flash.isError ? .error(flash.text) : .acting(status: flash.text))
            if let seconds = flash.seconds { scheduleAutoDismiss(after: seconds) }
        case .clearStatus:
            setHUD(.idle)
        case .speak(let lines):
            _ = expectSpeech(lines)
        case .speechAudio(let id, let audio):
            speaker.receive(audio, for: id)
        case .stopSpeaking(let id):
            speaker.stop(through: id)
        case .sessionControl(let action):
            obey(action)
        case .reply:
            // `HostConnection` hands these to whoever asked.
            break
        }
    }

    /// Another core remembers other things.
    func forgetWhatTheCoreRemembers() {
        profileText = ""
        skills = SkillsReport()
        hotwords = []
        legacyAppRules = []
        traces = []
        historyResults = []
        inventoryText = ""
        vocabulary = []
    }

    private func remember(_ update: MemoryUpdate) {
        switch update {
        case .profile(let text): profileText = text
        case .skills(let report): skills = report
        case .hotwords(let words): hotwords = words
        case .rules(let rules): legacyAppRules = rules
        case .traces(let latest): traces = latest
        case .history(let entries): historyResults = entries
        case .inventory(let text): inventoryText = text
        }
    }

    /// Gets ready to play these sentences, or turns them down if the user has started talking.
    /// Returns whether they will be heard.
    private func expectSpeech(_ lines: [SpokenLine]?) -> Bool {
        guard let last = lines?.last, let lines else { return false }
        guard !isCapturingVoice else {
            speaker.stop(through: last.id)
            return false
        }
        speaker.expect(lines)
        return true
    }

    private func show(_ outcome: TurnOutcome) {
        switch outcome {
        case .answered(let answer):
            show(answer)
        case .ignored:
            // Non-ctrl room audio in Live Mode: disappear invisibly with zero "Done" flash, speech, or panel.
            if !isCapturingVoice { setHUD(.idle) }
        case .instant(let status):
            setHUD(.acting(status: status))
            scheduleAutoDismiss(after: 0.9)
        case .cancelled(.watchPostponed):
            setHUD(.acting(status: "Paused watch follow-up — will retry when idle"))
            scheduleAutoDismiss(after: 1.8)
        case .cancelled(.watchDropped):
            setHUD(.idle)
        case .cancelled(let reason):
            if reason == .listeningPaused || isLivePaused {
                setHUD(.acting(status: isLiveListening ? "Paused — say \"resume control\"" : "Paused"))
                scheduleAutoDismiss(after: 1.4)
            } else if reason == .listeningStopped {
                setHUD(.acting(status: "Live listening off"))
                scheduleAutoDismiss(after: 1.2)
            } else {
                setHUD(.acting(status: "Stopped"))
                scheduleAutoDismiss(after: 1.0)
            }
        case .failed(let message):
            setHUD(.error(message))
            scheduleAutoDismiss(after: 3.0)
        }
    }

    private func show(_ answer: Answer) {
        let spoken = expectSpeech(answer.speech)
        // An answer that was meant to be heard but will not be, for example because the user is talking, is shown instead.
        let unheard = config.ttsEnabled && !answer.speakText.isEmpty && !spoken
        let text = unheard ? (answer.printText.isEmpty ? answer.speakText : answer.fullText) : answer.printText
        let shown = (!config.ttsEnabled || config.showAnswerPanelWithTTS || unheard) && !text.isEmpty
        if shown {
            answerDeck.finishTurn(turnID: answer.id, prompt: answer.prompt, finalText: text)
            ensureAnswerExpiryTimer()
        }

        if isCapturingVoice {
            // Keep the active `.listening` HUD undisturbed while the user finishes speaking.
            notifyHUDUpdated()
        } else if shown || spoken {
            setHUD(.idle)
        } else {
            setHUD(.acting(status: "Done"))
            scheduleAutoDismiss(after: 1.0)
        }
    }

    /// Showing the same `id` again replaces what is there.
    func showInPanel(id: UUID = UUID(), prompt: String, _ text: String) {
        answerDeck.finishTurn(turnID: id, prompt: prompt, finalText: text)
        ensureAnswerExpiryTimer()
        notifyHUDUpdated()
    }

    /// The agent used its `pause` tool. The core has already dropped what was waiting and stopped talking.
    private func obey(_ action: SessionControlAction) {
        switch action {
        case .pauseListening:
            pauseVoice()
        case .interrupt:
            setHUD(.acting(status: "Stopped"))
            scheduleAutoDismiss(after: 1.0)
        case .stopListening:
            stopLiveListening(disablePersisted: true)
            setHUD(.acting(status: "Live listening off"))
            scheduleAutoDismiss(after: 1.2)
        }
    }

    // MARK: - Panels

    func dismissHUD() {
        pillDismissTask?.cancel()
        stopAnswerExpiryTimer()
        speaker.stop()
        isHUDHovered = false
        answerDeck.dismiss()
        if !core.isTurnRunning && !isCapturingVoice {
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

    // MARK: - Voice Input: Push-to-Talk (`⌃ Control`) & Hands-Free Live Mode

    func toggleLiveListening() {
        if isLiveListening {
            stopLiveListening(disablePersisted: true)
        } else {
            if !config.liveVADEnabled {
                config.liveVADEnabled = true
                saveConfig()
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
                    saveConfig()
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
        onStatusGlyphAccentChanged?(core.isTurnRunning)
        setHUD(.error(message))
        scheduleAutoDismiss(after: 3.5)
    }

    private func migrateLegacyMicrophoneIDIfNeeded() {
        if config.microphoneDeviceUID == nil, let legacyID = config.microphoneDeviceID,
           let uid = AudioDeviceCatalog.deviceUID(forID: legacyID) {
            config.microphoneDeviceUID = uid
            saveConfig()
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

    func pauseLiveListening() {
        haltInFlightWork(reason: "voice pause command")
        pauseVoice()
    }

    private func pauseVoice() {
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
            onStatusGlyphAccentChanged?(core.isTurnRunning)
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
            saveConfig()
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
            onStatusGlyphAccentChanged?(core.isTurnRunning)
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
                connection.send(.clearQueue)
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
            connection.send(.resumeQueue)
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
        connection.send(.resumeQueue)
    }

    private func handlePTTStartListening() {
        pttStartedAt = clock.now()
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
                connection.send(.resumeQueue)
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
            onStatusGlyphAccentChanged?(core.isTurnRunning)
        } else {
            eosDetector.reset()
        }
        remoteSTTPCMBuffer.removeAll(keepingCapacity: true)
    }

    private func startStreamingDictation(liveMode: Bool, preRollPCM: Data = Data(), silentWhilePaused: Bool = false) {
        let terms = silentWhilePaused
            ? ["resume control", "resume ctrl", "mute control", "stop listening"]
            : vocabulary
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
                                self.connection.send(.resumeQueue)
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
                                self.pauseLiveListening()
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
                if endsPress { self.connection.send(.resumeQueue) }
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
                        self.connection.send(.resumeQueue)
                        return
                    }
                    let wav = WAVEncoder.encodePCM16Mono(capturedPCM, sampleRate: 24_000)
                    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ctrl-utt-\(UUID().uuidString).wav")
                    try wav.write(to: tmp)
                    defer { try? FileManager.default.removeItem(at: tmp) }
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
                    sttResult = try await client.transcribe(audioFileURL: tmp, hotwords: self.vocabulary)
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
                            self.connection.send(.resumeQueue)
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
                    self.onStatusGlyphAccentChanged?(self.core.isTurnRunning || (self.isLiveListening && !self.isLivePaused))
                    if case .listening = self.hudState { self.setHUD(.idle) }
                    self.connection.send(.resumeQueue)
                    return
                }
                // H4: Suppress pure noise triggers in Live Mode if transcriber produced only punctuation.
                if liveMode && !hadLivePartial && text.unicodeScalars.allSatisfy({ !CharacterSet.alphanumerics.contains($0) }) {
                    self.onStatusGlyphAccentChanged?(self.core.isTurnRunning || (self.isLiveListening && !self.isLivePaused))
                    if case .listening = self.hudState { self.setHUD(.idle) }
                    self.connection.send(.resumeQueue)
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
                    self.onStatusGlyphAccentChanged?(self.core.isTurnRunning || (self.isLiveListening && !self.isLivePaused))
                    self.setHUD(.error("STT error: \(error.localizedDescription)"))
                    self.scheduleAutoDismiss(after: 2.5)
                }
                // Never strand previously queued follow-ups after a dictation error.
                self.connection.send(.resumeQueue)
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

    // MARK: - Internals

    private func wireInputMonitor() {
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
            Task { @MainActor [weak self] in await self?.stopEverything() }
        }
    }

    /// Esc Esc: stops the task, everything waiting, watches that would act by themselves, and Live Listening.
    func stopEverything() async {
        let wasLive = isLiveListening
        // Reaches the core before the speaker falls silent, which would otherwise start the next waiting request.
        let connection = connection
        let stopped = Task.immediate { await connection.request(.killSwitch) }
        speaker.stop()
        // B3: Drop speech that is still being transcribed.
        voiceGeneration &+= 1
        cancelAllPendingFinalizations()
        stopLiveListening(disablePersisted: true)
        cancelVoiceCapture()

        if usesRemoteCore { setHUD(.acting(status: "Stopping…")) }
        let answer = await stopped.value
        guard let answer else {
            stopOwed = .request(id: UUID(), .killSwitch)
            return sayStopIsOwed()
        }
        var watchSuffix = ""
        if case .count(let count) = answer, count > 0 {
            watchSuffix = " & cancelled \(count) agent watch\(count == 1 ? "" : "es")"
        }
        setHUD(.acting(status: wasLive ? "Live listening off\(watchSuffix) (Esc Esc)" : "Stopped\(watchSuffix) (Esc Esc)"))
        scheduleAutoDismiss(after: 1.2)
    }

    func refreshStatusGlyph() {
        onStatusGlyphAccentChanged?(core.isTurnRunning || isLiveListening || speaker.isSpeaking)
    }

    private func notifyHUDUpdated() {
        onHUDStateChanged?(hudState)
    }

    func setHUD(_ next: HUDState) {
        hudGeneration &+= 1
        hudState = next
        onHUDStateChanged?(next)
    }

    func scheduleAutoDismiss(after seconds: Double) {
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
}
