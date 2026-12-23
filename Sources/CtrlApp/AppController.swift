import AppKit
import AVFoundation
import CtrlAgent
import CtrlCore
import CtrlInference
import CtrlSystem
import Foundation
import Observation

public enum HUDState: Equatable {
    case idle
    case listening(transcript: String, level: Double, liveMode: Bool)
    case acting(status: String)
    case answer(text: String, isStreaming: Bool)
    case confirming(summary: String, risk: SafetyRisk, source: String)
    case error(String)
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
    var isServerReachable: Bool = false
    var isDiscoveringModels: Bool = false

    // Live UI & voice state
    var hudState: HUDState = .idle
    var isLiveListening: Bool = false
    var isTurnRunning: Bool = false
    var hotkeysActive: Bool = false
    var hotkeysError: String?

    // Permissions & hardware state
    var hasAccessibility: Bool = false
    var hasScreenRecording: Bool = false
    var micPermission: AVAuthorizationStatus = .notDetermined
    var availableMicrophones: [AudioInputDevice] = []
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
    var appRules: [AppRuleRecord] = []
    var hotwords: [HotwordRecord] = []
    var traces: [TraceRecord] = []
    var historyResults: [HistoryEntryRecord] = []

    // Backing services
    let configStore = CtrlConfigStore()
    private(set) var store: CtrlStore?
    private var coordinator: TurnCoordinator?
    private let inputMonitor: GlobalInputMonitor
    private let mic = MicStreamer()
    private var streamingSTT: StreamingDictationSession?
    private var streamingStartTask: Task<Void, Never>?
    private var sfnxPCMBuffer = Data()
    private var preRoll = AudioPreRollBuffer(maxChunks: 12)
    private var eosDetector: LocalEOSDetector
    private let clock = SessionClock()
    private var pillDismissTask: Task<Void, Never>?
    private var confirmationContinuation: CheckedContinuation<ConfirmationOutcome, Never>?
    private var pttActive = false
    private var liveSessionStarted = false
    private var streamingAnswerBuffer = ""

    // Panel visibility hooks wired by CtrlAppDelegate
    var onHUDStateChanged: ((HUDState) -> Void)?
    var onCommandBarToggle: (() -> Void)?
    var onStatusGlyphAccentChanged: ((Bool) -> Void)?
    var onOpenSettings: (() -> Void)?

    init() {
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

        do {
            let db = try CtrlStore()
            self.store = db
            reloadMemorySnapshots()
        } catch {
            self.serverStatusText = "DB error: \(error)"
            CtrlLogger.shared.error("app", "Failed to open CtrlStore: \(error)")
        }

        refreshPermissionsAndDevices()
        rebuildCoordinator()
        wireInputMonitor()
    }

    // MARK: - Lifecycle & Live Settings Apply

    func start() {
        hotkeysActive = inputMonitor.start()
        hotkeysError = inputMonitor.error
        Task {
            await discoverAndWarmUp()
            if config.liveVADEnabled {
                startLiveListening()
            }
        }
    }

    func shutdown() {
        stopLiveListening()
        cancelVoiceCapture()
        inputMonitor.stop()
        if let coord = coordinator {
            Task { await coord.cancelCurrentTurn(reason: "app quitting") }
        }
    }

    /// Saves updated settings immediately and live-applies them without restarting `Ctrl.app`.
    func applyConfig(_ mutate: (inout CtrlConfig) -> Void) {
        let oldURL = config.serverBaseURL
        let oldModel = config.modelID
        let oldLive = config.liveVADEnabled
        mutate(&config)
        do {
            try configStore.save(config)
        } catch {
            CtrlLogger.shared.error("app", "Failed to save config: \(error)")
        }

        inputMonitor.updateSettings(
            trigger: config.pushToTalkTrigger,
            holdThresholdMs: config.modifierHoldThresholdMs,
            commandBarShortcut: config.commandBarShortcut,
            pointerTolerance: config.pointerTolerance
        )
        eosDetector.sensitivity = config.vadSensitivity
        eosDetector.silenceTimeoutSeconds = Double(max(200, config.vadSilenceMs)) / 1000.0
        mic.deviceID = config.microphoneDeviceID

        if oldURL != config.serverBaseURL {
            rebuildCoordinator()
            Task { await discoverAndWarmUp() }
        } else if let coord = coordinator {
            let latest = config
            Task { await coord.updateConfig(latest) }
            if oldModel != config.modelID {
                Task { await resetThreadAndWarmUp() }
            }
        }

        if oldLive != config.liveVADEnabled {
            if config.liveVADEnabled {
                startLiveListening()
            } else {
                stopLiveListening()
            }
        }
    }

