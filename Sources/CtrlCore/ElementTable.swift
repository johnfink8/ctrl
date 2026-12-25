import CryptoKit
import Foundation

/// What we remember about an AX element when listing it, and re-read right before acting.
/// Pure value so staleness checks are unit-tested without Accessibility permissions.
public struct ElementSnapshot: Equatable, Sendable {
    public var role: String
    /// Title, description, placeholder, and identifier (not value, so typing doesn't make a field stale).
    public var name: String
    /// Frame in Quartz global points: `[x, y, w, h]`.
    public var frame: [Double]
    public var enabled: Bool
    public var pid: Int32

    public init(role: String, name: String, frame: [Double], enabled: Bool, pid: Int32) {
        self.role = role
        self.name = name
        self.frame = frame
        self.enabled = enabled
        self.pid = pid
    }

    public var center: (x: Double, y: Double)? {
        guard frame.count == 4 else { return nil }
        return (frame[0] + frame[2] / 2, frame[1] + frame[3] / 2)
    }
}

public enum ElementCheck {
    /// Why the control must not be used, or nil. One that has only moved is still the same control. One with a new
    /// label is too, but pressing it may now do something else.
    public static func refusal(_ then: ElementSnapshot, _ now: ElementSnapshot?, pressing: Bool) -> String? {
        guard let now else { return "it is gone" }
        if now.pid != then.pid { return "it belongs to another process now" }
        if now.role != then.role { return "it is now a \(now.role), not a \(then.role)" }
        if pressing, now.name != then.name { return "its label has changed" }
        return nil
    }
}

/// One listed element: prompt info, actionability, staleness snapshot, and OS handle (`Ref`).
public struct ElementEntry<Ref> {
    public var info: AXElementInfo
    public var actionable: Bool
    public var snapshot: ElementSnapshot
    public var ref: Ref

    public init(info: AXElementInfo, actionable: Bool, snapshot: ElementSnapshot, ref: Ref) {
        self.info = info
        self.actionable = actionable
        self.snapshot = snapshot
        self.ref = ref
    }
}

extension ElementEntry: Sendable where Ref: Sendable {}

public enum ElementOrdering {
    /// Default hot-path row cap (keeps prompt tables ~400–600 tokens instead of ~3,600 tokens).
    /// Larger listings remain available on demand via `get_ax_elements`.
    public static let defaultLimit = 50

    /// Transient containers (`menu`, `popover`, `sheet`, `dialog`) come first,
    /// then enabled actionable controls, disabled actionable controls, then passive text/images,
    /// each group in top-to-bottom reading order (8 px row bucketing). Numbered `#1..#N`.
    public static func numbered<Ref>(_ items: [ElementEntry<Ref>], limit: Int = defaultLimit) -> ([ElementEntry<Ref>], Bool) {
        func group(_ e: ElementEntry<Ref>) -> Int {
            (e.info.layer == nil ? 3 : 0) + (e.actionable ? (e.snapshot.enabled ? 0 : 1) : 2)
        }
        let sorted = items.enumerated().sorted { a, b in
            let ka = (group(a.element), a.element.info.y / 8, a.element.info.x, a.offset)
            let kb = (group(b.element), b.element.info.y / 8, b.element.info.x, b.offset)
            return ka < kb
        }.map(\.element)
        var out = Array(sorted.prefix(max(0, limit)))
        for i in out.indices {
            out[i].info.n = i + 1
            out[i].info.enabled = out[i].snapshot.enabled ? nil : false
        }
        return (out, items.count > out.count)
    }

    public static func sameTable<Ref>(_ a: [ElementEntry<Ref>], _ b: [ElementEntry<Ref>]) -> Bool {
        a.count == b.count && zip(a, b).allSatisfy { $0.info == $1.info }
    }

