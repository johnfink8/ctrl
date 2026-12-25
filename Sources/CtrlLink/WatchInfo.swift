import Foundation

/// Something the core is keeping an eye on for the user, or running for them in the background.
public struct WatchInfo: Codable, Equatable, Sendable {
    public enum Status: Codable, Equatable, Sendable {
        case timer(due: Date)
        /// `what` completes "waiting for", such as "Claude to go quiet". The core gives up at `until`, if there is one.
        case waiting(what: String, until: Date?)
        /// It happened, and the core will act on it once it is free and nobody is talking.
        case happened
        /// Work in progress, whose result goes to the agent.
        case running(since: Date)
        /// Work that is done, whose result the agent will get once it is free and nobody is talking.
        case finished
    }

    public var id: String
    public var label: String
    public var status: Status
    /// What the core will do then, or nil if it will only say that it happened.
    public var nextStep: String?

    public init(id: String, label: String, status: Status, nextStep: String?) {
        self.id = id
        self.label = label
        self.status = status
        self.nextStep = nextStep
    }

    /// Whether it is work ctrl started, not something it waits for.
    public var isWork: Bool {
        switch status {
        case .running, .finished: true
        case .timer, .waiting, .happened: false
        }
    }

    /// One line on where it stands, in this machine's time and language settings.
    public func detail(now: Date = Date()) -> String {
        func clock(_ date: Date) -> String {
            let sameDay = Calendar.current.isDate(date, inSameDayAs: now)
            return date.formatted(date: sameDay ? .omitted : .abbreviated, time: .shortened)
        }
        return switch status {
        case .timer(let due): "Goes off at \(clock(due))"
        case .waiting(let what, let until): "Waiting for \(what)" + (until.map { ", until \(clock($0))" } ?? "")
        case .happened: "It happened. ctrl will follow up in a moment."
        case .running(let since): "Running for \(Self.length(from: since, to: now))"
        case .finished: "Finished. ctrl will follow up in a moment."
        }
    }

    private static func length(from start: Date, to end: Date) -> String {
        Duration.seconds(max(0, Int(end.timeIntervalSince(start))))
            .formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
    }
}
