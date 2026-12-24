import CtrlCore
import CtrlLink
import CtrlSystem
import Foundation

/// A watch that fired and asked for the agent, waiting for a moment when the user will not be disturbed.
struct WatchFollowUp {
    static let limit = 8
    static let maxAttempts = 5
    static let userIdleSeconds = 2.0

    let label: String
    let detail: String
    let instruction: String
    let taint: Bool
    var attempts = 0
}

extension AgentHost {
    func handleWatchEvent(_ event: WatchEvent) {
        refreshWatches()
        guard event.kind == .triggered && event.watch.wakeup == .agent else {
            announce("Watch: \(event.watch.label)", event.detail)
            return
        }
        guard followUps.count < WatchFollowUp.limit else {
            dropFollowUp(event.watch.label, why: "too many pending follow-ups")
            return
        }
        followUps.append(WatchFollowUp(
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
        Task { state.watchLabels = await watchManager.listWatches().map(\.label) }
    }

    func cancelFollowUpWait() {
        followUpWait?.cancel()
        followUpWait = nil
    }

    /// Runs the next follow-up once nothing else is going on, the user is idle, and no excluded app is in front.
    func waitToFollowUp() {
        guard !followUps.isEmpty else {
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
                guard let self, let next = self.followUps.first else { return }
                if let coordinator = self.coordinator {
                    checksWithoutAgent = 0
                    if self.canFollowUp {
                        self.followUps.removeFirst()
                        self.startTurn(next.instruction, source: .watch, followUp: next, coordinator: coordinator)
                        return
                    }
                } else {
                    checksWithoutAgent += 1
                    if checksWithoutAgent >= 20 {
                        self.followUps.removeFirst()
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
            && services.presence.idleForSeconds >= WatchFollowUp.userIdleSeconds
    }
}
