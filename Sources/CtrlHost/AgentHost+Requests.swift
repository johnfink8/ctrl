import CtrlAgent
import CtrlCore
import CtrlLink
import Foundation

extension AgentHost {
    // MARK: - Taking Requests

    func submit(_ rawText: String, source: TurnInputSource) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        // "Stop" always works, ahead of every other check.
        if Tier0Matcher.match(text) == .cancel {
            dropWaiting()
            speech.stop()
            if let coordinator {
                Task { await coordinator.cancelCurrentTurn(reason: "Tier 0 stop command") }
            }
            send(.flash(StatusFlash("Stopped", seconds: 1)))
            return
        }

        guard let coordinator else {
            send(.flash(StatusFlash("Agent not initialized (check prompts/system.md and DB).", isError: true, seconds: nil)))
            return
        }

        let arrived = services.now()
        if state.isTurnRunning && !speech.isActive {
            Task {
                if await coordinator.injectMidTurnContext(text, source: source, timestamp: arrived) {
                    send(.contextAdded(text))
                } else {
                    // The turn finished just before the text reached it.
                    waitOrStart(text, source: source, arrived: arrived, coordinator: coordinator)
                }
            }
            return
        }

        // Earlier requests still waiting go first, merged with this one.
        if !isBusy && !waiting.isEmpty {
            let effectiveSource = source != .liveVoice ? source : waitingSource
            waiting.enqueue(text, at: arrived)
            waitingSource = .liveVoice
            if let merged = takeWaiting() { startTurn(merged, source: effectiveSource, coordinator: coordinator) }
            return
        }

