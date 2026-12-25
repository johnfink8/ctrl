import CtrlCore
import CtrlSystem
import Foundation

/// Logs how much of each app's screen table differs between two looks at it, and which actions came in between.
/// Looks with nothing in between show how much an app redraws by itself.
struct ScreenChangeLog {
    private struct Look {
        let rows: [String]
        let limit: Int
        let date: Date
        var actions: [String] = []
    }

    private var looks: [String: Look] = [:]

    mutating func acted(_ tool: String) {
        for app in looks.keys { looks[app]?.actions.append(tool) }
    }

    /// `limit` is how many rows were asked for. Tables cut off at different lengths cannot be compared.
    mutating func look(at ax: CapturedAXContext, limit: Int, date: Date = Date()) {
        let app = ax.bundleID ?? ax.appName
        let rows = ax.elements.map { element in
            var element = element
            element.n = nil
            return ElementOrdering.formatElementRow(element)
        }
        if let last = looks[app], last.limit == limit {
            let change = Self.change(from: last.rows, to: rows)
            let actions = last.actions.isEmpty ? "nothing" : last.actions.joined(separator: ",")
            let seconds = String(format: "%.1f", date.timeIntervalSince(last.date))
            CtrlLogger.shared.info(
                "screen",
                "app=\(app) after=\(actions) seconds=\(seconds) rows=\(last.rows.count)>\(rows.count) gone=\(change.gone) new=\(change.new)"
            )
        }
        looks[app] = Look(rows: rows, limit: limit, date: date)
    }

    /// Rows that disappeared and appeared, wherever they are in the table. An edited row counts as both.
    static func change(from old: [String], to new: [String]) -> (gone: Int, new: Int) {
        var left: [String: Int] = [:]
        for row in old { left[row, default: 0] += 1 }
        var appeared = 0
        for row in new {
            if let count = left[row], count > 0 { left[row] = count - 1 } else { appeared += 1 }
        }
        return (left.values.reduce(0, +), appeared)
    }
}
