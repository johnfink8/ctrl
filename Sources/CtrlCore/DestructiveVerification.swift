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
    /// Finding #3: Stable container identity (`app|window|role|identifierOrFrame`) so `row_delta`
    /// is ONLY computed when before and after snapshots come from the exact same list/outline/table.
    public var containerID: String?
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
        containerID: String? = nil,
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
        self.containerID = containerID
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
    public var sameContainer: Bool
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
        sameContainer: Bool = true,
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
        self.sameContainer = sameContainer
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

/// Parsed bulk intent from a user request (Finding #2 & #9).
public enum BulkIntent: Equatable, Sendable {
    /// No bulk deletion requested (single item).
    case single
    /// Explicit "all" / "everything" / "empty trash" / plural group ("my old drafts", "selected items").
    case unboundedBulk
    /// Explicit numeric/word count attached to a plural item (e.g. "delete 3 notes", "last three files").
    case explicitCount(Int)
}

/// Deterministic pre-flight scope guard and post-action surrounding-state verifier for destructive actions.
/// Prevents bulk-selection accidents (e.g. `Edit > Delete` sweeping an entire multi-selected Notes list)
/// and surfaces exact same-list count deltas and confirmation dialogs in tool results.
public enum DestructiveActionGuard {
    private static let benignActionPhrases: [String] = [
        "clear search", "clear filter", "remove filter", "reset zoom", "remove link",
        "clear field", "clear input", "clear recent", "clear menu", "reset layout",
        "reset view", "remove formatting", "clear formatting",
    ]

    /// Finding #3: Only actual clickable button/menu roles are classified as destructive buttons —
    /// NEVER sidebar rows (`AXRow`, `AXCell`, `AXOutlineRow`, `AXStaticText`) like Mail's "Trash" folder!
    private static let buttonRoles: Set<String> = [
        "AXButton", "AXMenuItem", "AXMenuButton", "AXPopUpButton", "AXToolbarButton",
    ]

    public static func classifyMenuPath(_ rawPath: String) -> DestructiveActionKind? {
        let leaf = rawPath
            .components(separatedBy: ">")
            .last?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? rawPath.lowercased()
        let full = rawPath.lowercased()
        if benignActionPhrases.contains(where: { leaf.contains($0) || full.contains($0) }) {
            return nil
        }
        if leaf == "cut" { return .cut }
        if leaf == "send" || leaf.hasPrefix("send ") || leaf == "send now" { return .send }
        if leaf.contains("delete") || leaf.contains("trash") || leaf.contains("remove") ||
            leaf.contains("erase") || leaf.contains("empty") || leaf.contains("discard") ||
            leaf.contains("clear all") || full.contains("move to trash") {
            return .delete
        }
        if leaf.contains("replace") || leaf.contains("overwrite") {
            return .overwrite
        }
        return nil
    }

    /// Finding #4: Treat any key chord containing `delete` or `forwarddelete` (including Finder's
    /// irreversible `cmd+option+delete`) as `.delete`, exempting only word-delete text-editing chords
    /// (`option+delete`, `option+forwarddelete`).
    public static func classifyKeyChord(_ rawCombo: String) -> DestructiveActionKind? {
        guard let keys = Keys.parseCombo(rawCombo) else { return nil }
        let set = Keys.canonicalChordSet(keys)
        if set == ["cmd", "x"] { return .cut }
        if set == ["option", "delete"] || set == ["option", "forwarddelete"] {
            return nil
        }
        if set.contains("delete") || set.contains("forwarddelete") {
            return .delete
        }
        if set == ["cmd", "return"] || set == ["cmd", "shift", "d"] {
            return .send
        }
        return nil
    }

