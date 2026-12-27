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
        allDialogsAfter: [String] = []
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
    }
}

/// Picks out the actions after which the model is shown what was selected, how many rows went, and which dialogs appeared.
/// `Edit > Delete` can take a whole selected list with it, and the screen afterwards looks like success.
public enum DestructiveAction {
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

    /// Row counts are only compared if both come from the same list.
    public static func compare(
        kind: DestructiveActionKind,
        before: SurroundingStateSnapshot,
        after: SurroundingStateSnapshot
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
            allDialogsAfter: after.dialogs
        )
    }
}
