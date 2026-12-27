import Foundation

/// Tells from small brightness pictures of a view when an app has shown what a click did and finished drawing it.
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
    /// Seconds after which an app that shows nothing isn't waited for any longer.
    public static let longest = 5.0
    /// Seconds a change has to last. A text cursor blinks faster.
    static let lasting = 0.7
    static let threshold = 3

    /// The view differs from before the click.
    public var hasChanged: Bool { differentSince != nil }
    private let before: Look
    private var last: Look?
    private var differentSince: Double?

    public init(before: Look) {
        self.before = before
    }

    /// Takes in how the view looks now and says whether the waiting is over.
    public mutating func isOver(_ now: Look, after seconds: Double) -> Bool {
        let isStill = last.map { !Self.differ($0, now) } ?? false
        last = now
        differentSince = Self.differ(before, now) ? differentSince ?? seconds : nil
        return seconds >= Self.longest || (isStill && differentSince.map { seconds - $0 >= Self.lasting } ?? false)
    }

    static func differ(_ a: Look, _ b: Look) -> Bool {
        a.area != b.area || a.cells.count != b.cells.count || zip(a.cells, b.cells).contains { abs(Int($0) - Int($1)) > threshold }
    }

    /// Looks again and again until the app has reacted. A look that fails doesn't end the wait. Throws only when the task is cancelled.
    public static func wait(
        from before: Look?, longest: Double = Self.longest, isolation: isolated (any Actor)? = #isolation, look: () async -> Look?
    ) async throws -> Outcome {
        guard let before else {
            try await Task.sleep(for: .seconds(min(1, longest)))
            return .unknown
        }
        var reaction = ScreenReaction(before: before)
        let start = ContinuousClock.now
        while true {
            try await Task.sleep(for: .seconds(0.1))
            let now = await look()
            let seconds = (ContinuousClock.now - start) / .seconds(1)
            if let now, reaction.isOver(now, after: seconds) || seconds >= longest { return reaction.hasChanged ? .changed : .unchanged }
            if seconds >= longest { return .unknown }
        }
    }
}
