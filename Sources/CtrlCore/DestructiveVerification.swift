import Foundation

public enum DestructiveActionKind: String, Codable, Equatable, Sendable {
    case delete
    case cut
    case overwrite
    case send
}

/// Surrounding desktop/list/selection/dialog state captured immediately before and after a destructive action.
public struct SurroundingStateSnapshot: Equatable, Sendable {
    public var appName: String?
    public var focusedRole: String?
    public var focusedTitle: String?
    public var containerRole: String?
    public var totalRowCount: Int?
    public var selectedRowCount: Int
    public var selectedSampleTitles: [String]
    public var selectedTextLength: Int
    public var windowCount: Int
    public var dialogs: [String]

    public init(
        appName: String? = nil,
        focusedRole: String? = nil,
        focusedTitle: String? = nil,
        containerRole: String? = nil,
        totalRowCount: Int? = nil,
        selectedRowCount: Int = 0,
        selectedSampleTitles: [String] = [],
        selectedTextLength: Int = 0,
        windowCount: Int = 0,
        dialogs: [String] = []
    ) {
        self.appName = appName
        self.focusedRole = focusedRole
        self.focusedTitle = focusedTitle
        self.containerRole = containerRole
        self.totalRowCount = totalRowCount
        self.selectedRowCount = selectedRowCount
        self.selectedSampleTitles = selectedSampleTitles
        self.selectedTextLength = selectedTextLength
        self.windowCount = windowCount
        self.dialogs = dialogs
    }
}

public struct DestructiveVerificationReport: Equatable, Sendable {
    public var kind: DestructiveActionKind
    public var focusedBefore: String?
    public var containerRole: String?
    public var rowsBefore: Int?
    public var rowsAfter: Int?
    public var rowDelta: Int?
    public var selectedBefore: Int
    public var selectedAfter: Int
    public var newDialogs: [String]
    public var allDialogsAfter: [String]
    public var anomaly: String?

    public init(
        kind: DestructiveActionKind,
        focusedBefore: String? = nil,
        containerRole: String? = nil,
        rowsBefore: Int? = nil,
        rowsAfter: Int? = nil,
        rowDelta: Int? = nil,
        selectedBefore: Int = 0,
        selectedAfter: Int = 0,
        newDialogs: [String] = [],
        allDialogsAfter: [String] = [],
        anomaly: String? = nil
    ) {
        self.kind = kind
        self.focusedBefore = focusedBefore
        self.containerRole = containerRole
        self.rowsBefore = rowsBefore
        self.rowsAfter = rowsAfter
        self.rowDelta = rowDelta
        self.selectedBefore = selectedBefore
        self.selectedAfter = selectedAfter
        self.newDialogs = newDialogs
        self.allDialogsAfter = allDialogsAfter
        self.anomaly = anomaly
    }
}

/// Deterministic pre-flight scope guard and post-action surrounding-state verifier for destructive actions.
/// Prevents bulk-selection accidents (e.g. `Edit > Delete` sweeping an entire multi-selected Notes list)
/// and surfaces exact list-count deltas and confirmation dialogs in tool results.
public enum DestructiveActionGuard {
    public static func classifyMenuPath(_ rawPath: String) -> DestructiveActionKind? {
        let leaf = rawPath
            .components(separatedBy: ">")
            .last?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? rawPath.lowercased()
        let full = rawPath.lowercased()
        if leaf == "cut" { return .cut }
        if leaf == "send" || leaf.hasPrefix("send ") || leaf == "send now" { return .send }
        if leaf.contains("delete") || leaf.contains("trash") || leaf.contains("remove") ||
            leaf.contains("erase") || leaf.contains("empty") || leaf.contains("discard") ||
            leaf.contains("clear all") || leaf.contains("reset") || full.contains("move to trash") {
            return .delete
        }
        if leaf.contains("replace") || leaf.contains("overwrite") {
            return .overwrite
        }
        return nil
    }

    public static func classifyKeyChord(_ rawCombo: String) -> DestructiveActionKind? {
        guard let keys = Keys.parseCombo(rawCombo) else { return nil }
        let set = Keys.canonicalChordSet(keys)
        if set == ["cmd", "x"] { return .cut }
        if set == ["cmd", "delete"] || set == ["cmd", "shift", "delete"] ||
            set == ["delete"] || set == ["forwarddelete"] {
            return .delete
        }
        if set == ["cmd", "return"] || set == ["cmd", "shift", "d"] {
            return .send
        }
        return nil
    }