        waitOrStart(text, source: source, arrived: arrived, coordinator: coordinator)
    }

    private var isBusy: Bool { state.isTurnRunning || speech.isActive }

    private func waitOrStart(_ text: String, source: TurnInputSource, arrived: Date, coordinator: TurnCoordinator) {
        if isBusy {
            wait(text, source: source, arrived: arrived)
        } else {
            startTurn(text, source: source, coordinator: coordinator)
        }
    }

    private func wait(_ text: String, source: TurnInputSource, arrived: Date) {
        if waiting.isEmpty || source != .liveVoice { waitingSource = source }
        waiting.enqueue(text, at: arrived)
    }

    /// Empties the queue into one request, announcing any that waited too long to still be wanted.
    private func takeWaiting() -> String? {
        let drained = waiting.drainFresh(now: services.now())
        if !drained.droppedTexts.isEmpty {
            let message = "Skipped old queued request(s): \(drained.droppedTexts.joined(separator: "; "))"
            CtrlLogger.shared.warn("app", message)
            announce("Skipped old request", message)
        }
        return drained.text
    }

    /// Runs what is waiting, unless ctrl is busy or the user is talking.
    func runWaitingIfReady() {
        guard !isBusy, !userIsTalking, let coordinator else { return }
        if let merged = takeWaiting() {
            let source = waitingSource
            waitingSource = .liveVoice
            startTurn(merged, source: source, coordinator: coordinator)
            return
        }
        waitToFollowUp()
    }

    // MARK: - Stopping

    private func dropWaiting() {
        waiting.clear()
        waitingSource = .liveVoice
        cancelFollowUpWait()
        followUps.removeAll()
    }

    func stopEverythingWaiting() {
        cancelIdleCompaction()
        dropWaiting()
        speech.stop()
    }

    func stopTask() {
        dropWaiting()
        speech.stop()
        if let coordinator {
            Task { await coordinator.cancelAllTurns(reason: "stopped by user") }
        }
    }

    func haltTask(reason: String) {
        waiting.clear()
        waitingSource = .liveVoice
        cancelFollowUpWait()
        speech.stop()
        if let coordinator {
            Task { await coordinator.cancelCurrentTurn(reason: reason) }
        }
    }

    func yieldToUser() async {
        guard state.isTurnRunning else { return }
        waiting.clear()
        await coordinator?.cancelCurrentTurn(reason: "user takeover")
    }

    /// The agent used its `pause` tool on itself.
    func handleSessionControl(_ action: SessionControlAction, reason: String?) {
        CtrlLogger.shared.info("voice", "pause tool executed: \(action.rawValue)\(reason.map { " (\($0))" } ?? "")")
        waiting.clear()
        if action == .pauseListening { cancelFollowUpWait() }
        speech.stop()
        send(.sessionControl(action))
    }

    // MARK: - Running a Turn

    func startTurn(
        _ text: String,
        source: TurnInputSource,
        followUp: WatchFollowUp? = nil,
        coordinator: TurnCoordinator
    ) {
        if let name = excludedAppInFront() {
            if let followUp {
                followUps.insert(followUp, at: 0)
                waitToFollowUp()
            } else {
                send(.flash(StatusFlash("Paused: \(name) is in Excluded Apps.", isError: true, seconds: 2.5)))
            }
            return
        }

        cancelIdleCompaction()
        activeTurns += 1
        speech.stop()
        send(.turnStarted(status: followUp.map { "Watch: \($0.label)" } ?? text))

        Task {
            let result = await coordinator.runTurn(
                userText: text,
                captureAX: true,
                inputSource: source,
                taintUntrustedContent: followUp?.taint ?? false,
                watchEventDetail: followUp.map { "[Background Watch Triggered: \($0.label)] \($0.detail)" },
                onEvent: { [weak self] event in
                    Task { @MainActor [weak self] in self?.report(event) }
                }
            )
            finish(result, prompt: text, followUp: followUp)
            activeTool = nil
            activeTurns = max(0, activeTurns - 1)
            runWaitingIfReady()
        }
    }

    /// The name of the app in front, if ctrl must leave it alone.
    func excludedAppInFront() -> String? {
        guard let front = services.frontmostApp(), let bundleID = front.bundleID,
              SafetyGate.isExcluded(bundleID: bundleID, appName: front.name, excludedBundleIDs: config.excludedBundleIDs)
        else { return nil }
        return front.name ?? bundleID
    }

    private func report(_ event: TurnEvent) {
        switch event {
        case .textDelta:
            // Replies are structured JSON, checked before any of it is shown or spoken.
            break
        case .toolStarted(let name, _):
            activeTool = name
            send(.turnProgress(.acting(Self.status(forTool: name))))
        case .toolFinished:
            activeTool = nil
        case .status(let text):
            send(.turnProgress(.acting(text)))
        case .reasoning(let text):
            send(.turnProgress(.thinking(text)))
        }
    }

    private func finish(_ result: TurnResult, prompt: String, followUp: WatchFollowUp?) {
        apply(.reloadTraces)
        sendSkills()
        sendVocabulary()
        refreshWatches()
        scheduleIdleCompaction()

        for injection in result.unconsumedInjections {
            wait(injection.text, source: injection.source, arrived: injection.timestamp)
        }
        if !result.droppedStaleInjections.isEmpty {
            announce("Skipped old request", "Skipped an old request: \(result.droppedStaleInjections.joined(separator: "; "))")
        }

        switch result.status {
        case .completed:
            if !result.answerText.isEmpty { log(prompt: prompt, reply: result.answerText) }
            // Never talk over the user. The client shows the answer instead.
            let speaks = config.ttsEnabled && !result.speakText.isEmpty && !userIsTalking
            send(.turnEnded(.answered(Answer(
                id: UUID(),
                prompt: prompt,
                printText: result.printText,
                speakText: result.speakText,
                fullText: result.answerText,
                speech: speaks ? speech.add(Self.sentences(in: result.speakText), config: config) : nil
            ))))
        case .ignored:
            send(.turnEnded(.ignored))
        case .tier0Executed:
            send(.turnEnded(.instant(result.answerText)))
        case .cancelled:
            speech.stop()
            send(.turnEnded(.cancelled(cancellation(result, followUp: followUp))))
        case .failed, .limitReached, .stuckAborted:
            send(.turnEnded(.failed(result.error ?? "Action failed")))
        }
    }

    private func cancellation(_ result: TurnResult, followUp: WatchFollowUp?) -> Cancellation {
        if var followUp, result.error == "user takeover" {
            followUp.attempts += 1
            if followUp.attempts < WatchFollowUp.maxAttempts {
                followUps.insert(followUp, at: 0)
                return .watchPostponed
            }
            announce(
                "Watch follow-up interrupted",
                "Watch follow-up '\(followUp.label)' was interrupted \(followUp.attempts) times and was dropped."
            )
            return .watchDropped
        }
        waiting.clear()
        if result.error?.contains("pause_listening") == true { return .listeningPaused }
        if result.error?.contains("stop_listening") == true { return .listeningStopped }
        return .stopped
    }

    // MARK: - Speaking and Announcing

    private static func sentences(in text: String) -> [String] {
        var buffer = SentenceStreamBuffer()
        let sentences = buffer.append(text) + buffer.flushRemaining()
        return sentences.isEmpty ? [SpeechTextSanitizer.cleanForSpeech(text)] : sentences
    }

    func testVoice() {
        speech.stop()
        send(.speak(speech.add(["Hey, I'm control. Ready when you are."], config: config)))
    }

    /// Tells the user something they did not ask for.
    func announce(_ title: String, _ message: String) {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        log(prompt: title, reply: text)
        let speaks = config.ttsEnabled && !userIsTalking
        send(.notice(Notice(
            title: title,
            text: text,
            speech: speaks ? speech.add([SpeechTextSanitizer.cleanForSpeech(text)], config: config) : nil
        )))
    }

    private func log(prompt: String, reply: String) {
        do {
            try services.replyLog.append(prompt: prompt, reply: reply)
        } catch {
            CtrlLogger.shared.error("replies", "Failed to append reply log: \(error)")
        }
    }

    // MARK: - Idle Compaction

    func cancelIdleCompaction() {
        idleCompaction?.cancel()
        idleCompaction = nil
    }

    private func scheduleIdleCompaction() {
        cancelIdleCompaction()
        guard let coordinator else { return }
        let delay = services.idleCompactionSeconds
        idleCompaction = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            guard !self.state.isTurnRunning, !self.userIsTalking, await coordinator.needsIdleCompaction else { return }
            do {
                guard let result = try await coordinator.compactAndReflect() else { return }
                CtrlLogger.shared.info(
                    "compaction",
                    "Compacted \(result.oldThreadID) -> \(result.newThreadID): entries=\(result.episodicEntriesInserted) hotwords=\(result.hotwordsLearned) skills=\(result.skillsUpdated) failedSkills=\(result.failedSkillUpdates.count)"
                )
                if !result.failedSkillUpdates.isEmpty {
                    for failure in result.failedSkillUpdates {
                        CtrlLogger.shared.warn("compaction", "Unapplied skill note: \(failure)")
                    }
                    self.send(.notice(Notice(
                        title: "Compaction skill note warning",
                        text: "Some learned notes couldn't be saved to disk (carried into the new thread summary):\n"
                            + result.failedSkillUpdates.map { "- \($0)" }.joined(separator: "\n"),
                        alwaysShow: true
                    )))
                }
                self.reloadMemory()
            } catch is CancellationError {
                return
            } catch {
                CtrlLogger.shared.error("compaction", "Idle compaction failed: \(error)")
            }
        }
    }

    private static func status(forTool name: String) -> String {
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
