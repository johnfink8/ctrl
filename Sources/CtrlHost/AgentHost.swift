import CtrlAgent
import CtrlCore
import CtrlInference
import CtrlLink
import CtrlSystem
import Foundation

/// The core of ctrl: the agent, the apps it controls, what it remembers, and the speech it makes.
///
/// It has no microphone, speaker, hotkeys or windows. A client provides those and talks to it only through
/// `ClientMessage` and `HostMessage`.
@MainActor
public final class AgentHost {
    public internal(set) var state = HostState() {
        didSet {
            guard state != oldValue else { return }
            send(.state(state))
            onStateChange(state)
        }
    }
    /// For the machine the core runs on to show how it is doing.
    public var onStateChange: (HostState) -> Void = { _ in }

    let services: HostServices
    /// Only the core's own settings in here are meaningful. The client's keep their defaults.
    var config: HostSettings
    let store: CtrlStore?
    let watchManager: WatchManager
    let background = BackgroundWork()
    let speech: SpeechQueue
    /// Owns the conversation, so there is only ever one.
    private(set) var coordinator: TurnCoordinator?
    private var deliver: ((HostMessage) -> Void)?
    /// What happened while no client was connected, oldest first.
    private var missed: [HostMessage] = []
    private static let missedLimit = 20

    // Requests (AgentHost+Requests.swift)
    /// What the user said that no turn has dealt with yet. It becomes one request as soon as ctrl is free.
    var waiting: [UserWords] = [] {
        didSet { state.queuedPreview = waiting.text }
    }
    /// The user wants nothing done about what they said up to this moment.
    var stoppedAt = Date.distantPast
    /// When ctrl last answered.
    var lastReply = Date.distantPast
    /// How the user last cut ctrl's speech off, until their next words.
    var cutOff: String?
    var activeTurns = 0 {
        didSet {
            if activeTurns == 0, oldValue > 0 { lastBusy = services.now() }
            state.isTurnRunning = activeTurns > 0
        }
    }
    /// When a turn or speech last ended.
    var lastBusy = Date.distantPast
    var userIsTalking = false
    /// Tidies up the conversation once the user has been away for a while.
    var tidying: Task<Void, Never>?
    var toldAboutSaving = false

    // Watches (AgentHost+Watches.swift)
    var followUps: [WatchFollowUp] = [] {
        didSet { refreshWatches() }
    }
    var followUpWait: Task<Void, Never>?
    var followUpWaitID = UUID()

    // Background work (AgentHost+Background.swift)
    /// What is running, and what is finished and still to be handed to the agent.
    var work: [BackgroundWork.Job] = []
    /// Work that was there before the latest turn. "Stop" during a turn ends only what the turn itself started.
    var workBeforeTurn: Set<String> = []
    /// Whether the last turn left behind work of its own.
    var lastTurnStartedWork = false
    var backgroundWatch: Task<Void, Never>?

    // Setup (AgentHost+Setup.swift)
    /// Why there is no agent, so a reachable server is not reported as ready to use.
    var agentInitError: String?
    var isShuttingDown = false
    /// Identifies the latest server check. An older one still waiting for its server must not report its result.
    var serverCheck: UInt64 = 0

    // Memory (AgentHost+Memory.swift)
    var profileText = ""
    var migrationDiagnostics: [String] = []
    var lastJournalQuery = ""
    var sentVocabulary: [String]?

    public init(settings: HostSettings, services: HostServices) {
        self.services = services
        config = settings
        speech = SpeechQueue(engines: services.engines)

        var openedStore: CtrlStore?
        var storeError: String?
        do {
            openedStore = try services.openStore()
        } catch {
            storeError = "DB error: \(error)"
            CtrlLogger.shared.error("app", "Failed to open CtrlStore: \(error)")
        }
        store = openedStore
        watchManager = WatchManager(store: openedStore)
        if let storeError {
            state.connection = .error
            state.connectionText = storeError
            agentInitError = storeError
        }

        if let openedStore { prepareSkills(migratingFrom: openedStore) }
        loadProfile()
        refreshSavedKeys()
        refreshPermissions()
        makeCoordinator()

        speech.send = { [weak self] in self?.send($0) }
        speech.onIdle = { [weak self] in
            guard let self else { return }
            lastBusy = self.services.now()
            runWaitingIfReady()
        }
        speech.onCutOff = { [weak self] sentence in
            self?.cutOff = sentence.map { "after cutting off your speech, which got as far as \"\(Self.ending(of: $0))\"" }
                ?? "after cutting off your speech before any of it was heard"
        }
        speech.onStatus = { [weak self] in self?.state.voiceStatus = $0 }
        speech.speechServerKey = { [weak self] config in
            guard let server = config.ttsBaseURL else { return nil }
            return self?.savedKey { try $0.speechKey(.ttsAPIKey, for: server) }
        }
        followBackgroundWork()
    }

    // MARK: - Client

    /// Connects a client and sends it everything it shows.
    public func attach(_ deliver: @escaping (HostMessage) -> Void) {
        self.deliver = deliver
        send(.settings(config))
        send(.state(state))
        send(.memory(.inventory(services.inventory.formattedPromptBlock())))
        sentVocabulary = nil
        reloadMemory()
        let missed = missed
        self.missed.removeAll()
        for message in missed { send(message) }
    }