    func refreshPermissionsAndDevices() {
        hasAccessibility = AXPermission.trusted
        hasScreenRecording = ScreenCapturer.hasPermission
        micPermission = MicStreamer.permission
        availableMicrophones = AudioDeviceCatalog.inputDevices()
        if !hotkeysActive && hasAccessibility {
            hotkeysActive = inputMonitor.start()
            hotkeysError = inputMonitor.error
        }
    }

    // MARK: - Server Discovery & Real-Root Pre-Warm

    func discoverAndWarmUp() async {
        isDiscoveringModels = true
        defer { isDiscoveringModels = false }
        serverStatusText = "Probing \(config.serverBaseURL.host() ?? "infer")…"
        let client = SfnxClient(baseURL: config.serverBaseURL)
        do {
            let models = try await client.listModels(timeoutSeconds: 6)
            discoveredModels = models
            isServerReachable = true
            let active = models.first(where: { $0.id == config.modelID }) ?? models.first
            if let active, active.id != config.modelID {
                applyConfig { $0.modelID = active.id }
            }
            if let coord = coordinator {
                let warm = try await coord.warmUpThread()
                let ttft = warm.ttftMs.map { String(format: "%.0fms", $0) } ?? "ready"
                serverStatusText = "\(config.modelID) • Ready (warmed \(ttft))"
                CtrlLogger.shared.info("app", "Connected to \(config.serverBaseURL.absoluteString): \(config.modelID) warmed in \(ttft)")
            } else {
                serverStatusText = "\(config.modelID) • Ready"
            }
        } catch {
            isServerReachable = false
            let msg = "\(error)"
            if msg.localizedCaseInsensitiveContains("offline") || msg.localizedCaseInsensitiveContains("not permitted") {
                serverStatusText = "Local Network blocked or offline (check System Settings > Privacy & Security > Local Network)"
            } else {
                serverStatusText = "Unreachable: \(msg)"
            }
            CtrlLogger.shared.warn("app", "Server probe failed: \(msg)")
        }
    }

    func resetThreadAndWarmUp() async {
        guard let coord = coordinator else { return }
        do {
            try await coord.resetThread()
            let warm = try await coord.warmUpThread()
            let ttft = warm.ttftMs.map { String(format: "%.0fms", $0) } ?? "ok"
            serverStatusText = "\(config.modelID) • New thread (\(ttft))"
            setHUD(.idle)
        } catch {
            serverStatusText = "Reset failed: \(error.localizedDescription.prefix(48))"
        }
    }

    // MARK: - Running Commands (Voice or Command Bar)

    func submitUserRequest(_ rawText: String) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        // Instant local voice recourse: stop Live Listening without a model round-trip.
        let normalized = text.lowercased()
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        if isLiveListening && Self.isStopListeningPhrase(normalized) {
            stopLiveListening()
            setHUD(.acting(status: "Live listening off"))
            scheduleAutoDismiss(after: 1.2)
            return
        }

        guard let coord = coordinator else {
            setHUD(.error("Agent not initialized (check prompts/system.md and DB)."))
            return
        }

        // Respect excluded apps (e.g. password managers) before touching AX or posting input!
        if let frontBundle = Apps.frontmost?.bundleIdentifier,
           config.excludedBundleIDs.contains(where: { $0.caseInsensitiveCompare(frontBundle) == .orderedSame }) {
            setHUD(.error("Paused: \(Apps.frontmost?.localizedName ?? frontBundle) is in Excluded Apps."))
            scheduleAutoDismiss(after: 2.5)
            return
        }