    public static func classifyButton(_ element: AXElementInfo?) -> DestructiveActionKind? {
        guard let el = element else { return nil }
        let text = [el.title, el.label].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.joined(separator: " ")
        guard !text.isEmpty else { return nil }
        let words = Set(text.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        if !words.isDisjoint(with: ["delete", "trash", "remove", "erase", "empty", "discard", "clear"]) {
            return .delete
        }
        if words.contains("send") || text == "send now" || words.contains("post") || words.contains("publish") {
            return .send
        }
        if words.contains("overwrite") || words.contains("replace") {
            return .overwrite
        }
        return nil
    }

    /// Returns `true` only when the user's own request explicitly asks for a bulk/multi-item operation
    /// (e.g. `"delete all notes"`, `"remove those 3 items"`, `"empty trash"`, `"clear everything"`).
    public static func userExplicitlyRequestedBulk(_ userText: String) -> Bool {
        let lower = userText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        let phrases = [
            "all of them", "all notes", "all items", "all files", "all messages", "all emails",
            "all tabs", "every note", "every item", "every file", "everything", "empty trash",
            "empty the trash", "clear all", "delete all", "remove all", "trash all",
            "the selected", "selected items", "selected notes", "selected files",
            "both of them", "multiple ", "bulk ", "all selected",
        ]
        if phrases.contains(where: { lower.contains($0) }) { return true }
        // Explicit plural counts like "delete 5 notes" / "remove 3 files" / "delete those" / "delete these"
        let words = lower.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        if words.contains("these") || words.contains("those") || words.contains("both") || words.contains("all") {
            // Require "all" to appear near a destructive verb or plural noun, not e.g. "at all".
            if words.contains("all") && !lower.contains("at all") {
                return true
            }
            if words.contains("these") || words.contains("those") || words.contains("both") {
                return true
            }
        }
        // Check numeric count >= 2 before a noun (e.g. "delete 3 notes")
        for w in words {
            if let n = Int(w), n >= 2, n <= 10_000 {
                return true
            }
        }
        return false
    }

    /// Pre-flight bulk-selection guard: refuses destructive list/item deletion when >1 rows are selected
    /// unless the user explicitly asked for a bulk operation.
    public static func evaluatePreFlight(
        kind: DestructiveActionKind,
        actionLabel: String,
        before: SurroundingStateSnapshot,
        userText: String
    ) -> String? {
        guard kind == .delete || kind == .cut else { return nil }
        guard before.selectedRowCount > 1 else { return nil }
        guard !userExplicitlyRequestedBulk(userText) else { return nil }

        // Allow deleting/cutting selected text *inside* an active text editor even if a sidebar happens
        // to retain a multi-row selection in the background, EXCEPT when invoking a list-level Menu Delete
        // or Cmd+Delete without selected text!
        let inTextEditorWithTextSelected = (before.focusedRole == "AXTextArea" || before.focusedRole == "AXTextField")
            && before.selectedTextLength > 0
            && !actionLabel.lowercased().hasPrefix("menu_bar")
            && !actionLabel.lowercased().contains("cmd+delete")
        if inTextEditorWithTextSelected {
            return nil
        }

        let totalDesc = before.totalRowCount.map { " of \($0)" } ?? ""
        let container = before.containerRole ?? "list"
        let sample = before.selectedSampleTitles.isEmpty
            ? ""
            : " (including: \(before.selectedSampleTitles.prefix(3).map { "\"\($0)\"" }.joined(separator: ", ")))"
        return "Refused destructive action '\(actionLabel)': \(before.selectedRowCount)\(totalDesc) items are currently selected in \(container)\(sample). Narrow selection to the single intended item first — or confirm with the user if bulk deletion was actually intended."
    }

    /// Compares surrounding state before and after a destructive action, flagging unexpected bulk count drops
    /// and surfacing any newly appeared confirmation alerts/sheets/dialogs.
    public static func evaluatePostAction(
        kind: DestructiveActionKind,
        before: SurroundingStateSnapshot,
        after: SurroundingStateSnapshot,
        userText: String
    ) -> DestructiveVerificationReport {
        let delta: Int? = {
            guard let b = before.totalRowCount, let a = after.totalRowCount else { return nil }
            return a - b
        }()
        let beforeDialogSet = Set(before.dialogs)
        let newDialogs = after.dialogs.filter { !beforeDialogSet.contains($0) }

        var anomaly: String? = nil
        if (kind == .delete || kind == .cut),
           let d = delta, d < -1,
           !userExplicitlyRequestedBulk(userText) {
            let b = before.totalRowCount ?? 0
            let a = after.totalRowCount ?? 0
            anomaly = "ALERT: \(abs(d)) items were removed from \(before.containerRole ?? after.containerRole ?? "list") (count \(b) -> \(a))! Verify surrounding state immediately and press cmd+z (Undo) if unintended."
        }

        return DestructiveVerificationReport(
            kind: kind,
            focusedBefore: before.focusedRole,
            containerRole: before.containerRole ?? after.containerRole,
            rowsBefore: before.totalRowCount,
            rowsAfter: after.totalRowCount,
            rowDelta: delta,
            selectedBefore: before.selectedRowCount,
            selectedAfter: after.selectedRowCount,
            newDialogs: newDialogs,
            allDialogsAfter: after.dialogs,
            anomaly: anomaly
        )
    }
}