    /// The client is gone, perhaps without having received `undelivered`. A running task carries on, silently.
    public func detach(undelivered: [HostMessage] = []) {
        guard deliver != nil else { return }
        deliver = nil
        for message in undelivered { keep(message) }
        userIsTalking = false
        speech.clientLeft()
        runWaitingIfReady()
    }

    var canSpeak: Bool { config.ttsEnabled && deliver != nil }

    func send(_ message: HostMessage) {
        if let deliver {
            deliver(message)
        } else {
            keep(message)
        }
    }

    private func keep(_ message: HostMessage) {
        guard message.isWorthKeeping else { return }
        missed.append(message.silent)
        if missed.count > Self.missedLimit { missed.removeFirst() }
    }

    public func receive(_ message: ClientMessage) {
        switch message {
        case .submit(let text, let source, let startedAgo): submit(text, source: source, startedAgo: startedAgo)
        case .stopTask: stopTask()
        case .haltTask(let reason): haltTask(reason: reason)
        case .capturingVoice(let talking):
            userIsTalking = talking
            if talking { cancelTidying() }
        case .resumeQueue: runWaitingIfReady()
        case .speechEnded(let id, let heard): speech.ended(through: id, heard: heard)
        case .testVoice: testVoice()
        case .changeSettings(let settings): changeSettings(settings)
        case .refreshPermissions: refreshPermissions()
        case .askForScreenRecording:
            services.askForScreenRecording()
            refreshPermissions()
        case .edit(let edit): apply(edit)
        case .open(let file): open(file)
        case .request(let id, let request): answer(request, id: id)
        }
    }

    private func answer(_ request: HostRequest, id: UUID) {
        switch request {
        case .setKey(let key, let value):
            send(.reply(id: id, .done(setKey(key, value: value))))
        case .connect(let url, let modelID, let newKey):
            send(.reply(id: id, .done(connect(to: url, modelID: modelID, newKey: newKey))))
        case .killSwitch:
            stopEverythingWaiting()
            Task {
                let cancelled = await watchManager.cancelWatches(wakeup: .agent).count
                var stopped = await background.cancelAll().count
                await coordinator?.cancelAllTurns(reason: "Esc Esc kill switch")
                // Again, for anything the turn moved to the background in between.
                stopped += await background.cancelAll().count
                refreshWatches()
                send(.reply(id: id, .count(cancelled + stopped)))
            }
        case .cancelAllWatches:
            Task {
                let count = await watchManager.cancelAllWatches() + followUps.count + background.cancelAll().count
                cancelFollowUpWait()
                followUps.removeAll()
                await updateWatches()
                send(.reply(id: id, .count(count)))
            }
        case .cancelWatch(let watchID):
            Task {
                let count = await cancelWatch(watchID)
                send(.reply(id: id, .count(count)))
            }
        }
    }

    // MARK: - Lifecycle

    /// Loads the voice, brings back saved watches, and connects to the model server.
    public func start() async {
        Task.detached(priority: .background) { CommandOutput.removeOld() }
        speech.prepare(for: config)
        await watchManager.setEventHandler { [weak self] event in
            Task { @MainActor [weak self] in self?.handleWatchEvent(event) }
        }
        let restored = await watchManager.restorePersistedWatches(excludedBundleIDs: config.excludedBundleIDs)
        refreshWatches()
        await checkServer()
        for event in restored.events { handleWatchEvent(event) }
    }

    public func shutdown() {
        isShuttingDown = true
        stopEverythingWaiting()
        // The app may be gone right after this, so what has to be saved is saved here.
        if let store {
            do {
                try store.setConversationClosed(at: services.now())
            } catch {
                CtrlLogger.shared.error("db", "Could not note that ctrl is quitting: \(error)")
            }
        }
        // Leaves the saved watches in place, so they carry on after a restart.
        Task { await watchManager.stopAllForShutdown() }
        Task { [coordinator, background] in
            await coordinator?.shutDown()
            await background.cancelAll()
        }
    }

    /// Picks up the conversation where it was left.
    func makeCoordinator() {
        guard let store else { return }
        do {
            coordinator = try TurnCoordinator(
                inference: makeModel(),
                environment: services.makeDesktop { [weak self] action, reason in
                    Task { @MainActor [weak self] in self?.handleSessionControl(action, reason: reason) }
                },
                store: store,
                skillStore: services.skillStore,
                watchManager: watchManager,
                background: background,
                config: config,
                systemPrompt: try services.systemPrompt(),
                journalPrompt: try services.journalPrompt(),
                inventory: services.inventory,
                limits: AgentLimits(toolWaitSeconds: services.toolWaitSeconds),
                build: services.build,
                clock: services.now,
                userIdleSeconds: { [presence = services.presence] in presence.idleSeconds }
            )
        } catch {
            state.connection = .error
            state.connectionText = "Prompt/Init error: \(error)"
            agentInitError = state.connectionText
            CtrlLogger.shared.error("app", "Failed to build TurnCoordinator: \(error)")
        }
    }
}
