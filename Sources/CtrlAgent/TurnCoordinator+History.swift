import CtrlCore
import Foundation

extension TurnCoordinator {
    /// - Parameter request: The request that is asking, which must not find itself.
    func searchHistory(_ arguments: ToolArguments, before request: Int64) throws -> DispatchOutcome {
        func text(_ name: String) throws -> String {
            (try arguments.optionalString(name) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let ref = try text("read")
        if !ref.isEmpty {
            guard let part = try store.reread(from: ref, characters: TextPart.size) else {
                let detail = "There is nothing under '\(ref)'. Pass the id of a result."
                return DispatchOutcome(ok: false, detail: detail, json: encodeToolJSON([
                    "ok": .bool(false), "error": .string("not_found"), "detail": .string(detail),
                ]))
            }
            var out: [String: JSONValue] = ["ok": .bool(true), "messages": .array(part.messages.map(Self.describe))]
            if let earlier = part.earlier { out["before_this"] = .string("read=\(earlier)") }
            if let later = part.later { out["after_this"] = .string("read=\(later)") }
            return DispatchOutcome(ok: true, detail: "Read \(part.messages.count) messages from \(ref)", json: encodeToolJSON(out))
        }

        let start = try Self.moment(try text("from"), endOfDay: false)
        let end = try Self.moment(try text("to"), endOfDay: true)
        let limit = min(max(1, try arguments.optionalInt("limit") ?? 8), 50)
        let query = try text("query")
        let found = query.isEmpty
            ? try store.browse(from: start ?? 0, to: end ?? .infinity, before: request, limit: limit)
            : try store.recall(query, from: start ?? 0, to: end ?? .infinity, before: request, limit: limit)

        // The first result always fits, however long it is.
        var left = 2 * TextPart.size
        let shown = found.prefix { result in
            defer { left -= result.text.count }
            return left == 2 * TextPart.size || left >= result.text.count
        }
        var out: [String: JSONValue] = ["ok": .bool(true), "results": .array(shown.map(Self.describe))]
        if shown.count < found.count { out["left_out"] = .string("\(found.count - shown.count) more. Narrow it down with from and to, or a lower limit.") }
        if found.isEmpty {
            out["note"] = .string("Nothing found. This searches only what you and the user said and did, not what is in apps.")
        }
        return DispatchOutcome(ok: true, detail: "Found \(shown.count) things in the history", json: encodeToolJSON(out))
    }

    private static func describe(_ result: Recollection) -> JSONValue {
        let from = ThreadSession.minute(result.since)
        let to = ThreadSession.minute(result.at)
        return .object([
            "id": .string(result.ref), "time": .string(from == to ? from : "\(from) to \(to)"),
            "who": .string(result.who), "text": .string(result.text),
        ])
    }

    private static func moment(_ text: String, endOfDay: Bool) throws -> Double? {
        guard !text.isEmpty else { return nil }
        let reader = DateFormatter()
        reader.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd"] {
            reader.dateFormat = format
            guard let date = reader.date(from: text) else { continue }
            guard format == "yyyy-MM-dd", endOfDay else { return date.timeIntervalSince1970 }
            return Calendar.current.date(byAdding: .day, value: 1, to: date).map { $0.timeIntervalSince1970 - 0.001 }
        }
        throw ToolArgError.invalidType(field: endOfDay ? "to" : "from", expected: "a date like 2026-12-24 or 2026-12-24 15:00", got: .string(text))
    }
}