    public static func classifyButton(_ element: AXElementInfo?) -> DestructiveActionKind? {
        guard let el = element else { return nil }
        // Finding #3: Never classify sidebar/table rows (e.g. Mail's "Trash" folder row) as a delete button!
        guard buttonRoles.contains(el.role) else { return nil }
        let text = [el.title, el.label].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.joined(separator: " ")
        guard !text.isEmpty else { return nil }
        if benignActionPhrases.contains(where: { text.contains($0) }) {
            return nil
        }
        let words = Set(text.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        if !words.isDisjoint(with: ["delete", "trash", "remove", "erase", "empty", "discard"]) {
            return .delete
        }
        if words.contains("clear") && (words.contains("all") || words.contains("history") || words.contains("cache") || words.contains("data")) {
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

    private static let pluralItemNouns: Set<String> = [
        "notes", "items", "files", "messages", "emails", "mails", "tabs", "drafts",
        "rows", "entries", "folders", "photos", "images", "documents", "docs",
        "lines", "paragraphs", "reminders", "events", "tasks", "bookmarks", "chats",
        "conversations", "threads", "contacts", "recordings", "downloads", "windows",
    ]

    private static let numberWords: [String: Int] = [
        "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8,
        "nine": 9, "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14,
        "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19,
        "twenty": 20, "both": 2, "couple": 2,
    ]

    /// Finding #2 & #9: Parses genuine bulk deletion intent without falsely matching dates (`"December 23"`,
    /// `"2024 taxes"`), hyphenated nouns (`"all-hands"`), trailing filler (`"that's all"`), or singular
    /// references (`"the selected note"`).
    public static func parseBulkIntent(_ userText: String) -> BulkIntent {
        let lower = userText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return .single }

        // 1. Explicit unbounded bulk phrases
        let unboundedPhrases = [
            "all of them", "everything", "empty trash", "empty the trash",
            "clear all", "delete all", "remove all", "trash all", "all selected",
            "selected items", "selected notes", "selected files", "selected messages",
            "selected emails", "selected rows", "all my ", "every single ",
        ]
        if unboundedPhrases.contains(where: { lower.contains($0) }) {
            return .unboundedBulk
        }

        // Tokenize preserving hyphenated words (`all-hands` stays one token so `"all"` inside it never matches!)
        let rawTokens = lower.components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-")).inverted)
            .filter { !$0.isEmpty }

        // 2. Check explicit count attached directly (within 2 words) to a plural item noun
        //    e.g. `"delete 3 notes"`, `"delete the last three notes"`, `"delete all 59 notes"`, `"both notes"`
        for i in 0..<rawTokens.count {
            let tok = rawTokens[i]
            let parsedNum: Int? = {
                if let n = Int(tok), n >= 2, n <= 999 {
                    // Reject calendar years (1900..2099) or month+day dates (`december 23`, `jan 5`)!
                    if i > 0, Self.monthNames.contains(rawTokens[i - 1]) { return nil }
                    return n
                }
                return numberWords[tok]
            }()
            if let count = parsedNum {
                let lookaheadEnd = min(rawTokens.count, i + 3)
                for j in (i + 1)..<lookaheadEnd {
                    if pluralItemNouns.contains(rawTokens[j]) {
                        return .explicitCount(count)
                    }
                }
            }
        }

        // 3. Check `"all" / "every" / "these" / "those" / "old" / "multiple" / "several" / "my"` directly paired with a plural item noun!
        let bulkDeterminers: Set<String> = ["all", "every", "these", "those", "multiple", "several", "many", "both"]
        for i in 0..<rawTokens.count {
            let tok = rawTokens[i]
            if bulkDeterminers.contains(tok) {
                let lookaheadEnd = min(rawTokens.count, i + 3)
                for j in (i + 1)..<lookaheadEnd {
                    if pluralItemNouns.contains(rawTokens[j]) {
                        return tok == "both" ? .explicitCount(2) : .unboundedBulk
                    }
                }
            }
            // `"delete my old drafts"`, `"remove old notes"` (plural noun following a destructive verb)
            if pluralItemNouns.contains(tok) {
                let prevSlice = rawTokens[max(0, i - 3)..<i]
                let hasPluralCue = prevSlice.contains { ["my", "old", "unused", "duplicate", "extra", "remaining", "other", "selected", "few"].contains($0) }
                if hasPluralCue {
                    return .unboundedBulk
                }
            }
        }

        return .single
    }

    private static let monthNames: Set<String> = [
        "jan", "january", "feb", "february", "mar", "march", "apr", "april", "may",
        "jun", "june", "jul", "july", "aug", "august", "sep", "sept", "september",
        "oct", "october", "nov", "november", "dec", "december",
    ]

    public static func userExplicitlyRequestedBulk(_ userText: String) -> Bool {
        parseBulkIntent(userText) != .single
    }

    /// Finding #9: Recognizes plain user confirmation (`"yes"`, `"yes, go ahead"`, `"confirm"`, `"do it"`)
    /// after a bulk-delete refusal in the previous turn.
    public static func userConfirmedRefusedBulkDelete(_ rawText: String) -> Bool {
        let lower = rawText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        let rejectPhrases = ["no", "don't", "do not", "cancel", "stop", "never mind", "nevermind", "abort", "wait"]
        let words = Set(lower.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        if rejectPhrases.contains(where: { $0.contains(" ") ? lower.contains($0) : words.contains($0) }) {
            return false
        }
        let confirmPhrases = ["go ahead", "do it", "delete them", "delete all", "yes please", "confirmed", "proceed"]
        if confirmPhrases.contains(where: { lower.contains($0) }) { return true }
        let confirmWords: Set<String> = ["yes", "yeah", "yep", "yup", "sure", "confirm", "ok", "okay", "proceed"]
        return !words.isDisjoint(with: confirmWords)
    }

    /// Pre-flight bulk-selection guard: refuses destructive list/item deletion when >1 rows are selected
    /// unless explicitly authorized (and checks requested count vs. actual selected count — Finding #2 & #9).
    public static func evaluatePreFlight(
        kind: DestructiveActionKind,
        actionLabel: String,
        before: SurroundingStateSnapshot,
        userText: String,
        confirmedBulkApproval: Bool = false
    ) -> String? {
        guard kind == .delete || kind == .cut else { return nil }
        guard before.selectedRowCount > 1 else { return nil }

        if confirmedBulkApproval {
            return nil
        }

        let intent = parseBulkIntent(userText)
        switch intent {
        case .unboundedBulk:
            return nil
        case .explicitCount(let requested):
            if requested == before.selectedRowCount {
                return nil
            }
            // Mismatch (e.g. asked to delete 3 notes, but 59 notes are selected!) — refuse loudly!
            let totalDesc = before.totalRowCount.map { " of \($0)" } ?? ""
            let container = before.containerRole ?? "list"
            return "Refused destructive action '\(actionLabel)': you asked for \(requested) items, but \(before.selectedRowCount)\(totalDesc) items are selected in \(container). Adjust the selection to match before deleting."
        case .single:
            break
        }

        // Allow deleting/cutting selected text *inside* an active text editor even if a sidebar happens
        // to retain a multi-row selection in the background, EXCEPT for list-level Menu Delete or
        // Finder/list shortcuts (`cmd+delete`, `cmd+option+delete`)!
        let lowerLabel = actionLabel.lowercased()
        let isIrreversibleOrListChord = lowerLabel.hasPrefix("menu_bar")
            || lowerLabel.contains("cmd+delete")
            || lowerLabel.contains("cmd+option+delete")
            || lowerLabel.contains("cmd+backspace")
        let inTextEditorWithTextSelected = (before.focusedRole == "AXTextArea" || before.focusedRole == "AXTextField")
            && before.selectedTextLength > 0
            && !isIrreversibleOrListChord
        if inTextEditorWithTextSelected {
            return nil
        }

        let totalDesc = before.totalRowCount.map { " of \($0)" } ?? ""
        let container = before.containerRole ?? "list"
        let sample = before.selectedSampleTitles.isEmpty
            ? ""
            : " (including: \(before.selectedSampleTitles.prefix(3).map { "\"\($0)\"" }.joined(separator: ", ")))"
        return "Refused destructive action '\(actionLabel)': \(before.selectedRowCount)\(totalDesc) items are currently selected in \(container)\(sample). Narrow selection to the single intended item first — or ask the user to confirm bulk deletion."
    }

