/// A yes or no that is not known yet, for one task to wait for.
@MainActor
final class Verdict {
    private var settled: Bool?
    private var waiting: [CheckedContinuation<Bool, Never>] = []

    var value: Bool {
        get async {
            if let settled { return settled }
            return await withCheckedContinuation { waiting.append($0) }
        }
    }

    func settle(_ value: Bool) {
        guard settled == nil else { return }
        settled = value
        waiting.forEach { $0.resume(returning: value) }
        waiting = []
    }
}
