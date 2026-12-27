import CtrlAgent
import CtrlCore
import CtrlLink
import Foundation

extension AgentHost {
    // MARK: - Taking Requests

    /// - Parameter startedAgo: How many seconds ago the user began to say this.
    func submit(_ rawText: String, source: TurnInputSource, startedAgo: Double = 0) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        // "Stop" always works, ahead of every other check.
        if Tier0Matcher.match(text) == .cancel {
            if stopBackgroundWorkIfQuiet() { return dropWaiting() }
            let flash = stoppedFlash()
            dropWaiting()
            speech.stop()
            if let coordinator {
                Task { await coordinator.cancelCurrentTurn(reason: "Tier 0 stop command") }
            }
            send(.flash(flash))
            return
        }

        guard let coordinator else {
            send(.flash(StatusFlash("Agent not initialized (check prompts/system.md and DB).", isError: true, seconds: nil)))
            return
        }

        let now = services.now()
        var words = UserWords(text, source: source, said: now)
        // None of it was played, so it goes without saying that they began before it reached them.
        let heardNothing = unheard.contains { $0.lastSentence == lastReplySentence && $0.heard == 0 }
        words.unheard = unheardSpeech()
        if state.isTurnRunning {
            Task { [words] in
                if await coordinator.hear(words) {
                    send(.contextAdded(text))
                } else {
                    // The turn finished just before the words reached it.
                    wait([words])
                    if !state.isTurnRunning { runWaiting(coordinator) }
                }
            }
            return
        }

