import Foundation

/// Tells from small brightness pictures of a view when an app has shown what an action did and finished drawing it.
public struct ScreenReaction: Sendable {
    public struct Look: Equatable, Sendable {
        public var cells: [UInt8]
        /// The part of the screen it shows. A window that was moved looks the same as before.
        public var area: DisplayGeometry

        public init(cells: [UInt8], area: DisplayGeometry) {
            self.cells = cells
            self.area = area
        }
    }

    public enum Outcome: Sendable {
        case changed, unchanged
        /// There was nothing to compare.
        case unknown
    }

    /// Fine enough to see a small button or a digit change.
    public static let columns = 160
    public static let rows = 100
    static let threshold = 3

    /// How long to wait for an action to show.
    public struct Pace: Equatable, Sendable {
        /// Seconds after which an app that shows nothing isn't waited for any longer.
        public var longest: Double
        /// Seconds a change has to last.
        public var lasting: Double

        /// A click or a key can set off anything. What it changes has to last longer than a blink of the text cursor.
        public static let press = Pace(longest: 5, lasting: 0.7)
        /// Typing and scrolling show at once or not at all.
        public static let typing = Pace(longest: 1, lasting: 0.2)
    }

    /// The view differs from before the action.
    public var hasChanged: Bool { differentSince != nil }
    private let before: Look
    private let pace: Pace
    private var last: Look?
    private var differentSince: Double?

    public init(before: Look, pace: Pace = .press) {
        self.before = before
        self.pace = pace
    }

    /// Takes in how the view looks now and says whether the waiting is over.
    public mutating func isOver(_ now: Look, after seconds: Double) -> Bool {
        let isStill = last.map { !Self.differ($0, now) } ?? false
        last = now
        differentSince = Self.differ(before, now) ? differentSince ?? seconds : nil
        return seconds >= pace.longest || (isStill && differentSince.map { seconds - $0 >= pace.lasting } ?? false)
    }

    static func differ(_ a: Look, _ b: Look) -> Bool {
        a.area != b.area || a.cells.count != b.cells.count || zip(a.cells, b.cells).contains { abs(Int($0) - Int($1)) > threshold }
    }

    /// Looks again and again until the app has reacted. A look that fails doesn't end the wait. Throws only when the task is cancelled.
    public static func wait(
        from before: Look?, pace: Pace = .press, isolation: isolated (any Actor)? = #isolation, look: () async -> Look?
    ) async throws -> Outcome {
        guard let before else {
            try await Task.sleep(for: .seconds(min(1, pace.longest)))
            return .unknown
        }
        var reaction = ScreenReaction(before: before, pace: pace)
        let start = ContinuousClock.now
        while true {
            try await Task.sleep(for: .seconds(0.1))
            let now = await look()
            let seconds = (ContinuousClock.now - start) / .seconds(1)
            if let now, reaction.isOver(now, after: seconds) { return reaction.hasChanged ? .changed : .unchanged }
            if seconds >= pace.longest { return .unknown }
        }
    }
}
