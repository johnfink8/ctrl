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
    case thinking(status: String)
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
    /// True when Live Mode is paused via `"pause control"` (ignores all speech except `"resume control"` / `"mute control"`).
    var isLivePaused: Bool = false
    /// H8: Ref-counted active turns so overlapping/queued turns never drop takeover protection early.
    private var activeTurnCount: Int = 0
    var isTurnRunning: Bool { activeTurnCount > 0 }
    /// B1/B2: True while a confirmation bar is open and awaiting user Allow/Cancel.
    private(set) var isAwaitingConfirmation: Bool = false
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
    private var finalizeTask: Task<Void, Never>?
    private var pttSafetyTimer: Task<Void, Never>?
    private var voiceGeneration: UInt64 = 0
    private var hudGeneration: UInt64 = 0
    private var sfnxPCMBuffer = Data()
    private var preRoll = AudioPreRollBuffer(maxChunks: 20)
    private var eosDetector: LocalEOSDetector
    private let clock = SessionClock()
    private var pillDismissTask: Task<Void, Never>?
    private var confirmationContinuation: CheckedContinuation<ConfirmationOutcome, Never>?
    private var pttActive = false
    private var liveSessionStarted = false
    private var liveHasTranscript = false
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
            // M10: Ensure macOS 26 Apple Dictation ANE assets are installed proactively.
            if config.sttBackend == .appleDictation {
                do {
                    try await AppleDictationSTT().ensureAssetsInstalled()
                } catch {
                    CtrlLogger.shared.warn("stt", "Apple Dictation asset check failed: \(error)")
                }
            }
            await discoverAndWarmUp()
            if config.liveVADEnabled {
                startLiveListening()
            }
        }
    }

    func shutdown() {
        // M1: App quit stops the mic WITHOUT flipping persisted `config.liveVADEnabled` off!
        voiceGeneration &+= 1
        finalizeTask?.cancel()
        finalizeTask = nil
        stopLiveListening(disablePersisted: false)
        cancelVoiceCapture()
        resolveConfirmation(approved: false, reason: "app quitting")
        inputMonitor.stop()
        if let coord = coordinator {
            Task { await coord.cancelAllTurns(reason: "app quitting") }
        }
    }

    /// Saves updated settings immediately and live-applies them without restarting `Ctrl.app`.
    func applyConfig(_ mutate: (inout CtrlConfig) -> Void) {
        let oldURL = config.serverBaseURL
        let oldModel = config.modelID
        let oldLive = config.liveVADEnabled
        let oldMic = config.microphoneDeviceID
        let oldTrigger = config.pushToTalkTrigger
        mutate(&config)
        do {
            try configStore.save(config)
        } catch {
            CtrlLogger.shared.error("app", "Failed to save config: \(error)")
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
        mic.deviceID = config.microphoneDeviceID

        // M9: Switching microphone device while Live is running restarts the audio tap onto the new device.
        if oldMic != config.microphoneDeviceID && isLiveListening && !pttActive {
            mic.stop()
            do {
                configureMicRouter()
                try mic.start()
            } catch {
                CtrlLogger.shared.error("audio", "Failed to switch microphone: \(error)")
                setHUD(.error("Microphone switch failed: \(error.localizedDescription)"))
                scheduleAutoDismiss(after: 3.0)
            }
        }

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
                stopLiveListening(disablePersisted: false)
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
            // M5: Never silently swap the user's configured model; report a clear status warning if missing.
            if !models.isEmpty && !models.contains(where: { $0.id == config.modelID }) {
                let avail = models.map(\.id).prefix(3).joined(separator: ", ")
                serverStatusText = "Model '\(config.modelID)' not found on server (available: \(avail))"
                CtrlLogger.shared.warn("app", serverStatusText)
                return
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

        // Instant local voice recourse: pause / resume / mute Live Listening without a model round-trip.
        if isLiveListening, let cmd = LiveVoiceCommand.match(text) {
            switch cmd {
            case .pause:
                pauseLiveListening()
                return
            case .resume:
                resumeLiveListening()
                return
            case .stopLive:
                stopLiveListening(disablePersisted: true)
                setHUD(.acting(status: "Live listening off"))
                scheduleAutoDismiss(after: 1.2)
                return
            }
        }

        guard let coord = coordinator else {
            setHUD(.error("Agent not initialized (check prompts/system.md and DB)."))
            return
        }

        // Respect excluded apps (e.g. password managers) before touching AX or posting input!
        if let frontBundle = Apps.frontmost?.bundleIdentifier,
           SafetyGate.isExcluded(bundleID: frontBundle, appName: Apps.frontmost?.localizedName, excludedBundleIDs: config.excludedBundleIDs) {
            setHUD(.error("Paused: \(Apps.frontmost?.localizedName ?? frontBundle) is in Excluded Apps."))
            scheduleAutoDismiss(after: 2.5)
            return
        }

        pillDismissTask?.cancel()
        activeTurnCount += 1
        streamingAnswerBuffer = ""
        onStatusGlyphAccentChanged?(true)
        setHUD(.acting(status: text))

        Task {
            defer {
                self.activeTurnCount = max(0, self.activeTurnCount - 1)
                self.onStatusGlyphAccentChanged?(self.isTurnRunning || self.isLiveListening)
            }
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
                            if !self.streamingAnswerBuffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                self.setHUD(.answer(text: self.streamingAnswerBuffer, isStreaming: true))
                            }
                        case .toolStarted(let name, _):
                            self.setHUD(.acting(status: Self.friendlyToolStatus(name)))
                        case .toolFinished(_, _, _):
                            break
                        case .confirmationRequired(let summary, let risk, let source):
                            self.setHUD(.confirming(summary: summary, risk: risk, source: source))
                        case .status(let s):
                            self.setHUD(.acting(status: s))
                        case .reasoning(let s):
                            self.setHUD(.thinking(status: s))
                        }
                    }
                }
            )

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

    func resolveConfirmation(approved: Bool, reason: String = "Cancelled by user") {
        // Security: never allow synthetic input posted by ctrl to approve its own confirmation bar!
        if approved && InjectedInput.shared.posting {
            CtrlLogger.shared.warn("safety", "Rejected confirmation click while synthetic input was in flight")
            return
        }
        guard let cont = confirmationContinuation else { return }
        confirmationContinuation = nil
        isAwaitingConfirmation = false
        if approved {
            setHUD(.acting(status: "Allowed…"), force: true)
            cont.resume(returning: .approved)
        } else {
            setHUD(.acting(status: "Cancelled"), force: true)
            scheduleAutoDismiss(after: 1.0)
            cont.resume(returning: .denied(reason: reason))
        }
    }

    func dismissHUD() {
        pillDismissTask?.cancel()
        if confirmationContinuation != nil {
            resolveConfirmation(approved: false)
            return
        }
        setHUD(.idle)
    }

    /// B2: Cancellation-safe confirmation prompt. If the turn task is cancelled (timeout, `Esc Esc`,
    /// or shutdown), `withTaskCancellationHandler` immediately resolves the continuation as denied
    /// so the turn slot is NEVER deadlocked.
    private func requestUserConfirmation(summary: String, risk: SafetyRisk, source: String) async -> ConfirmationOutcome {
        if Task.isCancelled {
            return .denied(reason: "Cancelled before confirmation")
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                // Defensive: if a prior continuation somehow lingered, deny it so it can never leak.
                if let prior = self.confirmationContinuation {
                    self.confirmationContinuation = nil
                    prior.resume(returning: .denied(reason: "Superseded"))
                }
                self.confirmationContinuation = cont
                self.isAwaitingConfirmation = true
                self.pillDismissTask?.cancel()
                self.setHUD(.confirming(summary: summary, risk: risk, source: source), force: true)
                if Task.isCancelled {
                    self.resolveConfirmation(approved: false, reason: "Cancelled")
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resolveConfirmation(approved: false, reason: "Cancelled")
            }
        }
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
        mic.deviceID = config.microphoneDeviceID
        mic.onRawBuffer = nil
        mic.onChunk = { [weak self] pcm in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.pttActive {
                    self.handlePTTChunk(pcm)
                } else if self.isLiveListening {
                    self.handleLiveVADChunk(pcm)
                } else {
                    self.preRoll.append(pcm)
                }
            }
        }
    }

    private func handlePTTChunk(_ pcm: Data) {
        if config.sttBackend == .sfnx {
            sfnxPCMBuffer.append(pcm)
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
        do {
            try mic.start()
            onHUDStateChanged?(hudState)
        } catch {
            isLiveListening = false
            isLivePaused = false
            onStatusGlyphAccentChanged?(false)
            setHUD(.error("Microphone error: \(error.localizedDescription)"))
            scheduleAutoDismiss(after: 3.0)
        }
    }

    func pauseLiveListening() {
        guard isLiveListening, !isLivePaused else { return }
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
    }

    func resumeLiveListening() {
        guard isLiveListening, isLivePaused else { return }
        isLivePaused = false
        liveSessionStarted = false
        liveHasTranscript = false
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
            streamingSTT?.cancel()
            streamingSTT = nil
            streamingStartTask?.cancel()
            streamingStartTask = nil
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
        } else {
            if config.sttBackend == .sfnx {
                sfnxPCMBuffer.append(pcm)
            } else {
                streamingSTT?.appendPCM24kMono(pcm)
            }
        }

        let ev = eosDetector.feed(rms: rms, at: now)
        let paused = isLivePaused
        switch ev {
        case .speechStarted:
            liveSessionStarted = true
            liveHasTranscript = false
            sfnxPCMBuffer.removeAll(keepingCapacity: true)
            var preRollBytes = Data()
            for chunk in preRoll.drain() {
                sfnxPCMBuffer.append(chunk)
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
            sfnxPCMBuffer.removeAll(keepingCapacity: true)
            if !paused {
                setHUD(.idle)
            }
        case .none:
            if !paused, liveSessionStarted, case .listening(let partial, _, _) = hudState {
                setHUD(.listening(transcript: partial, level: level, liveMode: true))
            }
        }
    }

    private func handlePTTBeginPreCapture() {
        // M2: Do NOT start the microphone on initial modifier-down (<180ms hold threshold) so
        // ordinary `Ctrl+C`, `Ctrl+R`, and `Ctrl+Click` never touch the mic or flash the orange dot.
        // If Live Mode already has the mic running, `preRoll` is already populated.
    }

    private func handlePTTCancelPreCapture() {
        // H7: Also handles slow-chord cancellation (e.g. hold Control > 180ms then press C or click).
        guard pttActive else { return }
        cancelVoiceCapture()
        setHUD(.idle)
    }

    private func handlePTTStartListening() {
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
        if !mic.running {
            do {
                try mic.start()
            } catch {
                // M5: Fail loudly instead of displaying "Listening…" when the mic cannot start.
                CtrlLogger.shared.error("audio", "Push-to-Talk mic.start failed: \(error)")
                setHUD(.error("Microphone failed to start: \(error.localizedDescription)"))
                scheduleAutoDismiss(after: 3.0)
                return
            }
        }

        pttActive = true
        onStatusGlyphAccentChanged?(true)
        pillDismissTask?.cancel()
        sfnxPCMBuffer.removeAll(keepingCapacity: true)
        var preRollBytes = Data()
        for chunk in preRoll.drain() {
            sfnxPCMBuffer.append(chunk)
            preRollBytes.append(chunk)
        }
        setHUD(.listening(transcript: "Listening…", level: 0, liveMode: false))

        // M12: Max 30 s PTT safety timeout so a missed key-up never strands the mic open forever.
        pttSafetyTimer?.cancel()
        pttSafetyTimer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.pttActive else { return }
                CtrlLogger.shared.warn("stt", "PTT max hold duration (30s) reached; finalizing capture")
                self.handlePTTFinishListening()
            }
        }

        if config.sttBackend == .appleDictation {
            startStreamingDictation(liveMode: false, preRollPCM: preRollBytes)
        }
    }

    private func handlePTTFinishListening() {
        guard pttActive else { return }
        pttActive = false
        pttSafetyTimer?.cancel()
        pttSafetyTimer = nil
        if !isLiveListening {
            mic.stop()
        } else {
            eosDetector.reset()
        }
        finalizeVoiceAndDispatch(liveMode: false, hadLivePartial: true)
    }

    private func cancelVoiceCapture() {
        pttActive = false
        pttSafetyTimer?.cancel()
        pttSafetyTimer = nil
        liveSessionStarted = false
        liveHasTranscript = false
        streamingSTT?.cancel()
        streamingSTT = nil
        streamingStartTask?.cancel()
        streamingStartTask = nil
        if !isLiveListening {
            mic.stop()
            onStatusGlyphAccentChanged?(isTurnRunning)
        } else {
            eosDetector.reset()
        }
        sfnxPCMBuffer.removeAll(keepingCapacity: true)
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
        let session = StreamingDictationSession(hotwords: terms, preRollPCM24kMono: preRollPCM) { [weak self] text, isFinal in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if liveMode {
                    self.eosDetector.noteTranscriptUpdate(isFinal: isFinal)
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.liveHasTranscript = true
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
                if !silentWhilePaused {
                    self.setHUD(.error("Dictation unavailable: \(error.localizedDescription)"))
                    self.scheduleAutoDismiss(after: 2.5)
                }
            }
        }
    }

    private func finalizeVoiceAndDispatch(liveMode: Bool, hadLivePartial: Bool, wasPaused: Bool = false) {
        let backend = config.sttBackend
        let activeSession = streamingSTT
        let startTask = streamingStartTask
        streamingSTT = nil
        streamingStartTask = nil
        let capturedPCM = sfnxPCMBuffer
        sfnxPCMBuffer.removeAll(keepingCapacity: true)
        let gen = voiceGeneration

        finalizeTask?.cancel()
        finalizeTask = Task { [weak self] in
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
                case .sfnx:
                    guard !capturedPCM.isEmpty else {
                        if !wasPaused, case .listening = self.hudState { self.setHUD(.idle) }
                        return
                    }
                    let wav = WAVEncoder.encodePCM16Mono(capturedPCM, sampleRate: 24_000)
                    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ctrl-utt-\(UUID().uuidString).wav")
                    try wav.write(to: tmp)
                    defer { try? FileManager.default.removeItem(at: tmp) }
                    let hotwordsList = HotwordBuilder.build(store: self.store, inventory: self.inventory, profileText: self.profileText)
                    let client = SfnxSTTClient(baseURL: self.config.serverBaseURL, model: self.config.sttModelID, timeoutSeconds: self.config.sttTimeoutSeconds)
                    sttResult = try await client.transcribe(audioFileURL: tmp, hotwords: hotwordsList)
                }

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
                        case .stopLive:
                            self.stopLiveListening(disablePersisted: true)
                            self.setHUD(.acting(status: "Live listening off"))
                            self.scheduleAutoDismiss(after: 1.2)
                        case .pause:
                            break
                        }
                    }
                    return
                }

                if text.isEmpty {
                    self.onStatusGlyphAccentChanged?(self.isTurnRunning || (self.isLiveListening && !self.isLivePaused))
                    if case .listening = self.hudState { self.setHUD(.idle) }
                    return
                }
                // H4: Suppress pure noise triggers in Live Mode if transcriber produced only punctuation.
                if liveMode && !hadLivePartial && text.unicodeScalars.allSatisfy({ !CharacterSet.alphanumerics.contains($0) }) {
                    self.onStatusGlyphAccentChanged?(self.isTurnRunning || (self.isLiveListening && !self.isLivePaused))
                    if case .listening = self.hudState { self.setHUD(.idle) }
                    return
                }
                CtrlLogger.shared.info("stt", "provider=\(sttResult.provider) post_eos=\(sttResult.elapsedMs)ms chars=\(text.count) text=\"\(text)\"")
                self.submitUserRequest(text)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled && self.voiceGeneration == gen else { return }
                if !wasPaused {
                    self.onStatusGlyphAccentChanged?(self.isTurnRunning || (self.isLiveListening && !self.isLivePaused))
                    self.setHUD(.error("STT error: \(error.localizedDescription)"))
                    self.scheduleAutoDismiss(after: 2.5)
                }
            }
        }
    }

    // MARK: - Memory & Traces Management (Settings UI)

    func reloadMemorySnapshots() {
        guard let store else { return }
        do { profileText = try store.loadProfile() } catch {
            CtrlLogger.shared.error("db", "Failed to load profile: \(error)")
        }
        do { appRules = try store.listAppRules() } catch {
            CtrlLogger.shared.error("db", "Failed to load app rules: \(error)")
        }
        do { hotwords = try store.rankedHotwords(limit: 200) } catch {
            CtrlLogger.shared.error("db", "Failed to load hotwords: \(error)")
        }
        do { traces = try store.listTraces(limit: 50) } catch {
            CtrlLogger.shared.error("db", "Failed to load traces: \(error)")
        }
    }

    func reloadTraces() {
        guard let store else { return }
        do { traces = try store.listTraces(limit: 50) } catch {
            CtrlLogger.shared.error("db", "Failed to load traces: \(error)")
        }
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
            return MainActor.assumeIsolated { self.isTurnRunning && !self.isAwaitingConfirmation }
        }
        inputMonitor.awaitingConfirmation = { [weak self] in
            guard let self else { return false }
            return MainActor.assumeIsolated { self.isAwaitingConfirmation }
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
                } else if self.isAwaitingConfirmation {
                    self.resolveConfirmation(approved: false)
                }
            }
        }
        inputMonitor.onConfirmApprove = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isAwaitingConfirmation else { return }
                self.resolveConfirmation(approved: true)
            }
        }
        inputMonitor.onKillSwitch = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasLive = self.isLiveListening
                // B3: Bump generation, cancel finalizing speech, stop Live, deny confirmation, and flush ALL queued turns!
                self.voiceGeneration &+= 1
                self.finalizeTask?.cancel()
                self.finalizeTask = nil
                self.stopLiveListening(disablePersisted: true)
                self.cancelVoiceCapture()
                self.resolveConfirmation(approved: false, reason: "Esc Esc kill switch")
                if let coord = self.coordinator {
                    await coord.cancelAllTurns(reason: "Esc Esc kill switch")
                }
                self.setHUD(.acting(status: wasLive ? "Live listening off (Esc Esc)" : "Stopped (Esc Esc)"), force: true)
                self.scheduleAutoDismiss(after: 1.2)
            }
        }
        inputMonitor.onUserTakeover = { [weak self] in
            Task { @MainActor [weak self] in
                // B1: Never trigger takeover while the user is clicking Allow/Cancel on a confirmation bar!
                guard let self, self.isTurnRunning, !self.isAwaitingConfirmation else { return }
                if let coord = self.coordinator {
                    await coord.cancelCurrentTurn(reason: "user takeover")
                }
            }
        }
    }

    private func setHUD(_ next: HUDState, force: Bool = false) {
        // B2: Never allow background HUD transitions (listening, auto-dismiss, etc.) to overwrite a pending confirmation!
        if isAwaitingConfirmation && !force {
            return
        }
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
                guard let self, self.hudGeneration == expectedGen, !self.isAwaitingConfirmation else { return }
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
        case "key_chord": return "Sending shortcut…"
        case "type_text": return "Typing…"
        case "scroll": return "Scrolling…"
        case "query_app": return "Reading app state…"
        case "get_ax_elements": return "Scanning window…"
        case "menu_bar": return "Using menu bar…"
        case "windows": return "Managing windows…"
        case "browser": return "Using browser…"
        case "look_at_screen": return "Looking at screen…"
        case "pointer": return "Using pointer…"
        case "clipboard": return "Using clipboard…"
        case "read_clipboard": return "Reading clipboard…"
        case "set_clipboard": return "Copying to clipboard…"
        case "search_history": return "Searching history…"
        case "remember": return "Saving preference…"
        default: return "Running \(name)…"
        }
    }
}