        if !heardNothing { words.circumstance = circumstance(startedAt: now.addingTimeInterval(-startedAgo)) }
        // Whatever is still waiting goes first, merged with this.
        waiting.append(words)
        runWaiting(coordinator)
    }

    /// What the model has to know to understand words said outside a turn.
    private func circumstance(startedAt began: Date) -> String? {
        if began < lastReply { return "started before your last reply reached them" }
        return speech.isActive ? "while your last reply was still being spoken" : nil
    }

    /// What the user has not heard of ctrl's speech since they last said something.
    private func unheardSpeech() -> String? {
        defer { unheard.removeAll() }
        return unheard.isEmpty
            ? nil : unheard.map { $0.note(isLastReply: $0.lastSentence == lastReplySentence) }.joined(separator: ", ")
    }

    /// Keeps words that the running turn came too late for, unless the user has said "stop" since.
    private func wait(_ words: [UserWords]) {
        waiting += words.filter { $0.said > stoppedAt }.map { words in
            var words = words
            words.circumstance = "while you were still working on the request before"
            return words
        }
    }

    private func runWaiting(_ coordinator: TurnCoordinator) {
        guard !waiting.isEmpty else { return }
        let words = waiting
        waiting.removeAll()
        startTurn(words, coordinator: coordinator)
    }

    /// Runs what is waiting, unless ctrl is busy or the user is talking.
    func runWaitingIfReady() {
        guard !state.isTurnRunning, !userIsTalking, let coordinator else { return }
        guard waiting.isEmpty else { return runWaiting(coordinator) }
        // Starts the wait over, so that what can run now does not sit out the rest of a pause.
        cancelFollowUpWait()
        waitToFollowUp()
    }

    // MARK: - Stopping

    /// Forgets what the user has said so far. What they say from now on counts, even while the turn is still ending.
    private func dropWords() {
        stoppedAt = services.now()
        waiting.removeAll()
    }

    private func dropWaiting() {
        dropWords()
        cancelFollowUpWait()
        followUps.removeAll()
        Task { await background.holdResults() }
    }

    func stopEverythingWaiting() {
        cancelTidying()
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
        dropWords()
        cancelFollowUpWait()
        speech.stop()
        if let coordinator {
            Task { await coordinator.cancelCurrentTurn(reason: reason) }
        }
    }

    /// The agent used its `pause` tool on itself.
    func handleSessionControl(_ action: SessionControlAction, reason: String?) {
        CtrlLogger.shared.info("voice", "pause tool executed: \(action.rawValue)\(reason.map { " (\($0))" } ?? "")")
        if action == .pauseListening { cancelFollowUpWait() }
        speech.stop()
        send(.sessionControl(action))
    }

    // MARK: - Running a Turn

    func startTurn(_ words: [UserWords], followUp: WatchFollowUp? = nil, coordinator: TurnCoordinator) {
        let text = words.text
        if let name = excludedAppInFront() {
            if let followUp {
                followUps.insert(followUp, at: 0)
                waitToFollowUp()
            } else {
                send(.flash(StatusFlash("Paused: \(name) is in Excluded Apps.", isError: true, seconds: 2.5)))
            }
            return
        }

        cancelTidying()
        activeTurns += 1
        send(.turnStarted(status: followUp.map { "Watch: \($0.label)" } ?? text))

        let earlierWork = Set(work.map(\.id))
        workBeforeTurn = earlierWork
        Task {
            let result = await coordinator.runTurn(
                words,
                now: services.now(),
                watchEventDetail: followUp.map { "[Background Watch Triggered: \($0.label)] \($0.detail)" },
                onEvent: { [weak self] event in
                    Task { @MainActor [weak self] in self?.report(event) }
                }
            )
            let cancelled = finish(result, prompt: text)
            if let problem = await coordinator.takeSaveProblem(), !toldAboutSaving {
                toldAboutSaving = true
                send(.notice(Notice(
                    title: "ctrl can't save its conversation",
                    text: "It carries on, but will not remember this after a restart. \(problem)", alwaysShow: true
                )))
            }
            if cancelled == .stopped {
                for job in await background.jobs where !job.isFinished && !earlierWork.contains(job.id) {
                    await background.cancel(job.id)
                }
            }
            await updateWatches()
            await noteConversationSize()
            let running = work.filter { !$0.isFinished }
            lastTurnStartedWork = running.contains { !earlierWork.contains($0.id) }
            workBeforeTurn = Set(running.map(\.id))
            if cancelled == .stopped, !running.isEmpty { send(.flash(stoppedFlash())) }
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
        case .toolStarted(let name, _):
            send(.turnProgress(.acting(Self.status(forTool: name))))
        case .toolFinished(let name, _, _):
            if name == "watch" { refreshWatches() }
        case .status(let text):
            send(.turnProgress(.acting(text)))
        case .reasoning(let text):
            send(.turnProgress(.thinking(text)))
        }
    }

    /// Reports how a turn ended, and returns why if it was cancelled.
    private func finish(_ result: TurnResult, prompt: String) -> Cancellation? {
        apply(.reloadTraces)
        sendSkills()
        sendVocabulary()
        refreshWatches()
        tidyUpLater()

        wait(result.unheardWords)
        switch result.status {
        case .completed:
            if !result.answerText.isEmpty { log(prompt: prompt, reply: result.answerText) }
            let speaks = canSpeak && !result.speakText.isEmpty
            let lines = speaks ? speech.add(Self.sentences(in: result.speakText), config: config) : nil
            if !result.answerText.isEmpty {
                lastReply = services.now()
                lastReplySentence = lines?.last?.id
            }
            send(.turnEnded(.answered(Answer(
                id: UUID(),
                prompt: prompt,
                printText: result.printText,
                speakText: result.speakText,
                fullText: result.answerText,
                speech: lines
            ))))
        case .ignored:
            send(.turnEnded(.ignored))
        case .tier0Executed:
            send(.turnEnded(.instant(result.answerText)))
        case .cancelled:
            let reason = cancellation(result)
            send(.turnEnded(.cancelled(reason)))
            return reason
        case .failed:
            let reason = result.error ?? "Something went wrong."
            send(.turnEnded(.failed(reason)))
            announce("Couldn't finish", "I couldn't finish that. \(reason)")
        }
        return nil
    }

    private func cancellation(_ result: TurnResult) -> Cancellation {
        if result.error?.contains("pause_listening") == true { return .listeningPaused }
        if result.error?.contains("stop_listening") == true { return .listeningStopped }
        return .stopped
    }

    // MARK: - Speaking and Announcing

    static func sentences(in text: String) -> [String] {
        var buffer = SentenceStreamBuffer()
        let sentences = buffer.append(text) + buffer.flushRemaining()
        return sentences.isEmpty ? [SpeechTextSanitizer.cleanForSpeech(text)] : sentences
    }

    func testVoice() {
        speech.stop()
        send(.speak(speech.add(["Hey, I'm control. Ready when you are."], config: config, isAnnouncement: true)))
    }

    /// Tells the user something they did not ask for.
    func announce(_ title: String, _ message: String) {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        log(prompt: title, reply: text)
        send(.notice(Notice(
            title: title,
            text: text,
            speech: canSpeak ? speech.add([SpeechTextSanitizer.cleanForSpeech(text)], config: config, isAnnouncement: true) : nil
        )))
    }

    private func log(prompt: String, reply: String) {
        do {
            try services.replyLog.append(prompt: prompt, reply: reply)
        } catch {
            CtrlLogger.shared.error("replies", "Failed to append reply log: \(error)")
        }
    }

    // MARK: - Tidying Up

    func cancelTidying() {
        tidying?.cancel()
        tidying = nil
    }

    private func tidyUpLater() {
        cancelTidying()
        guard let coordinator else { return }
        let delay = services.tidyUpSeconds
        tidying = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.state.isTurnRunning, !self.userIsTalking else { return }
            do {
                guard let tidied = try await coordinator.tidyUp() else { return }
                await self.noteConversationSize()
                CtrlLogger.shared.info(
                    "journal",
                    "Wrote \(tidied.entry?.text.count ?? 0) characters: hotwords=\(tidied.hotwords) skills=\(tidied.skills) screenshots=\(tidied.screenshots) trimmed=\(tidied.trimmed)"
                )
                for problem in tidied.problems { CtrlLogger.shared.warn("journal", problem) }
                if !tidied.unsavedSkills.isEmpty {
                    self.send(.notice(Notice(
                        title: "Some notes couldn't be saved as skills",
                        text: "ctrl kept them in its journal instead:\n" + tidied.unsavedSkills.map { "- \($0)" }.joined(separator: "\n"),
                        alwaysShow: true
                    )))
                }
                self.reloadMemory()
            } catch is CancellationError {
                return
            } catch is ModelReplaced {
                return
            } catch {
                CtrlLogger.shared.error("journal", "Could not tidy up the conversation: \(error)")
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
        case "background": return "Checking on background work…"
        case "pause": return "Pausing…"
        default: return "Running \(name)…"
        }
    }
}