    /// Compares surrounding state before and after a destructive action (Finding #2 & #3).
    /// ONLY compares row counts when both snapshots come from the exact same container (`containerID`),
    /// and ALWAYS checks unexpected multi-item removal against the user's parsed `BulkIntent`.
    public static func evaluatePostAction(
        kind: DestructiveActionKind,
        before: SurroundingStateSnapshot,
        after: SurroundingStateSnapshot,
        userText: String,
        confirmedBulkApproval: Bool = false
    ) -> DestructiveVerificationReport {
        // Finding #3: Never compare row counts across two different lists (e.g. note list vs folder sidebar)!
        let sameContainer: Bool = {
            if let bID = before.containerID, let aID = after.containerID {
                return bID == aID
            }
            if before.containerID == nil && after.containerID == nil {
                return before.appName == after.appName && before.containerRole == after.containerRole
            }
            return false
        }()

        let delta: Int? = {
            guard sameContainer, let b = before.totalRowCount, let a = after.totalRowCount else { return nil }
            return a - b
        }()
        let beforeDialogSet = Set(before.dialogs)
        let newDialogs = after.dialogs.filter { !beforeDialogSet.contains($0) }

        var anomaly: String? = nil
        if (kind == .delete || kind == .cut), let d = delta, d < -1, !confirmedBulkApproval {
            let removed = abs(d)
            let intent = parseBulkIntent(userText)
            let unexpected: Bool = {
                switch intent {
                case .unboundedBulk: return false
                case .explicitCount(let requested): return removed > requested
                case .single: return true
                }
            }()
            if unexpected {
                let b = before.totalRowCount ?? 0
                let a = after.totalRowCount ?? 0
                anomaly = "ALERT: \(removed) items disappeared from \(before.containerRole ?? after.containerRole ?? "list") (count \(b) -> \(a))! Verify surrounding state first, and press cmd+z (Undo) if unintended."
            }
        }

        return DestructiveVerificationReport(
            kind: kind,
            focusedBefore: before.focusedRole,
            containerRole: before.containerRole ?? after.containerRole,
            sameContainer: sameContainer,
            rowsBefore: before.totalRowCount,
            rowsAfter: sameContainer ? after.totalRowCount : nil,
            rowDelta: delta,
            selectedBefore: before.selectedRowCount,
            selectedAfter: after.selectedRowCount,
            newDialogs: newDialogs,
            allDialogsAfter: after.dialogs,
            anomaly: anomaly
        )
    }
}