        pillDismissTask?.cancel()
        isTurnRunning = true
        streamingAnswerBuffer = ""
        onStatusGlyphAccentChanged?(true)
        setHUD(.acting(status: text))

        Task {
            let result = await coord.runTurn(
                userText: text,
                captureAX: true,
                confirmationHandler: { [weak self] summary, risk, source in
                    guard let self else { return .denied(reason: "app unavailable") }
                    return await self.requestUserConfirmation(summary: summary, risk: risk, source: source)
                },
                onEvent: { [weak self] event in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        switch event {
                        case .textDelta(let delta):
                            self.streamingAnswerBuffer.append(delta)
                            self.setHUD(.answer(text: self.streamingAnswerBuffer, isStreaming: true))
                        case .toolStarted(let name, _):
                            self.setHUD(.acting(status: Self.friendlyToolStatus(name)))
                        case .toolFinished(_, _, _):
                            break
                        case .confirmationRequired(let summary, let risk, let source):
                            self.setHUD(.confirming(summary: summary, risk: risk, source: source))
                        case .status(let s):
                            self.setHUD(.acting(status: s))
                        }
                    }
                }
            )

            self.isTurnRunning = false
            self.onStatusGlyphAccentChanged?(self.isLiveListening)
            self.reloadTraces()

            switch result.status {
            case .completed:
                if !result.answerText.isEmpty {
                    self.setHUD(.answer(text: result.answerText, isStreaming: false))
                } else {
                    self.setHUD(.acting(status: "Done"))
                    self.scheduleAutoDismiss(after: 1.0)
                }
            case .tier0Executed:
                self.setHUD(.acting(status: result.answerText))
                self.scheduleAutoDismiss(after: 0.9)
            case .cancelled:
                self.setHUD(.acting(status: "Stopped"))
                self.scheduleAutoDismiss(after: 1.0)
            case .awaitingConfirmation:
                break
            case .failed, .limitReached, .stuckAborted:
                self.setHUD(.error(result.error ?? "Action failed"))
                self.scheduleAutoDismiss(after: 3.0)
            }
        }
    }

    func resolveConfirmation(approved: Bool) {
        // Security: never allow synthetic input posted by ctrl to approve its own confirmation bar!
        if approved && InjectedInput.shared.posting {
            CtrlLogger.shared.warn("safety", "Rejected confirmation click while synthetic input was in flight")
            return
        }
        guard let cont = confirmationContinuation else { return }
        confirmationContinuation = nil
        if approved {
            setHUD(.acting(status: "Allowed…"))
            cont.resume(returning: .approved)
        } else {
            setHUD(.acting(status: "Cancelled"))
            scheduleAutoDismiss(after: 1.0)
            cont.resume(returning: .denied(reason: "Cancelled by user"))
        }
    }

    func dismissHUD() {
        pillDismissTask?.cancel()
        if confirmationContinuation != nil {
            resolveConfirmation(approved: false)
        }
        setHUD(.idle)
    }

    private func requestUserConfirmation(summary: String, risk: SafetyRisk, source: String) async -> ConfirmationOutcome {
        setHUD(.confirming(summary: summary, risk: risk, source: source))
        return await withCheckedContinuation { cont in
            self.confirmationContinuation = cont
        }
    }

    // MARK: - Voice Input: Push-to-Talk (`⌃ Control`) & Hands-Free Live Mode

    func toggleLiveListening() {
        if isLiveListening {
            stopLiveListening()
        } else {
            startLiveListening()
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
        liveSessionStarted = false
        eosDetector.reset()
        preRoll = AudioPreRollBuffer(maxChunks: 12)
        onStatusGlyphAccentChanged?(true)

        mic.deviceID = config.microphoneDeviceID
        mic.onRawBuffer = { [weak self] buf in
            Task { @MainActor [weak self] in
                guard let self, self.isLiveListening, !self.pttActive else { return }
                self.streamingSTT?.append(buf)
            }
        }
        mic.onChunk = { [weak self] pcm in
            Task { @MainActor [weak self] in
                guard let self, self.isLiveListening, !self.pttActive else { return }
                self.handleLiveVADChunk(pcm)
            }
        }
        do {
            try mic.start()
            onHUDStateChanged?(hudState)
        } catch {
            isLiveListening = false
            onStatusGlyphAccentChanged?(false)
            setHUD(.error("Microphone error: \(error.localizedDescription)"))
            scheduleAutoDismiss(after: 3.0)
        }
    }

    func stopLiveListening() {
        let wasLive = isLiveListening
        isLiveListening = false
        liveSessionStarted = false
        if config.liveVADEnabled {
            config.liveVADEnabled = false
            try? configStore.save(config)
        }
        guard wasLive else { return }
        streamingSTT?.cancel()
        streamingSTT = nil
        if !pttActive {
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

        if !liveSessionStarted {
            preRoll.append(pcm)
        } else if config.sttBackend == .sfnx {
            sfnxPCMBuffer.append(pcm)
        }

        let ev = eosDetector.feed(rms: rms, at: now)
        switch ev {
        case .speechStarted:
            liveSessionStarted = true
            sfnxPCMBuffer.removeAll(keepingCapacity: true)
            var preRollBytes = Data()
            for chunk in preRoll.drain() {
                sfnxPCMBuffer.append(chunk)
                preRollBytes.append(chunk)
            }
            setHUD(.listening(transcript: "Listening…", level: level, liveMode: true))
            if config.sttBackend == .appleDictation {
                startStreamingDictation(liveMode: true, preRollPCM: preRollBytes)
            }
        case .speechEnded:
            liveSessionStarted = false
            finalizeVoiceAndDispatch()
        case .falseTriggerDiscarded:
            liveSessionStarted = false
            streamingSTT?.cancel()
            streamingSTT = nil
            sfnxPCMBuffer.removeAll(keepingCapacity: true)
            setHUD(.idle)
        case .none:
            if liveSessionStarted, case .listening(let partial, _, _) = hudState {
                setHUD(.listening(transcript: partial, level: level, liveMode: true))
            }
        }
    }

    private func handlePTTBeginPreCapture() {
        guard !isLiveListening else { return }
        guard MicStreamer.permission == .authorized else { return }
        preRoll = AudioPreRollBuffer(maxChunks: 12)
        sfnxPCMBuffer.removeAll(keepingCapacity: true)
        mic.deviceID = config.microphoneDeviceID
        mic.onRawBuffer = { [weak self] buf in
            Task { @MainActor [weak self] in
                self?.streamingSTT?.append(buf)
            }
        }
        mic.onChunk = { [weak self] pcm in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.pttActive {
                    self.sfnxPCMBuffer.append(pcm)
                    let samples = pcm.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
                    let lvl = AudioLevel.level(samples)
                    if case .listening(let txt, _, let live) = self.hudState {
                        self.setHUD(.listening(transcript: txt, level: lvl, liveMode: live))
                    }
                } else {
                    self.preRoll.append(pcm)
                }
            }
        }
        try? mic.start()
    }

    private func handlePTTCancelPreCapture() {
        guard !isLiveListening else { return }
        pttActive = false
        streamingSTT?.cancel()
        streamingSTT = nil
        mic.stop()
        sfnxPCMBuffer.removeAll(keepingCapacity: true)
    }

    private func handlePTTStartListening() {
        guard MicStreamer.permission == .authorized else {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
                Task { @MainActor [weak self] in self?.refreshPermissionsAndDevices() }
            }
            setHUD(.error("Grant Microphone access to use Push-to-Talk."))
            scheduleAutoDismiss(after: 2.5)
            return
        }
        pttActive = true
        onStatusGlyphAccentChanged?(true)
        pillDismissTask?.cancel()
        var preRollBytes = Data()
        for chunk in preRoll.drain() {
            sfnxPCMBuffer.append(chunk)
            preRollBytes.append(chunk)
        }
        setHUD(.listening(transcript: "Listening…", level: 0, liveMode: false))

        if !mic.running {
            handlePTTBeginPreCapture()
        }
        if config.sttBackend == .appleDictation {
            startStreamingDictation(liveMode: false, preRollPCM: preRollBytes)
        }
    }

    private func handlePTTFinishListening() {
        guard pttActive else { return }
        pttActive = false
        if !isLiveListening {
            mic.stop()
        }
        finalizeVoiceAndDispatch()
    }

    private func cancelVoiceCapture() {
        pttActive = false
        liveSessionStarted = false
        streamingSTT?.cancel()
        streamingSTT = nil
        if !isLiveListening {
            mic.stop()
        }
        sfnxPCMBuffer.removeAll(keepingCapacity: true)
    }

    private func startStreamingDictation(liveMode: Bool, preRollPCM: Data = Data()) {
        let activeAX = AXPermission.trusted ? (AXSearch.captureTable(limit: 40)?.elements ?? []) : []
        let terms = HotwordBuilder.build(
            store: store,
            inventory: inventory,
            activeAXElements: activeAX,
            profileText: profileText
        )
        let session = StreamingDictationSession(hotwords: terms, preRollPCM24kMono: preRollPCM) { [weak self] text, isFinal in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if liveMode {
                    self.eosDetector.noteTranscriptUpdate(isFinal: isFinal)
                }
                if !text.isEmpty, case .listening(_, let lvl, let lm) = self.hudState {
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
                self.setHUD(.error("Dictation unavailable: \(error.localizedDescription)"))
                self.scheduleAutoDismiss(after: 2.5)
            }
        }
    }

    private func finalizeVoiceAndDispatch() {
        let backend = config.sttBackend
        let activeSession = streamingSTT
        let startTask = streamingStartTask
        streamingSTT = nil
        streamingStartTask = nil
        let capturedPCM = sfnxPCMBuffer
        sfnxPCMBuffer.removeAll(keepingCapacity: true)

        Task {
            do {
                let sttResult: STTResult
                switch backend {
                case .appleDictation:
                    await startTask?.value
                    if let activeSession {
                        sttResult = try await activeSession.finish()
                    } else {
                        sttResult = STTResult(transcript: "", elapsedMs: 0, provider: "apple-dictation-ane")
                    }
                case .sfnx:
                    guard !capturedPCM.isEmpty else {
                        setHUD(.idle)
                        return
                    }
                    let wav = WAVEncoder.encodePCM16Mono(capturedPCM, sampleRate: 24_000)
                    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ctrl-utt-\(UUID().uuidString).wav")
                    try wav.write(to: tmp)
                    defer { try? FileManager.default.removeItem(at: tmp) }
                    let hotwordsList = HotwordBuilder.build(store: store, inventory: inventory, profileText: profileText)
                    let client = SfnxSTTClient(baseURL: config.serverBaseURL, model: config.sttModelID, timeoutSeconds: config.sttTimeoutSeconds)
                    sttResult = try await client.transcribe(audioFileURL: tmp, hotwords: hotwordsList)
                }

                let text = sttResult.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty {
                    onStatusGlyphAccentChanged?(isLiveListening)
                    setHUD(.idle)
                    return
                }
                CtrlLogger.shared.info("stt", "provider=\(sttResult.provider) post_eos=\(sttResult.elapsedMs)ms text=\"\(text)\"")
                submitUserRequest(text)
            } catch {
                onStatusGlyphAccentChanged?(isLiveListening)
                setHUD(.error("STT error: \(error.localizedDescription)"))
                scheduleAutoDismiss(after: 2.5)
            }
        }
    }

    // MARK: - Memory & Traces Management (Settings UI)

    func reloadMemorySnapshots() {
        guard let store else { return }
        profileText = (try? store.loadProfile()) ?? ""
        appRules = (try? store.listAppRules()) ?? []
        hotwords = (try? store.rankedHotwords(limit: 200)) ?? []
        traces = (try? store.listTraces(limit: 50)) ?? []
    }

    func reloadTraces() {
        guard let store else { return }
        traces = (try? store.listTraces(limit: 50)) ?? []
    }

    func saveProfile(_ newText: String) {
        profileText = newText
        try? store?.saveProfile(newText)
    }

    func addRule(bundleID: String?, text: String) {
        let clean = ThreadSession.sanitizeRule(text)
        guard !clean.isEmpty else { return }
        let bid = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines)
        _ = try? store?.addAppRule(bundleID: (bid?.isEmpty == true) ? nil : bid, ruleText: clean)
        reloadMemorySnapshots()
    }

    func deleteRule(id: Int64) {
        try? store?.deleteAppRule(id: id)
        reloadMemorySnapshots()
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
        historyResults = (try? store?.searchHistory(query: query, limit: 25)) ?? []
    }

    // MARK: - Internals

    private func rebuildCoordinator() {
        guard let store else { return }
        do {
            let systemPrompt = try PromptLoader.load("system.md")
            let client = SfnxClient(baseURL: config.serverBaseURL)
            let env = LiveDesktopEnvironment(dryRun: false)
            self.coordinator = try TurnCoordinator(
                inference: client,
                environment: env,
                store: store,
                config: config,
                systemPrompt: systemPrompt,
                inventory: inventory
            )
        } catch {
            serverStatusText = "Prompt/Init error: \(error)"
            CtrlLogger.shared.error("app", "Failed to build TurnCoordinator: \(error)")
        }
    }

    private func wireInputMonitor() {
        inputMonitor.agentBusy = { [weak self] in
            guard let self else { return false }
            return MainActor.assumeIsolated { self.isTurnRunning }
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
                if case .answer = self.hudState {
                    self.dismissHUD()
                } else if case .confirming = self.hudState {
                    self.resolveConfirmation(approved: false)
                }
            }
        }
        inputMonitor.onKillSwitch = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasLive = self.isLiveListening
                self.stopLiveListening()
                self.cancelVoiceCapture()
                if let coord = self.coordinator {
                    await coord.cancelCurrentTurn(reason: "Esc Esc kill switch")
                }
                self.setHUD(.acting(status: wasLive ? "Live listening off (Esc Esc)" : "Stopped (Esc Esc)"))
                self.scheduleAutoDismiss(after: 1.2)
            }
        }
        inputMonitor.onUserTakeover = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isTurnRunning else { return }
                if let coord = self.coordinator {
                    await coord.cancelCurrentTurn(reason: "user takeover")
                }
            }
        }
    }

    private func setHUD(_ next: HUDState) {
        hudState = next
        onHUDStateChanged?(next)
    }

    private func scheduleAutoDismiss(after seconds: Double) {
        pillDismissTask?.cancel()
        pillDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.setHUD(.idle)
        }
    }

    private static func isStopListeningPhrase(_ normalized: String) -> Bool {
        let phrases: Set<String> = [
            "stop listening",
            "pause listening",
            "stop live listening",
            "stop live mode",
            "turn off live listening",
            "turn off live mode",
            "disable live mode",
            "mute ctrl",
            "mute control",
            "go quiet",
        ]
        return phrases.contains(normalized)
    }

    private static func friendlyToolStatus(_ name: String) -> String {
        switch name {
        case "open_app": return "Opening app…"
        case "open_url": return "Opening link…"
        case "ax_press": return "Pressing control…"
        case "ax_set_value": return "Entering text…"
        case "key_chord": return "Sending shortcut…"
        case "type_text": return "Typing…"
        case "query_app": return "Reading app state…"
        case "get_ax_elements": return "Scanning window…"
        case "read_clipboard": return "Reading clipboard…"
        case "set_clipboard": return "Copying to clipboard…"
        case "search_history": return "Searching history…"
        case "remember": return "Saving preference…"
        default: return "Running \(name)…"
        }
    }
}
