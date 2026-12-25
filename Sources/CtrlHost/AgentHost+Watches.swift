import CtrlCore
import CtrlLink
import CtrlSystem
import Foundation

/// A watch that fired and asked for the agent, waiting until ctrl is free.
struct WatchFollowUp {
    let id: String
    let label: String
    let detail: String
    let instruction: String
    let taint: Bool
}

extension AgentHost {
    func handleWatchEvent(_ event: WatchEvent) {
        refreshWatches()
        guard event.kind == .triggered && event.watch.wakeup == .agent else {
            announce("Watch: \(event.watch.label)", event.detail)
            return
        }
        followUps.append(WatchFollowUp(
            id: event.watch.id,
            label: event.watch.label,
            detail: event.detail,
            instruction: event.watch.onTrigger?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            taint: event.carriesUntrustedContent
        ))
        waitToFollowUp()
    }

    private func dropFollowUp(_ label: String, why: String) {
        let message = "Watch follow-up dropped (\(why)): \(label)."
        CtrlLogger.shared.warn("watch", message)
        announce("Watch follow-up dropped", message)
    }

    func refreshWatches() {
        Task { await updateWatches() }
    }

    func updateWatches() async {
        let active = await watchManager.listWatches()
        work = await background.jobs
        let watches = work.map { WatchInfo($0) } + active.map { WatchInfo($0) } + followUps.map { WatchInfo($0) }
        if state.watches != watches { state.watches = watches }
    }

    /// Returns how many it cancelled: none if the watch or work had already ended and been dealt with.
    func cancelWatch(_ id: String) async -> Int {
        if await background.cancel(id) != nil {
            await updateWatches()
            return 1
        }
        let waiting = followUps.count
        followUps.removeAll { $0.id == id }
        var cancelled = waiting - followUps.count
        do {
            try await watchManager.cancelWatch(id: id)
            cancelled += 1
        } catch {
            CtrlLogger.shared.info("watch", "Nothing left to cancel for \(id): \(error)")
        }
        await updateWatches()
        return cancelled
    }

    func cancelFollowUpWait() {
        followUpWait?.cancel()
        followUpWait = nil
    }

    private var resultsAreWaiting: Bool { work.contains(where: \.isFinished) }

    /// Hands over results of finished work, then runs the next follow-up, each once nothing else is going on, nobody is
    /// talking, and no excluded app is in front.
    func waitToFollowUp() {
        guard resultsAreWaiting || !followUps.isEmpty else {
            cancelFollowUpWait()
            return
        }
        guard followUpWait == nil else { return }
        let id = UUID()
        followUpWaitID = id
        followUpWait = Task { [weak self] in
            defer { if let self, self.followUpWaitID == id { self.followUpWait = nil } }
            var checksWithoutAgent = 0
            while !Task.isCancelled {
                guard let self, self.resultsAreWaiting || !self.followUps.isEmpty else { return }
                if let coordinator = self.coordinator {
                    checksWithoutAgent = 0
                    if self.canFollowUp {
                        if self.resultsAreWaiting { return self.resultsTurn(coordinator) }
                        let next = self.followUps.removeFirst()
                        self.startTurn([UserWords(next.instruction, source: .watch)], followUp: next, coordinator: coordinator)
                        return
                    }
                } else if !self.followUps.isEmpty {
                    checksWithoutAgent += 1
                    if checksWithoutAgent >= 20 {
                        let next = self.followUps.removeFirst()
                        self.dropFollowUp(next.label, why: "agent not initialized")
                        checksWithoutAgent = 0
                    }
                }
                try? await Task.sleep(for: .seconds(self.services.followUpPollSeconds))
            }
        }
    }

    private var canFollowUp: Bool {
        !state.isTurnRunning && !speech.isActive && !userIsTalking && waiting.isEmpty
            && excludedAppInFront() == nil
    }
}

extension WatchInfo {
    init(_ watch: WatchSummary) {
        let end = watch.expiresAt.map { Date(timeIntervalSince1970: $0) }
        let status: Status = if watch.condition == .elapsed, let end {
            .timer(due: end)
        } else {
            .waiting(what: Self.awaited(by: watch), until: end)
        }
        self.init(
            id: watch.id,
            label: watch.label,
            status: status,
            nextStep: watch.wakeup == .agent ? watch.onTrigger : nil
        )
    }

    init(_ followUp: WatchFollowUp) {
        self.init(id: followUp.id, label: followUp.label, status: .happened, nextStep: followUp.instruction)
    }

    private static func awaited(by watch: WatchSummary) -> String {
        let name = watch.target ?? "it"
        let target = watch.kind == .file ? (name as NSString).lastPathComponent : name
        let pattern = "\u{201C}\(watch.pattern ?? "")\u{201D}"
        return switch watch.condition {
        case .elapsed: "the time to come"
        case .exists: "\(target) to appear"
        case .changed: "\(target) to change"
        case .newFile: "a new file in \(target)"
        case .contains: "\(pattern) in \(target)"
        case .exits: "\(target) to finish"
        case .titleContains: "a \(target) window called \(pattern)"
        case .titleChanges: "a \(target) window to change its title"
        case .axContains: "\(target) to show \(pattern)"
        case .axDisappears: "\(pattern) to go away in \(target)"
        case .axIdle: "\(target) to go quiet"
        }
    }
}
