import CtrlAgent
import CtrlCore
import CtrlLink
import Foundation

/// Slow tools carry on in `BackgroundWork` after ctrl has moved on. The host shows them, stops them, and wakes the agent
/// for their results.
extension AgentHost {
    func followBackgroundWork() {
        backgroundWatch = Task { [weak self, changes = background.changes] in
            for await _ in changes {
                guard let self else { return }
                await self.updateWatches()
                self.waitToFollowUp()
            }
        }
    }

    func resultsTurn(_ coordinator: TurnCoordinator) {
        let done = work.filter(\.isFinished).map { Self.shortened($0.what) }
        startTurn([UserWords("Finished: \(done.joined(separator: "; "))", source: .background)], coordinator: coordinator)
    }

    /// "Stop" means whatever ctrl is doing or saying, with all that the current request started. Only when ctrl has been quiet
    /// does it mean the work behind the scenes.
    func stopBackgroundWorkIfQuiet() -> Bool {
        let running = work.filter { !$0.isFinished }
        guard !state.isTurnRunning, !speech.isActive, waiting.isEmpty, !running.isEmpty,
              lastTurnStartedWork || services.now().timeIntervalSince(lastBusy) >= Self.quietSeconds else { return false }
        Task { await background.cancelAll() }
        send(.flash(StatusFlash(
            running.count == 1 ? "Stopped: \(Self.shortened(running[0].what))" : "Stopped \(running.count) background tasks",
            seconds: 2
        )))
        return true
    }

    /// What to show for a "stop" that leaves earlier background work alone.
    func stoppedFlash() -> StatusFlash {
        let running = work.filter { !$0.isFinished && (!state.isTurnRunning || workBeforeTurn.contains($0.id)) }
        guard !running.isEmpty else { return StatusFlash("Stopped", seconds: 1) }
        let rest = running.count == 1 ? Self.shortened(running[0].what) : "\(running.count) background tasks"
        let stopped = state.isTurnRunning || speech.isActive || !waiting.isEmpty
        return StatusFlash((stopped ? "Stopped. " : "") + "Still running: \(rest)", seconds: 2)
    }

    /// Someone who says "stop" just after ctrl went quiet was still talking about that, unless all it had done was start
    /// the work.
    static let quietSeconds = 3.0

    private static func shortened(_ text: String) -> String { text.count > 60 ? text.prefix(59) + "…" : text }
}

extension WatchInfo {
    init(_ job: BackgroundWork.Job) {
        self.init(
            id: job.id,
            label: job.tool == "run_command" ? job.what : "\(job.tool) \(job.what)",
            status: job.isFinished ? .finished : .running(since: job.started),
            nextStep: nil
        )
    }
}