    /// Deterministic short SHA-256 hex digest over the canonical encoded `AXElementInfo` list.
    /// Used in Zone 3 to emit a 1-line `AX unchanged` delta instead of re-sending identical tables.
    public static func tableHash(of infos: [AXElementInfo]) -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? enc.encode(infos)) ?? Data()
        let digest = SHA256.hash(data: data)
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// Format one element compactly WITHOUT pixel coordinates (coordinates account for >50% of
    /// table tokens and the model acts by `#N` handle).
    public static func formatElementRow(_ el: AXElementInfo) -> String {
        let num = el.n.map { "#\($0)" } ?? "#?"
        let shortRole = el.role.hasPrefix("AX") ? String(el.role.dropFirst(2)) : el.role
        var parts: [String] = ["\(num) \(shortRole)"]
        if let layer = el.layer { parts.append("[\(layer)]") }
        if el.enabled == false { parts.append("[disabled]") }
        if let title = el.title, !title.isEmpty {
            parts.append(quote(title))
        } else if let label = el.label, !label.isEmpty {
            parts.append(quote(label))
        }
        if let label = el.label, !label.isEmpty, let title = el.title, !title.isEmpty, label != title {
            parts.append("label=\(quote(label))")
        }
        if let ph = el.placeholder, !ph.isEmpty { parts.append("ph=\(quote(ph))") }
        if let val = el.value, !val.isEmpty, val != el.title, val != el.label { parts.append("val=\(quote(val))") }
        if let help = el.help, !help.isEmpty, help != el.title, help != el.label { parts.append("help=\(quote(help))") }
        if let anc = el.ancestor, !anc.isEmpty { parts.append("in=\(quote(anc))") }
        if let dlg = el.dialog, !dlg.isEmpty { parts.append("dlg=\(quote(dlg))") }
        return parts.joined(separator: " ")
    }

    /// Compact, coordinate-free prompt table of numbered AX elements.
    public static func formatPromptTable(
        tableID: String,
        appName: String,
        bundleID: String?,
        elements: [AXElementInfo],
        truncated: Bool,
        outOfTime: Bool = false
    ) -> String {
        var lines: [String] = []
        let bundlePart = bundleID.map { " (\($0))" } ?? ""
        let truncPart = outOfTime
            ? " [incomplete: the app is slow to answer and time ran out; get_ax_elements with a filter finds the rest]"
            : truncated ? " [truncated]" : ""
        lines.append("AX \(tableID) \(appName)\(bundlePart) (\(elements.count))\(truncPart):")
        for el in elements {
            lines.append(formatElementRow(el))
        }
        return lines.joined(separator: "\n")
    }

    /// Emits a minimal AX delta when updating within the same app (`AX unchanged`, compact diff,
    /// or full table if >50% of rows changed). Keeps Zone 2 strictly append-only at minimal token cost.
    public static func formatPromptDelta(
        previousTableID: String,
        previousElements: [AXElementInfo],
        newTableID: String,
        appName: String,
        bundleID: String?,
        newElements: [AXElementInfo],
        truncated: Bool,
        outOfTime: Bool = false
    ) -> String {
        let prevRows = previousElements.map(formatElementRow)
        let newRows = newElements.map(formatElementRow)
        if prevRows == newRows {
            // Point the model at `newTableID` so `ax_press` always resolves against fresh window frames
            // even if the window moved while keeping identical element labels/order.
            return "AX unchanged (use \(newTableID))"
        }

        // Compare semantic rows stripped of their leading `#N` handle to detect renumbered/added/removed items,
        // while always emitting the new `#N` handles for changed/added/renumbered rows so the model has exact IDs.
        let prevByN = Dictionary(uniqueKeysWithValues: previousElements.compactMap { el -> (Int, String)? in
            guard let n = el.n else { return nil }
            return (n, formatElementRow(el))
        })
        let newByN = Dictionary(uniqueKeysWithValues: newElements.compactMap { el -> (Int, String)? in
            guard let n = el.n else { return nil }
            return (n, formatElementRow(el))
        })

        var changedOrAdded: [String] = []
        var removedNs: [Int] = []
        for el in newElements {
            guard let n = el.n else { continue }
            let row = formatElementRow(el)
            if prevByN[n] != row {
                changedOrAdded.append("+ \(row)")
            }
        }
        for n in prevByN.keys.sorted() where newByN[n] == nil {
            removedNs.append(n)
        }

        // If more than half the table changed, emit the full compact table so the model has clean context.
        let totalChanges = changedOrAdded.count + removedNs.count
        if newElements.isEmpty || totalChanges * 2 > max(newElements.count, 1) {
            return formatPromptTable(
                tableID: newTableID,
                appName: appName,
                bundleID: bundleID,
                elements: newElements,
                truncated: truncated,
                outOfTime: outOfTime
            )
        }

        var lines: [String] = ["AX diff \(newTableID) (from \(previousTableID), unchanged #N still valid):"]
        lines.append(contentsOf: changedOrAdded)
        if !removedNs.isEmpty {
            lines.append("- removed: \(removedNs.map { "#\($0)" }.joined(separator: ", "))")
        }
        return lines.joined(separator: "\n")
    }

    private static func quote(_ s: String) -> String {
        let singleLine = s.replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\"", with: "'")
        return "\"\(singleLine)\""
    }
}

/// Keeps the last `capacity` numbered AX tables so tool calls against recent `table_id`s resolve cleanly.
public struct ElementTableStore<Ref> {
    public var capacity: Int
    public private(set) var order: [String] = []
    private var tables: [String: [Int: ElementEntry<Ref>]] = [:]
    private var hashes: [String: String] = [:]
    /// The number of the last table.
    public var counter = 0

    public init(capacity: Int = 8) {
        self.capacity = capacity
    }

    public mutating func add(_ entries: [ElementEntry<Ref>]) -> (id: String, hash: String) {
        counter += 1
        let id = "e\(counter)"
        var byN: [Int: ElementEntry<Ref>] = [:]
        for e in entries {
            if let n = e.info.n { byN[n] = e }
        }
        let hash = ElementOrdering.tableHash(of: entries.map(\.info))
        tables[id] = byN
        hashes[id] = hash
        order.append(id)
        while order.count > capacity {
            let evicted = order.removeFirst()
            tables[evicted] = nil
            hashes[evicted] = nil
        }
        return (id, hash)
    }

    public var latestID: String? { order.last }
    public var latestHash: String? { order.last.flatMap { hashes[$0] } }

    public func lookup(table: String, n: Int) -> ElementEntry<Ref>? {
        tables[table]?[n]
    }

    public mutating func removeAll() {
        tables.removeAll()
        hashes.removeAll()
        order.removeAll()
    }
}
