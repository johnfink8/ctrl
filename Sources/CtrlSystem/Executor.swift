import AppKit
import ApplicationServices
import CtrlCore
import Foundation

/// Structured outcome returned by every direct `DesktopExecutor` action.
public struct ToolExecutionResult: Equatable, Sendable {
    public var ok: Bool
    /// Machine-readable error code when `!ok` (e.g. `"stale_target"`, `"refused_chord"`, `"open_not_found"`).
    public var errorCode: String?
    /// Human/model-readable detail string.
    public var detail: String
    /// Mechanism used (`"ax-press"`, `"ax-set-value"`, `"hid-events"`, `"nsworkspace"`, `"dry-run"`, etc.).
    public var via: String
    /// Structured metadata for tool output / tracing.
    public var data: [String: String]
    /// Planned OS events (populated even in dry-run for verification).
    public var planned: [OSEvent]

    public init(
        ok: Bool,
        errorCode: String? = nil,
        detail: String,
        via: String,
        data: [String: String] = [:],
        planned: [OSEvent] = []
    ) {
        self.ok = ok
        self.errorCode = errorCode
        self.detail = detail
        self.via = via
        self.data = data
        self.planned = planned
    }
}

/// Direct, typed macOS action executor. Replaces the old line-DSL executor with strongly-typed
/// methods that verify AX element freshness before acting and track held keys for safe release.
public final class DesktopExecutor: @unchecked Sendable {
    public let dryRun: Bool
    public let poster: EventPoster
    public private(set) var held = HeldState()
    private let lock = NSLock()
    private var _cancelled = false
    private let injected = InjectedInput.shared

    public init(dryRun: Bool = false, poster: EventPoster? = nil) {
        self.dryRun = dryRun
        self.poster = poster ?? (dryRun ? RecordingPoster() : CGEventPoster())
    }

    /// Signals any in-flight multi-step action (e.g. `axSetValue` typing/submitting or repeated `keyChord`)
    /// to abort immediately before its next OS event (especially before pressing Return).
    public func cancelActiveActions() {
        lock.lock()
        _cancelled = true
        lock.unlock()
    }

    public func resetCancellation() {
        lock.lock()
        _cancelled = false
        lock.unlock()
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _cancelled
    }

    /// Brings `targetPID` to front if needed and verifies `point` is not covered by another app's window
    /// before posting system-wide HID clicks, Cmd+A/Delete, or typing.
    private func ensureWindowUnobstructed(at point: (x: Double, y: Double), targetPID: pid_t) -> ToolExecutionResult? {
        if isCancelled {
            return ToolExecutionResult(ok: false, errorCode: "cancelled", detail: "Cancelled by user before acting", via: "cancelled")
        }
        guard !dryRun else { return nil }
        if Apps.frontmost?.processIdentifier != targetPID {
            if let app = NSRunningApplication(processIdentifier: targetPID) {
                app.activate(options: [])
                for _ in 0..<10 {
                    if isCancelled {
                        return ToolExecutionResult(ok: false, errorCode: "cancelled", detail: "Cancelled by user before acting", via: "cancelled")
                    }
                    if Apps.frontmost?.processIdentifier == targetPID { break }
                    usleep(15_000)
                }
            }
        }
        let stack = Apps.windowStack(targetPID: targetPID)
        let ptr = Displays.pointer
        let clickEvs = EventPlanner.clickGlobal(x: point.x, y: point.y)
        if let off = CaptureGeometry.offTarget(clickEvs, stack: stack, pointer: (Double(ptr.x), Double(ptr.y))) {
            let blocker = off.blocker?.owner ?? "another window"
            return ToolExecutionResult(
                ok: false,
                errorCode: "click_occluded",
                detail: "Refused HID action: target window (pid \(targetPID)) is covered by \(blocker).",
                via: "window-stack-guard"
            )
        }
        return nil
    }

    // MARK: - AX Actions

    /// The refusal for a control that is no longer what the agent was shown, or nil.
    public func stale(_ entry: ElementEntry<AXNode>, pressing: Bool = false) -> ToolExecutionResult? {
        var now = AXSearch.snapshot(entry.ref)
        if now == nil {
            // A busy app does not answer in time, which looks the same as a control that is gone.
            usleep(300_000)
            now = AXSearch.snapshot(entry.ref)
        }
        guard let reason = ElementCheck.refusal(entry.snapshot, now, pressing: pressing) else { return nil }
        var data: [String: String] = [:]
        if let app = NSRunningApplication(processIdentifier: entry.snapshot.pid)?.localizedName { data["app"] = app }
        return ToolExecutionResult(
            ok: false,
            errorCode: "stale_target",
            detail: "Did not use #\(entry.info.n ?? 0) '\(entry.info.displayName)': \(reason).",
            via: "none",
            data: data
        )
    }

    /// Press a previously listed AX element if it is still what it was.
    public func axPress(entry: ElementEntry<AXNode>) -> ToolExecutionResult {
        if let stale = stale(entry, pressing: true) { return stale }
        if dryRun {
            return ToolExecutionResult(
                ok: true,
                detail: "Dry-run: would ax_press #\(entry.info.n ?? 0) \(entry.info.role) '\(entry.info.displayName)'",
                via: "dry-run",
                data: entry.ref.summary
            )
        }
        injected.begin()
        defer { injected.end() }

        let actions = entry.ref.actions
        // If pressing an off-screen web/scroll element found by filtered AX search (either outside all
        // displays or clipped to <=1px by Chromium), scroll it into view first.
        let clippedZero = entry.snapshot.frame.count == 4 && (entry.snapshot.frame[2] <= 1 || entry.snapshot.frame[3] <= 1)
        let offDisplay = entry.snapshot.center.map { Displays.containing(CGPoint(x: $0.x, y: $0.y)) == nil } ?? true
        if actions.contains("AXScrollToVisible"), (clippedZero || offDisplay) {
            _ = entry.ref.perform("AXScrollToVisible")
            usleep(40_000)
        }

        let supportsAXPress = actions.contains(kAXPressAction)
        if supportsAXPress {
            let err = entry.ref.performWithError(kAXPressAction)
            switch err {
            case .success:
                return ToolExecutionResult(
                    ok: true,
                    detail: "Pressed #\(entry.info.n ?? 0) '\(entry.info.displayName)'",
                    via: "ax-press",
                    data: entry.ref.summary
                )
            case .cannotComplete:
                // macOS frequently returns kAXErrorCannotComplete when a button press legitimately
                // opens a modal sheet/dialog or navigates away. NEVER fall through to a second
                // coordinate click (which would double-press the button or click the new dialog).
                let since = ElementCheck.refusal(entry.snapshot, AXSearch.snapshot(entry.ref), pressing: true)
                return ToolExecutionResult(
                    ok: true,
                    detail: since != nil
                        ? "Pressed #\(entry.info.n ?? 0) '\(entry.info.displayName)' (since then, \(since!))"
                        : "Pressed #\(entry.info.n ?? 0) '\(entry.info.displayName)' (macOS reported cannotComplete; did not double-click)",
                    via: "ax-press-unconfirmed",
                    data: entry.ref.summary
                )
            case .actionUnsupported, .attributeUnsupported:
                // Fall through to single coordinate click below only when AXPress is genuinely unsupported.
                break
            default:
                return ToolExecutionResult(
                    ok: false,
                    errorCode: "ax_press_failed",
                    detail: "AXPress failed on #\(entry.info.n ?? 0) with AXError(\(err.rawValue)); did not click fallback",
                    via: "none"
                )
            }
        }

        // Single coordinate-click fallback ONLY when the element does not support AXPress.
        if let center = AXSearch.snapshot(entry.ref)?.center ?? entry.snapshot.center {
            if let blocked = ensureWindowUnobstructed(at: center, targetPID: entry.snapshot.pid) {
                return blocked
            }
            let events = EventPlanner.clickGlobal(x: center.x, y: center.y)
            do {
                try postAll(events, to: .system)
                return ToolExecutionResult(
                    ok: true,
                    detail: "Clicked center of #\(entry.info.n ?? 0) '\(entry.info.displayName)' (AXPress unsupported)",
                    via: "hid-events",
                    data: entry.ref.summary,
                    planned: events
                )
            } catch {
                return ToolExecutionResult(ok: false, errorCode: "post_failed", detail: "\(error)", via: "hid-events", planned: events)
            }
        }
        return ToolExecutionResult(ok: false, errorCode: "ax_press_failed", detail: "AXPress unsupported and element has no center", via: "none")
    }

    /// Set text in an AX text field (verifying freshness first), optionally submitting with Return.
    /// - `mode`: `"replace"` (default) replaces existing text (clearing first only when non-empty/unreadable
    ///   and verifying exact value); `"append"` moves the caret to the end so text is never spliced mid-sentence.
    public func axSetValue(entry: ElementEntry<AXNode>, text: String, submit: Bool = false, mode: String = "replace") -> ToolExecutionResult {
        if entry.ref.isSecure {
            return ToolExecutionResult(
                ok: false,
                errorCode: "secure_field_refused",
                detail: "Refused to read or write password/secure text field",
                via: "none"
            )
        }
        if let stale = stale(entry) { return stale }
        let normalizedMode = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalizedMode == "insert_at_cursor" || normalizedMode == "insert" {
            let res = axInsertText(entry: entry, text: text, afterText: nil, beforeText: nil, line: nil, atLineEnd: false)
            if !res.ok || !submit { return res }
            // Submit after cursor insertion if requested.
            do {
                try postAll(EventPlanner.pressKeys(["return"], held: currentHeld), to: .system)
                return ToolExecutionResult(ok: true, detail: res.detail + " and submitted", via: res.via, data: res.data)
            } catch {
                return ToolExecutionResult(ok: false, errorCode: "submit_post_failed", detail: "Inserted text but failed to post Return: \(error)", via: res.via)
            }
        }
        let isAppend = normalizedMode == "append"
        if dryRun {
            let verb = isAppend ? "append to" : "set"
            return ToolExecutionResult(
                ok: true,
                detail: "Dry-run: would \(verb) #\(entry.info.n ?? 0) with \"\(text)\"\(submit ? " and submit" : "")",
                via: "dry-run",
                data: entry.ref.summary
            )
        }
        injected.begin()
        defer { injected.end() }

        _ = entry.ref.set(kAXFocusedAttribute, kCFBooleanTrue)

        var wrote = false
        var via = "ax-set-value"
        // Fast path for replace: native kAXValueAttribute replaces the entire field atomically; require exact match.
        if !isAppend, entry.ref.isSettable(kAXValueAttribute), entry.ref.set(kAXValueAttribute, text as CFString) {
            if case .matched = verifyValue(node: entry.ref, expected: text, matchSuffixOnly: false, attempts: 10) {
                wrote = true
            }
        }

        if !wrote {
            // Electron / web contenteditable fallback: click to focus, then either:
            // - replace: select-all + delete ONLY if the field currently has text (or AXValue is unreadable),
            //            so we never splice mid-sentence AND never fire stray Cmd+A on an empty field;
            // - append:  jump caret to the end (Cmd+Down) so text lands at the end, never mid-sentence.
            guard let center = AXSearch.snapshot(entry.ref)?.center ?? entry.snapshot.center else {
                return ToolExecutionResult(
                    ok: false,
                    errorCode: "ax_set_value_failed",
                    detail: "Could not set value on #\(entry.info.n ?? 0): element has no center for focus fallback",
                    via: "none"
                )
            }
            if let blocked = ensureWindowUnobstructed(at: center, targetPID: entry.snapshot.pid) {
                return blocked
            }
            let clickEvents = EventPlanner.clickGlobal(x: center.x, y: center.y)
            do {
                if isCancelled {
                    return ToolExecutionResult(ok: false, errorCode: "cancelled", detail: "Cancelled by user before focusing field", via: "cancelled")
                }
                try postAll(clickEvents, to: .system)
                usleep(40_000)

                if isCancelled {
                    return ToolExecutionResult(ok: false, errorCode: "cancelled", detail: "Cancelled by user before editing field", via: "cancelled")
                }
                let preText = Self.readFieldText(node: entry.ref)
                let preEmpty = preText.map { Self.valueMatchesExpected(actual: $0, expected: "") } ?? false

                if isAppend {
                    if !preEmpty {
                        // Move caret to the very end of the editor so clicking center never splices mid-sentence.
                        try postAll(EventPlanner.pressKeys(["cmd", "down"], held: currentHeld), to: .system)
                        usleep(25_000)
                    }
                } else if !preEmpty {
                    // Field has existing text (or AXValue is unreadable): select-all + clear before writing.
                    try selectAllAndClear()
                    if let remaining = Self.readFieldText(node: entry.ref),
                       !Self.valueMatchesExpected(actual: remaining, expected: "") {
                        if isCancelled {
                            return ToolExecutionResult(ok: false, errorCode: "cancelled", detail: "Cancelled by user before clearing field", via: "cancelled")
                        }
                        try selectAllAndClear()
                        if let stillRemaining = Self.readFieldText(node: entry.ref),
                           !Self.valueMatchesExpected(actual: stillRemaining, expected: "") {
                            return ToolExecutionResult(
                                ok: false,
                                errorCode: "ax_clear_failed",
                                detail: "Refused to write or submit #\(entry.info.n ?? 0): field could not be cleared (still contains \"\(stillRemaining.prefix(120))\")",
                                via: "hid-clear-failed",
                                data: entry.ref.summary
                            )
                        }
                    }
                }

                if isCancelled {
                    return ToolExecutionResult(ok: false, errorCode: "cancelled", detail: "Cancelled by user before typing text", via: "cancelled")
                }

                if text.isEmpty {
                    via = "hid-clear"
                } else if Self.shouldUsePasteForText(text) {
                    _ = try pastePreservingClipboard(text, verifyNode: entry.ref, matchSuffixOnly: isAppend)
                    via = isAppend ? "hid-paste-append" : "hid-paste-fallback"
                } else {
                    let typeEvents = EventPlanner.typeUnicode(text)
                    try postAll(typeEvents, to: .system)
                    via = isAppend ? "hid-type-append" : "hid-type-fallback"
                }

                var outcome = verifyValue(node: entry.ref, expected: text, matchSuffixOnly: isAppend, attempts: 15)
                // Electron/ProseMirror composers occasionally eat the first paste right after a
                // focus click + clear; if the field is still empty, settle 50ms and retry once.
                if case .mismatched(let actual) = outcome,
                   !isCancelled,
                   !text.isEmpty,
                   Self.valueMatchesExpected(actual: actual, expected: "") {
                    usleep(50_000)
                    if isCancelled {
                        return ToolExecutionResult(ok: false, errorCode: "cancelled", detail: "Cancelled by user before retry paste", via: "cancelled")
                    }
                    if Self.shouldUsePasteForText(text) {
                        _ = try pastePreservingClipboard(text, verifyNode: entry.ref, matchSuffixOnly: isAppend)
                    } else {
                        let typeEvents = EventPlanner.typeUnicode(text)
                        try postAll(typeEvents, to: .system)
                    }
                    outcome = verifyValue(node: entry.ref, expected: text, matchSuffixOnly: isAppend, attempts: 15)
                }

                switch outcome {
                case .matched:
                    wrote = true
                case .unreadable:
                    // Some custom canvas/web editors never expose AXValue or child static text.
                    wrote = true
                    via += "-unverified"
                case .mismatched(let actual):
                    return ToolExecutionResult(
                        ok: false,
                        errorCode: "ax_set_value_mismatch",
                        detail: "Field #\(entry.info.n ?? 0) value mismatch after write (did not submit): expected \"\(text.prefix(120))\" but field contains \"\(actual.prefix(120))\"",
                        via: via,
                        data: entry.ref.summary
                    )
                }
            } catch {
                return ToolExecutionResult(ok: false, errorCode: "post_failed", detail: "\(error)", via: "hid-events", planned: clickEvents)
            }
        }

        guard wrote else {
            return ToolExecutionResult(ok: false, errorCode: "ax_set_value_failed", detail: "Could not set value on #\(entry.info.n ?? 0)", via: "none")
        }

        if submit {
            if isCancelled {
                return ToolExecutionResult(ok: false, errorCode: "cancelled", detail: "Cancelled by user before submitting field", via: "cancelled")
            }
            let isComposer = Self.isMultiLineComposer(role: entry.info.role, node: entry.ref)
            let hadReadableValue = !via.hasSuffix("-unverified")
            var submitted = false

            // 1. Try AXConfirm only when supported, and verify it actually took effect (Chromium/Electron
            //    often return kAXErrorSuccess on AXConfirm while doing nothing!).
            if !isCancelled, entry.ref.actions.contains(kAXConfirmAction), entry.ref.perform(kAXConfirmAction) {
                if verifySubmitTookEffect(entry: entry, writtenText: text, isComposer: isComposer, hadReadableValue: hadReadableValue, attempts: 8) {
                    submitted = true
                }
            }

            // 2. Send Return directly (ensuring DOM/window focus first if we came from the non-HID path).
            if !submitted {
                if isCancelled {
                    return ToolExecutionResult(ok: false, errorCode: "cancelled", detail: "Cancelled by user before pressing Return", via: "cancelled")
                }
                do {
                    if via == "ax-set-value", let center = AXSearch.snapshot(entry.ref)?.center ?? entry.snapshot.center {
                        if let blocked = ensureWindowUnobstructed(at: center, targetPID: entry.snapshot.pid) {
                            return blocked
                        }
                        try postAll(EventPlanner.clickGlobal(x: center.x, y: center.y), to: .system)
                        usleep(35_000)
                    }
                    if isCancelled {
                        return ToolExecutionResult(ok: false, errorCode: "cancelled", detail: "Cancelled by user before pressing Return", via: "cancelled")
                    }
                    try postAll(EventPlanner.pressKeys(["return"], held: currentHeld), to: .system)
                } catch {
                    return ToolExecutionResult(
                        ok: false,
                        errorCode: "submit_post_failed",
                        detail: "Set #\(entry.info.n ?? 0) to \"\(text.prefix(120))\" but failed to post Return: \(error)",
                        via: via,
                        data: entry.ref.summary
                    )
                }

                if verifySubmitTookEffect(entry: entry, writtenText: text, isComposer: isComposer, hadReadableValue: hadReadableValue, attempts: 18) {
                    submitted = true
                } else if isComposer {
                    if isCancelled {
                        return ToolExecutionResult(ok: false, errorCode: "cancelled", detail: "Cancelled by user before refocus+Return retry", via: "cancelled")
                    }
                    // 3. Composer still holds the exact text: refocus (click + AXFocused) and retry Return once.
                    _ = entry.ref.set(kAXFocusedAttribute, kCFBooleanTrue)
                    do {
                        if let center = AXSearch.snapshot(entry.ref)?.center ?? entry.snapshot.center {
                            if let blocked = ensureWindowUnobstructed(at: center, targetPID: entry.snapshot.pid) {
                                return blocked
                            }
                            try postAll(EventPlanner.clickGlobal(x: center.x, y: center.y), to: .system)
                            usleep(45_000)
                        }
                        if isCancelled {
                            return ToolExecutionResult(ok: false, errorCode: "cancelled", detail: "Cancelled by user before retry Return", via: "cancelled")
                        }
                        try postAll(EventPlanner.pressKeys(["return"], held: currentHeld), to: .system)
                    } catch {
                        return ToolExecutionResult(
                            ok: false,
                            errorCode: "submit_post_failed",
                            detail: "Set #\(entry.info.n ?? 0) to \"\(text.prefix(120))\" but refocus+Return retry failed: \(error)",
                            via: via,
                            data: entry.ref.summary
                        )
                    }
                    if verifySubmitTookEffect(entry: entry, writtenText: text, isComposer: true, hadReadableValue: hadReadableValue, attempts: 18) {
                        submitted = true
                    }
                } else {
                    // Single-line search/URL fields legitimately keep their query text after Return.
                    submitted = true
                }
            }

            guard submitted else {
                return ToolExecutionResult(
                    ok: false,
                    errorCode: "submit_unconfirmed",
                    detail: "Set #\(entry.info.n ?? 0) to \"\(text.prefix(120))\" but Return did not clear/submit the input field (message is still sitting in the field; press the Send button or use cmd+return).",
                    via: via,
                    data: entry.ref.summary
                )
            }
        }
        return ToolExecutionResult(
            ok: true,
            detail: "\(isAppend ? "Appended to" : "Set") #\(entry.info.n ?? 0) \"\(text)\"\(submit ? " and submitted" : "")",
            via: via,
            data: entry.ref.summary
        )
    }

    private static func isMultiLineComposer(role: String, node: AXNode) -> Bool {
        if role == "AXTextArea" { return true }
        if role == "AXTextField" || role == "AXSearchField" || role == "AXComboBox" { return false }
        return node.isEditableWebControl
    }

    /// Confirms whether a submit action actually took effect:
    /// - Element disappeared / navigated away (`AXSearch.snapshot == nil`), OR
    /// - Field value cleared (`""`, `"\n"`, or child `AXStaticText` vanished after previously reading text).
    /// Returns `false` if the element is still present with the exact same text (or appended newline only).
    private func verifySubmitTookEffect(
        entry: ElementEntry<AXNode>,
        writtenText: String,
        isComposer: Bool,
        hadReadableValue: Bool,
        attempts: Int
    ) -> Bool {
        for attempt in 0..<max(1, attempts) {
            if AXSearch.snapshot(entry.ref) == nil {
                return true
            }
            if let cur = Self.readFieldText(node: entry.ref) {
                if Self.didComposerClearAfterSubmit(actual: cur, writtenText: writtenText) {
                    return true
                }
            } else if attempt >= 2 {
                // Either child static text vanished on clear (`hadReadableValue == true`) or the control
                // doesn't expose AXValue at all (`!hadReadableValue`); either way don't stall.
                return true
            }
            if attempt + 1 < attempts { usleep(15_000) }
        }
        return false
    }

    /// Returns `true` when `actual` shows the field cleared after submitting (not still holding `writtenText`).
    public static func didComposerClearAfterSubmit(actual: String, writtenText: String) -> Bool {
        let normActual = normalizeFieldText(actual).trimmingCharacters(in: .whitespacesAndNewlines)
        if normActual.isEmpty { return true }
        let normWritten = normalizeFieldText(writtenText).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normWritten.isEmpty else { return true }
        // If Return inserted a literal newline instead of sending, `normActual` still contains `normWritten`.
        if normActual == normWritten || normActual.hasSuffix(normWritten) || normActual.contains(normWritten) {
            return false
        }
        return true
    }

    private func selectAllAndClear() throws {
        let selectAll = EventPlanner.pressKeys(["cmd", "a"], held: currentHeld)
        try postAll(selectAll, to: .system)
        usleep(30_000)
        let del = EventPlanner.pressKeys(["delete"], held: currentHeld)
        try postAll(del, to: .system)
        usleep(40_000)
    }

    private enum ValueVerifyOutcome {
        case matched
        case unreadable
        case mismatched(String)
    }

    private func verifyValue(node: AXNode, expected: String, matchSuffixOnly: Bool, attempts: Int) -> ValueVerifyOutcome {
        var lastReadable: String? = nil
        for attempt in 0..<max(1, attempts) {
            if let cur = Self.readFieldText(node: node) {
                lastReadable = cur
                let ok = matchSuffixOnly
                    ? Self.valueEndsWithExpected(actual: cur, expected: expected)
                    : Self.valueMatchesExpected(actual: cur, expected: expected)
                if ok { return .matched }
            } else if expected.isEmpty && attempt >= 2 {
                return .matched
            }
            if attempt + 1 < attempts { usleep(12_000) }
        }
        if let lastReadable {
            return .mismatched(lastReadable)
        }
        return .unreadable
    }

    // MARK: - Surgical AX Text, Selection & Per-Element Clipboard Operations

    /// Computes 1-based UTF-16 line ranges `(location, lengthWithoutNewline, lengthWithNewline)` across `text`,
    /// preserving blank lines accurately.
    public static func utf16LineRanges(in text: String) -> [(location: Int, contentLength: Int, fullLength: Int)] {
        let units = Array(text.utf16)
        var lines: [(location: Int, contentLength: Int, fullLength: Int)] = []
        var lineStart = 0
        var i = 0
        while i < units.count {
            if units[i] == 0x0D { // \r or \r\n
                let nlLen = (i + 1 < units.count && units[i + 1] == 0x0A) ? 2 : 1
                lines.append((lineStart, i - lineStart, (i - lineStart) + nlLen))
                i += nlLen
                lineStart = i
            } else if units[i] == 0x0A { // \n
                lines.append((lineStart, i - lineStart, (i - lineStart) + 1))
                i += 1
                lineStart = i
            } else {
                i += 1
            }
        }
        lines.append((lineStart, units.count - lineStart, units.count - lineStart))
        return lines
    }

    public struct TextRangeError: Error, CustomStringConvertible, Equatable, Sendable {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var description: String { message }
    }

    /// Resolves a UTF-16 `NSRange` within `text` from explicit `(location, length)`, `matchText` (with 1-based
    /// `occurrence` and optional `selectLine`), or 1-based `(line, endLine)`.
    public static func resolveTextRange(
        in text: String,
        location: Int?,
        length: Int?,
        matchText: String?,
        occurrence: Int = 1,
        selectLine: Bool = false,
        line: Int?,
        endLine: Int?
    ) -> Result<NSRange, TextRangeError> {
        let ns = text as NSString
        let total = ns.length
        if let loc = location {
            let len = length ?? 0
            guard loc >= 0, len >= 0, loc + len <= total else {
                return .failure(TextRangeError("Range (\(loc), length \(len)) is out of bounds for field length \(total)."))
            }
            return .success(NSRange(location: loc, length: len))
        }
        if let match = matchText, !match.isEmpty {
            let targetOcc = max(1, occurrence)
            var searchStart = 0
            var found = NSRange(location: NSNotFound, length: 0)
            for _ in 0..<targetOcc {
                guard searchStart <= total else {
                    found = NSRange(location: NSNotFound, length: 0)
                    break
                }
                let r = ns.range(of: match, options: [], range: NSRange(location: searchStart, length: total - searchStart))
                if r.location == NSNotFound {
                    found = r
                    break
                }
                found = r
                searchStart = NSMaxRange(r)
            }
            guard found.location != NSNotFound else {
                return .failure(TextRangeError("Could not find occurrence #\(targetOcc) of \"\(match.prefix(80))\" in field (\(total) chars)."))
            }
            if selectLine {
                // Finding #11: Exclude the trailing line break so replacing a whole line never merges it with the next line!
                let lr = ns.lineRange(for: found)
                let slice = ns.substring(with: lr)
                let trimNL = slice.hasSuffix("\r\n") ? 2 : ((slice.hasSuffix("\n") || slice.hasSuffix("\r")) ? 1 : 0)
                return .success(NSRange(location: lr.location, length: max(0, lr.length - trimNL)))
            }
            return .success(found)
        }
        if let startLine = line {
            let lines = utf16LineRanges(in: text)
            let stopLine = endLine ?? startLine
            guard startLine >= 1, stopLine >= startLine, stopLine <= lines.count else {
                return .failure(TextRangeError("Line range \(startLine)...\(stopLine) is out of bounds (field has \(lines.count) line(s))."))
            }
            let first = lines[startLine - 1]
            let last = lines[stopLine - 1]
            // Finding #11: Always exclude the final line break across single-line and multi-line selections.
            let endLoc = last.location + last.contentLength
            return .success(NSRange(location: first.location, length: max(0, endLoc - first.location)))
        }
        return .failure(TextRangeError("Provide location (+ optional length), match_text, or line."))
    }

    /// Counts non-overlapping occurrences of `substring` inside `text` (Finding #14: detect ambiguous `after_text`/`before_text`).
    public static func countOccurrences(of substring: String, in text: String) -> Int {
        guard !substring.isEmpty else { return 0 }
        let ns = text as NSString
        let total = ns.length
        var start = 0
        var count = 0
        while start < total {
            let r = ns.range(of: substring, options: [], range: NSRange(location: start, length: total - start))
            if r.location == NSNotFound { break }
            count += 1
            start = max(start + 1, NSMaxRange(r))
        }
        return count
    }

    /// Finding #5: Computes the exact expected full text after inserting `inserted` at UTF-16 `utf16Offset`
    /// (normalized cleanly for CRLF/CR comparison so Windows line endings never drift offsets).
    public static func expectedTextAfterInsert(before: String, utf16Offset: Int, inserted: String) -> String {
        let ns = before as NSString
        let clamped = min(max(0, utf16Offset), ns.length)
        return ns.replacingCharacters(in: NSRange(location: clamped, length: 0), with: inserted)
    }

    /// Finding #5: Computes the exact expected full text after replacing `utf16Range` with `replacement`.
    public static func expectedTextAfterReplace(before: String, utf16Range: NSRange, replacement: String) -> String {
        let ns = before as NSString
        let loc = min(max(0, utf16Range.location), ns.length)
        let len = min(max(0, utf16Range.length), ns.length - loc)
        return ns.replacingCharacters(in: NSRange(location: loc, length: len), with: replacement)
    }

    /// Reads the complete (or paginated) untruncated value, selection range, selected text, and line count of `#N`.
    public func axReadText(entry: ElementEntry<AXNode>, offset: Int = 0, maxChars: Int = 16_000) -> ToolExecutionResult {
        if entry.ref.isSecure {
            return ToolExecutionResult(ok: false, errorCode: "secure_field_refused", detail: "Refused to read password/secure text field.", via: "none")
        }
        if let stale = stale(entry) { return stale }
        let readRes = Self.readFieldTextDetailed(node: entry.ref)
        guard let full = readRes.text else {
            return ToolExecutionResult(ok: false, errorCode: "ax_text_unreadable", detail: "Element #\(entry.info.n ?? 0) does not expose readable AX text.", via: "none")
        }
        let ns = full as NSString
        let total = ns.length
        let clampedOffset = min(max(0, offset), total)
        let clampedLimit = min(max(1, maxChars), 32_000)
        let sliceLen = min(clampedLimit, total - clampedOffset)
        let slice = ns.substring(with: NSRange(location: clampedOffset, length: sliceLen))
        // Finding #14: Report `truncated: true` both when paginated AND when web-editor child-node traversal hit its cap!
        let truncated = (clampedOffset + sliceLen) < total || readRes.truncatedByNodeCap
        let lineCount = Self.utf16LineRanges(in: full).count

        var data: [String: String] = [
            "text": slice,
            "total_length": "\(total)",
            "offset": "\(clampedOffset)",
            "returned_length": "\(sliceLen)",
            "truncated": truncated ? "true" : "false",
            "line_count": "\(lineCount)",
        ]
        if let selRange = entry.ref.selectedTextRange {
            data["selected_location"] = "\(selRange.location)"
            data["selected_length"] = "\(selRange.length)"
        }
        if let selText = entry.ref.selectedText {
            data["selected_text"] = String(selText.prefix(2000))
        }
        return ToolExecutionResult(
            ok: true,
            detail: "Read \(sliceLen)/\(total) UTF-16 chars (\(lineCount) lines) from #\(entry.info.n ?? 0)",
            via: "ax-read-text",
            data: data
        )
    }

    /// Sets `kAXSelectedTextRangeAttribute` on element `#N` (by explicit UTF-16 offset, `match_text`, or 1-based `line`).
    public func axSelectText(
        entry: ElementEntry<AXNode>,
        location: Int? = nil,
        length: Int? = nil,
        matchText: String? = nil,
        occurrence: Int = 1,
        selectLine: Bool = false,
        line: Int? = nil,
        endLine: Int? = nil
    ) -> ToolExecutionResult {
        if entry.ref.isSecure {
            return ToolExecutionResult(ok: false, errorCode: "secure_field_refused", detail: "Refused to select inside password/secure text field.", via: "none")
        }
        if let stale = stale(entry) { return stale }
        let targetRange: NSRange
        if let loc = location, matchText == nil, line == nil {
            let len = length ?? 0
            if let full = Self.readFieldText(node: entry.ref) {
                switch Self.resolveTextRange(in: full, location: loc, length: len, matchText: nil, line: nil, endLine: nil) {
                case .success(let r): targetRange = r
                case .failure(let err): return ToolExecutionResult(ok: false, errorCode: "invalid_range", detail: err.message, via: "none")
                }
            } else {
                guard loc >= 0, len >= 0 else {
                    return ToolExecutionResult(ok: false, errorCode: "invalid_range", detail: "Range location and length must be non-negative.", via: "none")
                }
                targetRange = NSRange(location: loc, length: len)
            }
        } else {
            guard let full = Self.readFieldText(node: entry.ref) else {
                return ToolExecutionResult(ok: false, errorCode: "ax_text_unreadable", detail: "Cannot locate match_text/line because element #\(entry.info.n ?? 0) does not expose AXValue.", via: "none")
            }
            switch Self.resolveTextRange(
                in: full,
                location: location,
                length: length,
                matchText: matchText,
                occurrence: occurrence,
                selectLine: selectLine,
                line: line,
                endLine: endLine
            ) {
            case .success(let r): targetRange = r
            case .failure(let err): return ToolExecutionResult(ok: false, errorCode: "match_not_found", detail: err.message, via: "none")
            }
        }

        if dryRun {
            return ToolExecutionResult(
                ok: true,
                detail: "Dry-run: would select range (\(targetRange.location), length \(targetRange.length)) in #\(entry.info.n ?? 0)",
                via: "dry-run",
                data: ["location": "\(targetRange.location)", "length": "\(targetRange.length)"]
            )
        }
        injected.begin()
        defer { injected.end() }

        _ = entry.ref.set(kAXFocusedAttribute, kCFBooleanTrue)
        let cfRange = CFRange(location: targetRange.location, length: targetRange.length)
        guard entry.ref.setSelectedTextRange(cfRange) else {
            return ToolExecutionResult(
                ok: false,
                errorCode: "ax_select_unsupported",
                detail: "Element #\(entry.info.n ?? 0) rejected kAXSelectedTextRangeAttribute; use keyboard navigation (key_chord with arrows/shift/home/end).",
                via: "none"
            )
        }
        // Finding #12: Verify the read-back selection actually matches the requested range!
        var verifiedRange: CFRange? = nil
        var matched = false
        for attempt in 0..<5 {
            usleep(18_000)
            if let vr = entry.ref.selectedTextRange {
                verifiedRange = vr
                if vr.location == targetRange.location && vr.length == targetRange.length {
                    matched = true
                    break
                }
            }
            if attempt + 1 < 5 { usleep(10_000) }
        }
        let verifiedText = entry.ref.selectedText ?? ""
        var data: [String: String] = [
            "requested_location": "\(targetRange.location)",
            "requested_length": "\(targetRange.length)",
            "selected_text": String(verifiedText.prefix(2000)),
        ]
        if let vr = verifiedRange {
            data["selected_location"] = "\(vr.location)"
            data["selected_length"] = "\(vr.length)"
        }
        guard matched else {
            let actualDesc = verifiedRange.map { "(\($0.location), length \($0.length))" } ?? "unreadable"
            return ToolExecutionResult(
                ok: false,
                errorCode: "ax_select_mismatch",
                detail: "Selection on #\(entry.info.n ?? 0) did not match request (\(targetRange.location), length \(targetRange.length)): element reports \(actualDesc).",
                via: "ax-selected-range",
                data: data
            )
        }
        return ToolExecutionResult(
            ok: true,
            detail: targetRange.length == 0
                ? "Placed cursor at offset \(targetRange.location) in #\(entry.info.n ?? 0)"
                : "Selected \(targetRange.length) chars at offset \(targetRange.location) in #\(entry.info.n ?? 0)",
            via: "ax-selected-range",
            data: data
        )
    }

    /// Surgically inserts `text` at the current cursor, after `afterText`, before `beforeText`, or at 1-based `line`
    /// without rewriting the entire document or appending blindly to the end.
    public func axInsertText(
        entry: ElementEntry<AXNode>,
        text: String,
        afterText: String? = nil,
        beforeText: String? = nil,
        line: Int? = nil,
        atLineEnd: Bool = false,
        occurrence: Int? = nil
    ) -> ToolExecutionResult {
        if entry.ref.isSecure {
            return ToolExecutionResult(ok: false, errorCode: "secure_field_refused", detail: "Refused to write to password/secure text field.", via: "none")
        }
        if let stale = stale(entry) { return stale }

        let beforeFull = Self.readFieldText(node: entry.ref)
        let insertOffset: Int
        if let after = afterText, !after.isEmpty {
            guard let full = beforeFull else {
                return ToolExecutionResult(ok: false, errorCode: "ax_text_unreadable", detail: "Cannot locate after_text: element #\(entry.info.n ?? 0) does not expose AX text.", via: "none")
            }
            // Finding #14: Refuse ambiguous `after_text` when it appears multiple times without an explicit `occurrence`!
            if occurrence == nil {
                let totalMatches = Self.countOccurrences(of: after, in: full)
                if totalMatches > 1 {
                    return ToolExecutionResult(
                        ok: false,
                        errorCode: "ambiguous_match",
                        detail: "Ambiguous after_text \"\(after.prefix(80))\" matched \(totalMatches) times in #\(entry.info.n ?? 0); pass a more specific phrase or explicit occurrence (1...\(totalMatches)).",
                        via: "none"
                    )
                }
            }
            switch Self.resolveTextRange(in: full, location: nil, length: nil, matchText: after, occurrence: occurrence ?? 1, selectLine: false, line: nil, endLine: nil) {
            case .failure(let err):
                return ToolExecutionResult(ok: false, errorCode: "match_not_found", detail: err.message, via: "none")
            case .success(let r):
                if atLineEnd {
                    let ns = full as NSString
                    let lr = ns.lineRange(for: r)
                    let lineSlice = ns.substring(with: lr)
                    let trimNL = lineSlice.hasSuffix("\r\n") ? 2 : ((lineSlice.hasSuffix("\n") || lineSlice.hasSuffix("\r")) ? 1 : 0)
                    insertOffset = NSMaxRange(lr) - trimNL
                } else {
                    insertOffset = NSMaxRange(r)
                }
            }
        } else if let before = beforeText, !before.isEmpty {
            guard let full = beforeFull else {
                return ToolExecutionResult(ok: false, errorCode: "ax_text_unreadable", detail: "Cannot locate before_text: element #\(entry.info.n ?? 0) does not expose AX text.", via: "none")
            }
            if occurrence == nil {
                let totalMatches = Self.countOccurrences(of: before, in: full)
                if totalMatches > 1 {
                    return ToolExecutionResult(
                        ok: false,
                        errorCode: "ambiguous_match",
                        detail: "Ambiguous before_text \"\(before.prefix(80))\" matched \(totalMatches) times in #\(entry.info.n ?? 0); pass a more specific phrase or explicit occurrence (1...\(totalMatches)).",
                        via: "none"
                    )
                }
            }
            switch Self.resolveTextRange(in: full, location: nil, length: nil, matchText: before, occurrence: occurrence ?? 1, selectLine: false, line: nil, endLine: nil) {
            case .failure(let err):
                return ToolExecutionResult(ok: false, errorCode: "match_not_found", detail: err.message, via: "none")
            case .success(let r):
                insertOffset = r.location
            }
        } else if let lineNum = line {
            guard let full = beforeFull else {
                return ToolExecutionResult(ok: false, errorCode: "ax_text_unreadable", detail: "Cannot locate line \(lineNum): element #\(entry.info.n ?? 0) does not expose AX text.", via: "none")
            }
            let lines = Self.utf16LineRanges(in: full)
            guard lineNum >= 1, lineNum <= lines.count else {
                return ToolExecutionResult(ok: false, errorCode: "invalid_range", detail: "Line \(lineNum) is out of bounds (field has \(lines.count) line(s)).", via: "none")
            }
            let target = lines[lineNum - 1]
            insertOffset = atLineEnd ? (target.location + target.contentLength) : target.location
        } else if let curRange = entry.ref.selectedTextRange {
            insertOffset = curRange.location
        } else {
            return ToolExecutionResult(
                ok: false,
                errorCode: "cursor_unknown",
                detail: "Element #\(entry.info.n ?? 0) does not expose cursor position (kAXSelectedTextRangeAttribute); pass after_text, before_text, or line, or use ax_set_value.",
                via: "none"
            )
        }

        if dryRun {
            return ToolExecutionResult(
                ok: true,
                detail: "Dry-run: would insert \(text.count) chars at offset \(insertOffset) in #\(entry.info.n ?? 0)",
                via: "dry-run",
                data: ["offset": "\(insertOffset)", "inserted_length": "\(text.utf16.count)"]
            )
        }
        injected.begin()
        defer { injected.end() }

        _ = entry.ref.set(kAXFocusedAttribute, kCFBooleanTrue)
        let cursorSet = entry.ref.setSelectedTextRange(CFRange(location: insertOffset, length: 0))
        if !cursorSet && (afterText != nil || beforeText != nil || line != nil) {
            return ToolExecutionResult(
                ok: false,
                errorCode: "ax_select_unsupported",
                detail: "Could not move cursor to offset \(insertOffset) in #\(entry.info.n ?? 0); element does not support setting kAXSelectedTextRangeAttribute.",
                via: "none"
            )
        }
        usleep(20_000)

        let expectedFull: String? = beforeFull.map { Self.expectedTextAfterInsert(before: $0, utf16Offset: insertOffset, inserted: text) }
        var via = "ax-selected-text"
        var inserted = false
        var axAttempted = false

        // 1. Atomic AX cursor insertion (`kAXSelectedTextAttribute`) — preserves formatting in Notes/TextEdit/Xcode!
        if entry.ref.isSettable(kAXSelectedTextAttribute), entry.ref.setSelectedText(text) {
            axAttempted = true
            if verifyExactFieldText(node: entry.ref, expectedFull: expectedFull, fallbackNeedle: text, attempts: 20) {
                inserted = true
            }
        }

        // 2. Finding #5: ONLY fall back to HID type/paste if AX was NOT attempted OR if the field is STILL
        //    strictly identical to `beforeFull` (proving the AX write did nothing — NEVER double-inserting!).
        if !inserted {
            let safeToRetry: Bool = {
                if !axAttempted { return true }
                guard let beforeFull, let cur = Self.readFieldText(node: entry.ref) else { return false }
                return Self.valueMatchesExpected(actual: cur, expected: beforeFull)
            }()
            if safeToRetry {
                if let center = AXSearch.snapshot(entry.ref)?.center ?? entry.snapshot.center,
                   let blocked = ensureWindowUnobstructed(at: center, targetPID: entry.snapshot.pid) {
                    return blocked
                }
                _ = entry.ref.set(kAXFocusedAttribute, kCFBooleanTrue)
                _ = entry.ref.setSelectedTextRange(CFRange(location: insertOffset, length: 0))
                usleep(25_000)
                do {
                    if Self.shouldUsePasteForText(text) {
                        _ = try pastePreservingClipboard(text, verifyNode: nil, matchSuffixOnly: false)
                        via = "ax-range-paste"
                    } else {
                        try postAll(EventPlanner.typeUnicode(text), to: .system)
                        via = "ax-range-type"
                    }
                    if verifyExactFieldText(node: entry.ref, expectedFull: expectedFull, fallbackNeedle: text, attempts: 20) {
                        inserted = true
                    }
                } catch {
                    return ToolExecutionResult(ok: false, errorCode: "post_failed", detail: "\(error)", via: via)
                }
            }
        }

        guard inserted else {
            return ToolExecutionResult(
                ok: false,
                errorCode: "ax_insert_unverified",
                detail: "Could not confirm exact text after inserting \(text.count) chars at offset \(insertOffset) in #\(entry.info.n ?? 0) (stopped without retrying to avoid duplicate text; read the field to check).",
                via: via
            )
        }
        let afterFull = Self.readFieldText(node: entry.ref) ?? ""
        let snippetStart = max(0, insertOffset - 30)
        let nsAfter = afterFull as NSString
        let snippetLen = min(nsAfter.length - snippetStart, text.utf16.count + 60)
        let contextSnippet = snippetLen > 0 ? nsAfter.substring(with: NSRange(location: snippetStart, length: snippetLen)) : ""
        return ToolExecutionResult(
            ok: true,
            detail: "Inserted \(text.count) chars at offset \(insertOffset) in #\(entry.info.n ?? 0)",
            via: via,
            data: [
                "offset": "\(insertOffset)",
                "new_total_length": "\(nsAfter.length)",
                "context": contextSnippet,
            ]
        )
    }

    /// Replaces only the currently selected range in `#N` with `text` (or deletes the selection when `text == ""`).
    /// Finding #12: Refuses an empty selection (length == 0) loudly instead of silently inserting or reporting "Deleted 0 chars".
    public func axReplaceSelection(entry: ElementEntry<AXNode>, text: String) -> ToolExecutionResult {
        if entry.ref.isSecure {
            return ToolExecutionResult(ok: false, errorCode: "secure_field_refused", detail: "Refused to edit password/secure text field.", via: "none")
        }
        if let stale = stale(entry) { return stale }
        guard let selRange = entry.ref.selectedTextRange else {
            return ToolExecutionResult(ok: false, errorCode: "no_selection", detail: "Element #\(entry.info.n ?? 0) does not expose a current text selection. Call ax_text(action=\"select\") first.", via: "none")
        }
        guard selRange.length > 0 else {
            return ToolExecutionResult(
                ok: false,
                errorCode: "empty_selection",
                detail: "Element #\(entry.info.n ?? 0) has an empty selection (length 0 at offset \(selRange.location)). Call ax_text(action=\"select\") first to highlight text, or use ax_text(action=\"insert\") to insert at the cursor.",
                via: "none"
            )
        }
        let replacedText = entry.ref.selectedText ?? ""
        if dryRun {
            return ToolExecutionResult(
                ok: true,
                detail: "Dry-run: would replace selection (\(selRange.location), length \(selRange.length)) in #\(entry.info.n ?? 0) with \"\(text.prefix(80))\"",
                via: "dry-run",
                data: ["location": "\(selRange.location)", "replaced_length": "\(selRange.length)"]
            )
        }
        injected.begin()
        defer { injected.end() }

        let beforeFull = Self.readFieldText(node: entry.ref)
        let expectedFull: String? = beforeFull.map {
            Self.expectedTextAfterReplace(before: $0, utf16Range: NSRange(location: selRange.location, length: selRange.length), replacement: text)
        }
        _ = entry.ref.set(kAXFocusedAttribute, kCFBooleanTrue)

        var via = "ax-selected-text"
        var ok = false
        var axAttempted = false
        if entry.ref.isSettable(kAXSelectedTextAttribute), entry.ref.setSelectedText(text) {
            axAttempted = true
            if verifyExactFieldText(node: entry.ref, expectedFull: expectedFull, fallbackNeedle: text, attempts: 20) {
                ok = true
            }
        }
        // Finding #5: Retry ONLY if the field is still strictly identical to `beforeFull` (never overwrite adjacent text!).
        if !ok {
            let safeToRetry: Bool = {
                if !axAttempted { return true }
                guard let beforeFull, let cur = Self.readFieldText(node: entry.ref) else { return false }
                return Self.valueMatchesExpected(actual: cur, expected: beforeFull)
            }()
            if safeToRetry {
                if let center = AXSearch.snapshot(entry.ref)?.center ?? entry.snapshot.center,
                   let blocked = ensureWindowUnobstructed(at: center, targetPID: entry.snapshot.pid) {
                    return blocked
                }
                _ = entry.ref.set(kAXFocusedAttribute, kCFBooleanTrue)
                _ = entry.ref.setSelectedTextRange(selRange)
                usleep(25_000)
                do {
                    if text.isEmpty {
                        try postAll(EventPlanner.pressKeys(["delete"], held: currentHeld), to: .system)
                        via = "ax-range-delete"
                    } else if Self.shouldUsePasteForText(text) {
                        _ = try pastePreservingClipboard(text, verifyNode: nil, matchSuffixOnly: false)
                        via = "ax-range-paste"
                    } else {
                        try postAll(EventPlanner.typeUnicode(text), to: .system)
                        via = "ax-range-type"
                    }
                    if verifyExactFieldText(node: entry.ref, expectedFull: expectedFull, fallbackNeedle: text, attempts: 20) {
                        ok = true
                    }
                } catch {
                    return ToolExecutionResult(ok: false, errorCode: "post_failed", detail: "\(error)", via: via)
                }
            }
        }
        guard ok else {
            return ToolExecutionResult(
                ok: false,
                errorCode: "ax_replace_unverified",
                detail: "Could not confirm exact text after replacing (\(selRange.location), length \(selRange.length)) in #\(entry.info.n ?? 0) (stopped without retrying to avoid overwriting adjacent text; read the field to check).",
                via: via
            )
        }
        return ToolExecutionResult(
            ok: true,
            detail: text.isEmpty
                ? "Deleted \(selRange.length) selected chars at offset \(selRange.location) in #\(entry.info.n ?? 0)"
                : "Replaced \(selRange.length) selected chars at offset \(selRange.location) in #\(entry.info.n ?? 0)",
            via: via,
            data: [
                "location": "\(selRange.location)",
                "replaced_length": "\(selRange.length)",
                "replaced_preview": String(replacedText.prefix(200)),
                "inserted_length": "\(text.utf16.count)",
            ]
        )
    }

    /// Scoped per-element copy directly via AX (zero global focus / `⌘C` race).
    /// Reads `kAXSelectedTextAttribute` (or full value when `entireField == true` or nothing selected and `entireField`),
    /// optionally writing it to `NSPasteboard.general` when `toClipboard == true`.
    public func axCopyElementText(entry: ElementEntry<AXNode>, entireField: Bool = false, toClipboard: Bool = true) -> ToolExecutionResult {
        if entry.ref.isSecure {
            return ToolExecutionResult(ok: false, errorCode: "secure_field_refused", detail: "Refused to copy from password/secure text field.", via: "none")
        }
        if let stale = stale(entry) { return stale }
        let copied: String
        let scope: String
        if !entireField, let sel = entry.ref.selectedText, !sel.isEmpty {
            copied = sel
            scope = "selection"
        } else if entireField, let full = Self.readFieldText(node: entry.ref) {
            copied = full
            scope = "entire_field"
        } else {
            return ToolExecutionResult(
                ok: false,
                errorCode: "nothing_selected",
                detail: "Element #\(entry.info.n ?? 0) has no selected text. Call ax_text(action=\"select\") first or pass entire_field=true.",
                via: "none"
            )
        }
        if !dryRun && toClipboard {
            let pb = NSPasteboard.general
            pb.clearContents()
            guard pb.setString(copied, forType: .string) else {
                return ToolExecutionResult(ok: false, errorCode: "clipboard_write_failed", detail: "Read \(copied.count) chars from #\(entry.info.n ?? 0) but failed to write clipboard.", via: "ax-copy")
            }
        }
        let part = TextPart(of: copied)
        return ToolExecutionResult(
            ok: true,
            detail: dryRun
                ? "Dry-run: would copy \(copied.count) chars (\(scope)) from #\(entry.info.n ?? 0)"
                : "Copied \(copied.count) chars (\(scope)) from #\(entry.info.n ?? 0)\(toClipboard ? " to clipboard" : "")",
            via: dryRun ? "dry-run" : "ax-element-copy",
            data: ["text": part.text, "length": "\(copied.count)", "scope": scope].merging(part.note.map { _ in
                ["note": "Only the first \(part.text.count) of \(copied.count) characters are shown here. ax_text(action=\"read\") gives the rest in parts."]
            } ?? [:]) { $1 }
        )
    }

    /// Scoped per-element paste directly into `#N` at its current selection/cursor range via AX
    /// (without touching global `NSPasteboard` when `explicitText` is passed, or reading current clipboard when omitted).
    public func axPasteElementText(entry: ElementEntry<AXNode>, explicitText: String? = nil) -> ToolExecutionResult {
        let payload = explicitText ?? (NSPasteboard.general.string(forType: .string) ?? "")
        guard !payload.isEmpty else {
            return ToolExecutionResult(ok: false, errorCode: "empty_paste", detail: "Nothing to paste (text omitted and clipboard is empty).", via: "none")
        }
        if let sel = entry.ref.selectedTextRange, sel.length > 0 {
            return axReplaceSelection(entry: entry, text: payload)
        }
        return axInsertText(entry: entry, text: payload, afterText: nil, beforeText: nil, line: nil, atLineEnd: false)
    }

    /// Finding #5: Verifies the field text matches the exact CRLF-normalized `expectedFull` string
    /// (polling up to ~320 ms for slow apps) so doubled inserts and offset drift are never falsely accepted.
    private func verifyExactFieldText(
        node: AXNode,
        expectedFull: String?,
        fallbackNeedle: String,
        attempts: Int
    ) -> Bool {
        let normNeedle = Self.normalizeFieldText(fallbackNeedle)
        for attempt in 0..<max(1, attempts) {
            if let cur = Self.readFieldText(node: node) {
                if let expectedFull {
                    if Self.valueMatchesExpected(actual: cur, expected: expectedFull) {
                        return true
                    }
                } else if normNeedle.isEmpty || Self.normalizeFieldText(cur).contains(normNeedle) {
                    return true
                }
            }
            if attempt + 1 < attempts { usleep(16_000) }
        }
        return false
    }

    /// Reads the current text content of an AX field: prefers `AXValue`, falling back to child
    /// `AXStaticText` values for Electron/Chromium `contenteditable` editors whose root `AXValue` is nil.
    /// Reports `truncatedByNodeCap: true` when child traversal hits its node cap (Finding #14).
    public static func readFieldTextDetailed(node: AXNode) -> (text: String?, truncatedByNodeCap: Bool) {
        if let v = node.value {
            return (v, false)
        }
        var parts: [String] = []
        let maxChildrenPerNode = 32
        let maxVisitedNodes = 256
        var truncated = false
        let initialKids = node.children
        if initialKids.count > maxChildrenPerNode { truncated = true }
        var stack: [(AXNode, Int)] = initialKids.prefix(maxChildrenPerNode).reversed().map { ($0, 1) }
        var visited = 0
        while let (cur, depth) = stack.popLast() {
            if visited >= maxVisitedNodes {
                truncated = true
                break
            }
            visited += 1
            if cur.role == "AXStaticText", let v = cur.value {
                parts.append(v)
            } else if depth < 5 {
                let kids = cur.children
                if kids.count > maxChildrenPerNode { truncated = true }
                stack.append(contentsOf: kids.prefix(maxChildrenPerNode).reversed().map { ($0, depth + 1) })
            }
        }
        return (parts.isEmpty ? nil : parts.joined(separator: "\n"), truncated)
    }

    public static func readFieldText(node: AXNode) -> String? {
        readFieldTextDetailed(node: node).text
    }

    private static func normalizeFieldText(_ s: String) -> String {
        s.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    /// Strict field-value comparison (never `.contains`, which falsely passes on mid-sentence splicing).
    /// Normalizes CRLF/CR to LF, NBSP (`\u{00A0}`) to space, and tolerates a single trailing editor newline.
    public static func valueMatchesExpected(actual: String, expected: String) -> Bool {
        let normActual = normalizeFieldText(actual)
        let normExpected = normalizeFieldText(expected)
        if normExpected.isEmpty {
            return normActual.trimmingCharacters(in: .newlines).isEmpty
        }
        if normActual == normExpected { return true }
        if !normExpected.hasSuffix("\n") && normActual == normExpected + "\n" { return true }
        return false
    }

    /// Suffix check for `mode="append"` (verifies appended text landed at the end, never mid-sentence).
    public static func valueEndsWithExpected(actual: String, expected: String) -> Bool {
        let normActual = normalizeFieldText(actual)
        let normExpected = normalizeFieldText(expected)
        if normExpected.isEmpty { return true }
        if normActual.hasSuffix(normExpected) { return true }
        if !normExpected.hasSuffix("\n") && normActual.hasSuffix(normExpected + "\n") { return true }
        return false
    }

    // MARK: - Visual / Pointer Actions (`norm1000`)

    public func clickNorm1000(
        nx: Double,
        ny: Double,
        button: MouseButton = .left,
        count: Int = 1,
        mapping: Mapping,
        targetPID: pid_t? = nil
    ) -> ToolExecutionResult {
        let pt = mapping.norm1000ToGlobal(nx, ny)
        return clickGlobal(gx: pt.x, gy: pt.y, button: button, count: count, targetPID: targetPID, coordLabel: "\(Int(nx)),\(Int(ny))")
    }

    public func clickPixel(
        px: Double,
        py: Double,
        button: MouseButton = .left,
        count: Int = 1,
        mapping: Mapping,
        targetPID: pid_t? = nil
    ) -> ToolExecutionResult {
        let pt = mapping.toGlobal(px, py)
        return clickGlobal(gx: pt.x, gy: pt.y, button: button, count: count, targetPID: targetPID, coordLabel: "\(Int(px))px,\(Int(py))px")
    }

    public func movePointer(gx: Double, gy: Double) -> ToolExecutionResult {
        runEvents([OSEvent(.mouseMove, x: gx, y: gy, flags: currentHeld.flags)], label: "move(\(gx),\(gy))")
    }

    public func clickGlobal(
        gx: Double,
        gy: Double,
        button: MouseButton = .left,
        count: Int = 1,
        targetPID: pid_t? = nil,
        coordLabel: String? = nil
    ) -> ToolExecutionResult {
        let events = EventPlanner.clickGlobal(x: gx, y: gy, button: button, count: count, held: currentHeld)
        let place = coordLabel ?? "\(gx),\(gy)"
        let label = "\(button == .right ? "right_" : count > 1 ? "double_" : "")click(\(place))"
        if !dryRun, let pid = targetPID {
            let stack = Apps.windowStack(targetPID: pid)
            let ptr = Displays.pointer
            if let off = CaptureGeometry.offTarget(events, stack: stack, pointer: (Double(ptr.x), Double(ptr.y))) {
                let blocker = off.blocker?.owner ?? "another window or desktop"
                return ToolExecutionResult(
                    ok: false,
                    errorCode: "click_occluded",
                    detail: "Refused click at (\(place)): target window is covered by \(blocker).",
                    via: "window-stack-guard",
                    planned: events
                )
            }
        }
        if !dryRun { CtrlLogger.shared.info("pointer", "\(label) goes to \(gx),\(gy) on the screen") }
        return runEvents(events, label: label)
    }

    public func scrollNorm1000(
        nx: Double,
        ny: Double,
        dxPx: Int,
        dyPx: Int,
        mapping: Mapping
    ) -> ToolExecutionResult {
        let pt = mapping.norm1000ToGlobal(nx, ny)
        let events = EventPlanner.scrollGlobal(x: pt.x, y: pt.y, dxPx: dxPx, dyPx: dyPx, held: currentHeld)
        return runEvents(events, label: "scroll(\(Int(nx)),\(Int(ny)) dx=\(dxPx) dy=\(dyPx))")
    }

    public func dragNorm1000(
        from: (nx: Double, ny: Double),
        to: (nx: Double, ny: Double),
        mapping: Mapping,
        targetPID: pid_t? = nil
    ) -> ToolExecutionResult {
        let a = mapping.norm1000ToGlobal(from.nx, from.ny)
        let b = mapping.norm1000ToGlobal(to.nx, to.ny)
        return dragGlobal(from: a, to: b, targetPID: targetPID, coordLabel: "\(Int(from.nx)),\(Int(from.ny)) -> \(Int(to.nx)),\(Int(to.ny))")
    }

    public func dragPixel(
        from: (px: Double, py: Double),
        to: (px: Double, py: Double),
        mapping: Mapping,
        targetPID: pid_t? = nil
    ) -> ToolExecutionResult {
        let a = mapping.toGlobal(from.px, from.py)
        let b = mapping.toGlobal(to.px, to.py)
        return dragGlobal(from: a, to: b, targetPID: targetPID, coordLabel: "\(Int(from.px))px,\(Int(from.py))px -> \(Int(to.px))px,\(Int(to.py))px")
    }

    public func dragGlobal(
        from a: (x: Double, y: Double),
        to b: (x: Double, y: Double),
        targetPID: pid_t? = nil,
        coordLabel: String? = nil
    ) -> ToolExecutionResult {
        let events = EventPlanner.dragGlobal(from: a, to: b, held: currentHeld)
        if !dryRun, let pid = targetPID {
            let stack = Apps.windowStack(targetPID: pid)
            let ptr = Displays.pointer
            if let off = CaptureGeometry.offTarget(events, stack: stack, pointer: (Double(ptr.x), Double(ptr.y))) {
                let blocker = off.blocker?.owner ?? "another window or desktop"
                return ToolExecutionResult(
                    ok: false,
                    errorCode: "click_occluded",
                    detail: "Refused drag: target window is covered by \(blocker).",
                    via: "window-stack-guard",
                    planned: events
                )
            }
        }
        let way = coordLabel ?? "\(a.x),\(a.y) -> \(b.x),\(b.y)"
        if !dryRun { CtrlLogger.shared.info("pointer", "drag(\(way)) goes from \(a.x),\(a.y) to \(b.x),\(b.y) on the screen") }
        return runEvents(events, label: "drag(\(way))")
    }

    // MARK: - Keyboard Actions

    public func keyChord(_ combo: String, repeatCount: Int = 1) -> ToolExecutionResult {
        guard let keys = Keys.parseCombo(combo) else {
            return ToolExecutionResult(ok: false, errorCode: "invalid_key_chord", detail: "Unknown key chord: '\(combo)'", via: "none")
        }
        if Keys.isRefusedSessionChord(currentHeld.keys + keys) {
            return ToolExecutionResult(
                ok: false,
                errorCode: "refused_chord",
                detail: "Refused system session chord (lock / log out / Force Quit): '\(combo)'",
                via: "none"
            )
        }
        let count = min(max(1, repeatCount), 20)
        if count == 1 {
            let events = EventPlanner.pressKeys(keys, held: currentHeld)
            return runEvents(events, label: "key_chord(\(combo))")
        }
        var allPlanned: [OSEvent] = []
        for i in 0..<count {
            if isCancelled {
                return ToolExecutionResult(
                    ok: false,
                    errorCode: "cancelled",
                    detail: "Cancelled after \(i)/\(count) presses of '\(combo)'",
                    via: "cancelled",
                    planned: allPlanned
                )
            }
            let events = EventPlanner.pressKeys(keys, held: currentHeld)
            allPlanned.append(contentsOf: events)
            let res = runEvents(events, label: "key_chord(\(combo) x\(count))")
            if !res.ok { return res }
            if !dryRun && i + 1 < count { usleep(25_000) }
        }
        return ToolExecutionResult(
            ok: true,
            detail: dryRun ? "Dry-run: key_chord(\(combo) x\(count))" : "Executed key_chord(\(combo) x\(count))",
            via: dryRun ? "dry-run" : "hid-events",
            planned: allPlanned
        )
    }

    public func typeText(_ text: String) -> ToolExecutionResult {
        if !dryRun && Self.shouldUsePasteForText(text) {
            injected.begin()
            defer { injected.end() }
            do {
                let planned = try pastePreservingClipboard(text, verifyNode: nil, matchSuffixOnly: false)
                return ToolExecutionResult(
                    ok: true,
                    detail: "Pasted \(text.count) chars (unverified; focus target had no AX handle)",
                    via: "hid-paste-unverified",
                    planned: planned
                )
            } catch {
                return ToolExecutionResult(ok: false, errorCode: "post_failed", detail: "\(error)", via: "hid-paste")
            }
        }
        let events = EventPlanner.typeUnicode(text, held: currentHeld)
        return runEvents(events, label: "type_text(\(text.count) chars)")
    }

    private static func shouldUsePasteForText(_ text: String) -> Bool {
        text.count > 60 || text.unicodeScalars.contains { $0 == "\n" || $0 == "\r" }
    }

    /// Pastes `text` via `NSPasteboard.general` + `⌘V` while saving and restoring the user's
    /// previous clipboard contents. Waits until `verifyNode` reflects the pasted text (up to 250 ms)
    /// — or 220 ms when no AX node is available — so slow Electron apps never read the restored old clipboard.
    private func pastePreservingClipboard(
        _ text: String,
        verifyNode: AXNode? = nil,
        matchSuffixOnly: Bool = false
    ) throws -> [OSEvent] {
        let pb = NSPasteboard.general
        let savedItems: [[(NSPasteboard.PasteboardType, Data)]] = (pb.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in
                item.data(forType: type).map { (type, $0) }
            }
        }
        pb.clearContents()
        pb.setString(text, forType: .string)

        let pasteEvents = EventPlanner.pressKeys(["cmd", "v"], held: currentHeld)
        try postAll(pasteEvents, to: .system)

        if let node = verifyNode {
            // Poll up to 250 ms for the field to actually receive the pasted text before restoring clipboard.
            var arrived = false
            for _ in 0..<12 {
                usleep(20_000)
                if let actual = Self.readFieldText(node: node) {
                    let ok = matchSuffixOnly
                        ? Self.valueEndsWithExpected(actual: actual, expected: text)
                        : Self.valueMatchesExpected(actual: actual, expected: text)
                    if ok {
                        arrived = true
                        break
                    }
                }
            }
            if !arrived {
                usleep(40_000)
            }
        } else {
            // No AX handle to verify arrival; wait 220 ms so slow Electron apps finish reading the clipboard.
            usleep(220_000)
        }

        // Restore previous clipboard only if nothing else replaced it while pasting.
        if pb.string(forType: .string) == text {
            pb.clearContents()
            if !savedItems.isEmpty {
                let restored: [NSPasteboardItem] = savedItems.compactMap { pairs in
                    guard !pairs.isEmpty else { return nil }
                    let item = NSPasteboardItem()
                    for (t, d) in pairs { item.setData(d, forType: t) }
                    return item
                }
                if !restored.isEmpty {
                    _ = pb.writeObjects(restored)
                }
            }
        }
        return pasteEvents
    }

    // MARK: - OS-Native App / URL / Clipboard

    public func openApp(_ name: String, activate: Bool = true) -> ToolExecutionResult {
        let fm = FileManager.default
        let isFolder: (String) -> Bool = { p in
            var dir: ObjCBool = false
            return fm.fileExists(atPath: p, isDirectory: &dir) && dir.boolValue && !NSWorkspace.shared.isFilePackage(atPath: p)
        }
        let target: OpenTarget? =
            OpenTarget.resolve(
                name,
                home: fm.homeDirectoryForCurrentUser.path,
                isFolder: isFolder,
                list: { (try? fm.contentsOfDirectory(atPath: $0)) ?? [] }
            )
            ?? (!name.hasPrefix("/") && !name.hasPrefix("~") ? Apps.find(name)?.bundleURL.map { .app(path: $0.path) } : nil)
            ?? ApplicationNames.installed(name)

        guard let target else {
            return ToolExecutionResult(ok: false, errorCode: "open_not_found", detail: "Could not find app or folder '\(name)'", via: "none")
        }
        if dryRun {
            return ToolExecutionResult(ok: true, detail: "Dry-run: would open \(target)", via: "dry-run")
        }
        return launchTarget(target, activate: activate)
    }

    /// Opens a file or folder in `app`, or in the app macOS opens it with.
    public func openFile(_ rawPath: String, app: String?, excludedBundleIDs: [String]) -> ToolExecutionResult {
        let path = ((rawPath.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath as NSString).standardizingPath
        guard path.hasPrefix("/") else {
            return ToolExecutionResult(ok: false, errorCode: "open_not_found", detail: "Give the full path of '\(rawPath)'.", via: "none")
        }
        let file = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: path) else {
            return ToolExecutionResult(ok: false, errorCode: "open_not_found", detail: "There is no \(path)", via: "none")
        }
        let opener: URL
        if let app {
            guard let found = Self.application(app) else {
                return ToolExecutionResult(ok: false, errorCode: "open_not_found", detail: "Could not find app '\(app)'", via: "none")
            }
            opener = found
        } else if path.lowercased().hasSuffix(".app") {
            opener = file
        } else {
            guard let usual = NSWorkspace.shared.urlForApplication(toOpen: file) else {
                return ToolExecutionResult(ok: false, errorCode: "open_failed", detail: "No app is set to open \(path). Name one with app.", via: "none")
            }
            opener = usual
        }
        let name = opener.deletingPathExtension().lastPathComponent
        if SafetyGate.isExcluded(bundleID: Bundle(url: opener)?.bundleIdentifier, appName: name, excludedBundleIDs: excludedBundleIDs) {
            return ToolExecutionResult(ok: false, errorCode: "safety_denied", detail: "\(path) would open in \(name), which is in Excluded Apps.", via: "none")
        }
        let target: OpenTarget = opener == file ? .app(path: path) : .file(path: path, app: opener.path)
        if dryRun {
            return ToolExecutionResult(ok: true, detail: "Dry-run: would open \(target)", via: "dry-run")
        }
        return launchTarget(target, activate: true)
    }

    private static func application(_ name: String) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let listed = OpenTarget.resolve(
            name, home: home, isFolder: { _ in false },
            list: { (try? FileManager.default.contentsOfDirectory(atPath: $0)) ?? [] }
        )
        if case .app(let path)? = listed ?? ApplicationNames.installed(name) { return URL(fileURLWithPath: path) }
        return Apps.find(name)?.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: name)
    }

    public func openURL(_ rawURL: String, activate: Bool = true) -> ToolExecutionResult {
        let url: URL
        do {
            guard let parsed = try OpenTarget.linkURL(rawURL) else {
                return ToolExecutionResult(ok: false, errorCode: "open_invalid_url", detail: "URL must start with http:, https:, or mailto:", via: "none")
            }
            url = parsed
        } catch let e as OpenTarget.LinkError {
            return ToolExecutionResult(ok: false, errorCode: e.rawValue, detail: "Refused URL '\(rawURL)': \(e.rawValue)", via: "none")
        } catch {
            return ToolExecutionResult(ok: false, errorCode: "open_invalid_url", detail: "\(error)", via: "none")
        }
        if dryRun {
            return ToolExecutionResult(ok: true, detail: "Dry-run: would open URL \(url.absoluteString)", via: "dry-run")
        }
        return launchTarget(.link(url: url), activate: activate)
    }

    public static var defaultCaptureDirectoryURL: URL {
        URL(fileURLWithPath: "/tmp/ctrl-captures", isDirectory: true)
    }

    /// Saves lossless PNG bytes to `/tmp/ctrl-captures/cap-<timestamp>-<hex>.png` and verifies it exists on disk.
    public static func saveCapturedPNG(
        _ pngData: Data,
        directory: URL = defaultCaptureDirectoryURL,
        prefix: String = "cap"
    ) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let rand = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(6).lowercased()
        let fileURL = directory.appendingPathComponent("\(prefix)-\(f.string(from: Date()))-\(rand).png")
        try pngData.write(to: fileURL, options: .atomic)
        guard fm.fileExists(atPath: fileURL.path) else {
            throw CaptureError.captureFailed("Saved PNG file vanished after write: \(fileURL.path)")
        }
        return fileURL
    }

    public func readClipboard() -> ToolExecutionResult {
        let pb = NSPasteboard.general
        let text = pb.string(forType: .string) ?? ""
        let types = pb.types ?? []
        let hasImage = types.contains(.png) || types.contains(.tiff)
        let detail = hasImage && text.isEmpty
            ? "Clipboard contains an image (no plain text)"
            : "Read \(text.count) chars from clipboard\(hasImage ? " (clipboard also holds an image)" : "")"
        return ToolExecutionResult(
            ok: true,
            detail: detail,
            via: "nspasteboard",
            data: ["text": text, "has_image": hasImage ? "true" : "false"]
        )
    }

    public func setClipboard(_ text: String) -> ToolExecutionResult {
        if dryRun {
            return ToolExecutionResult(ok: true, detail: "Dry-run: would write \(text.count) chars to clipboard", via: "dry-run")
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        let ok = pb.setString(text, forType: .string)
        return ToolExecutionResult(
            ok: ok,
            errorCode: ok ? nil : "clipboard_write_failed",
            detail: ok ? "Wrote \(text.count) chars to clipboard" : "Failed to write to clipboard",
            via: "nspasteboard"
        )
    }

    /// Writes PNG (and TIFF fallback for native AppKit apps) onto `NSPasteboard.general` so `⌘V` attaches
    /// the image cleanly in Antigravity, Claude, Slack, Mail, Notes, and Messages.
    public func writeClipboardImage(pngData: Data) -> ToolExecutionResult {
        guard !pngData.isEmpty else {
            return ToolExecutionResult(ok: false, errorCode: "empty_image", detail: "Cannot write empty PNG data to clipboard.", via: "none")
        }
        if dryRun {
            return ToolExecutionResult(ok: true, detail: "Dry-run: would copy PNG image (\(pngData.count) bytes) to clipboard", via: "dry-run")
        }
        let pb = NSPasteboard.general
        pb.clearContents()
        let item = NSPasteboardItem()
        item.setData(pngData, forType: .png)
        if let nsImg = NSImage(data: pngData), let tiff = nsImg.tiffRepresentation {
            item.setData(tiff, forType: .tiff)
        }
        let ok = pb.writeObjects([item])
        return ToolExecutionResult(
            ok: ok,
            errorCode: ok ? nil : "clipboard_write_failed",
            detail: ok ? "Copied PNG image (\(pngData.count) bytes) to clipboard" : "Failed to write PNG image to clipboard",
            via: "nspasteboard-image",
            data: ["bytes": "\(pngData.count)"]
        )
    }

    /// Loads an image file from disk (PNG, JPEG, TIFF, WebP, HEIC), converts to PNG if needed, and places it on the clipboard.
    public func writeClipboardImageFile(atPath rawPath: String) -> ToolExecutionResult {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ToolExecutionResult(ok: false, errorCode: "invalid_arguments", detail: "clipboard(action=\"write_image\") requires a non-empty path.", via: "none")
        }
        let expanded = URL(fileURLWithPath: (trimmed as NSString).expandingTildeInPath).standardizedFileURL.path
        guard FileManager.default.fileExists(atPath: expanded) else {
            return ToolExecutionResult(ok: false, errorCode: "file_not_found", detail: "Image file not found: \(expanded)", via: "none")
        }
        guard let rawData = try? Data(contentsOf: URL(fileURLWithPath: expanded)), !rawData.isEmpty else {
            return ToolExecutionResult(ok: false, errorCode: "file_unreadable", detail: "Could not read image file: \(expanded)", via: "none")
        }
        // Validate it is actually a decodable image and normalize to PNG so Electron/WebKit apps accept it reliably.
        guard let src = CGImageSourceCreateWithData(rawData as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
              let pngData = ScreenCapturer.encodePNG(cg) else {
            return ToolExecutionResult(ok: false, errorCode: "invalid_image", detail: "File is not a valid image: \(expanded)", via: "none")
        }
        var res = writeClipboardImage(pngData: pngData)
        res.data["path"] = expanded
        res.data["width"] = "\(cg.width)"
        res.data["height"] = "\(cg.height)"
        return res
    }

    public func releaseAll() {
        lock.lock()
        var h = held
        let evs = EventPlanner.releaseAll(&h)
        held = h
        lock.unlock()
        guard !dryRun else { return }
        for e in evs {
            try? poster.post(e, to: .system)
        }
    }

    // MARK: - Internals

    private var currentHeld: HeldState {
        lock.lock()
        defer { lock.unlock() }
        return held
    }

    private func runEvents(_ events: [OSEvent], label: String) -> ToolExecutionResult {
        if dryRun {
            for e in events { try? poster.post(e, to: .system) }
            return ToolExecutionResult(ok: true, detail: "Dry-run: \(label)", via: "dry-run", planned: events)
        }
        injected.begin()
        defer { injected.end() }
        do {
            try postAll(events, to: .system)
            return ToolExecutionResult(ok: true, detail: label, via: "hid-events", planned: events)
        } catch {
            return ToolExecutionResult(ok: false, errorCode: "post_failed", detail: "\(error)", via: "hid-events", planned: events)
        }
    }

    private func postAll(_ events: [OSEvent], to target: PostTarget) throws {
        do {
            for e in events {
                try poster.post(e, to: target)
                lock.lock()
                switch e.kind {
                case .keyDown:
                    if let key = e.key, !held.keys.contains(key) { held.keys.append(key) }
                case .keyUp:
                    held.keys.removeAll { $0 == e.key }
                case .mouseDown:
                    held.button = e.button
                case .mouseUp:
                    held.button = nil
                default:
                    break
                }
                lock.unlock()
            }
        } catch {
            releaseAll()
            throw error
        }
    }

    /// macOS reports back once the app has started, which can take a while the first time.
    private func waitForOpening(_ target: OpenTarget, _ done: DispatchSemaphore) -> ToolExecutionResult? {
        let deadline = Date().addingTimeInterval(30)
        while done.wait(timeout: .now() + 0.05) == .timedOut {
            if isCancelled {
                return ToolExecutionResult(ok: false, errorCode: "cancelled", detail: "Cancelled by user while opening \(target)", via: "cancelled")
            }
            if Date() > deadline {
                let detail = "\(target) has not finished opening after 30 seconds. macOS may be asking the user something."
                return ToolExecutionResult(ok: false, errorCode: "open_timeout", detail: detail, via: "nsworkspace")
            }
        }
        return nil
    }

    private func launchTarget(_ target: OpenTarget, activate: Bool) -> ToolExecutionResult {
        let ws = NSWorkspace.shared
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = activate
        let done = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var error: Error? }
        let box = Box()

        switch target {
        case .link(let url):
            ws.open(url, configuration: cfg) { _, e in
                box.error = e
                done.signal()
            }
        case .app(let path), .file(_, let path):
            let appURL = URL(fileURLWithPath: path)
            let expectedBundleID = Bundle(url: appURL)?.bundleIdentifier?.lowercased()
            let wasAlreadyFront = expectedBundleID != nil &&
                NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased() == expectedBundleID
            let finished: @Sendable (NSRunningApplication?, (any Error)?) -> Void = { _, e in
                box.error = e
                done.signal()
            }
            if case .file(let file, _) = target {
                ws.open([URL(fileURLWithPath: file)], withApplicationAt: appURL, configuration: cfg, completionHandler: finished)
            } else {
                ws.openApplication(at: appURL, configuration: cfg, completionHandler: finished)
            }
            if let unfinished = waitForOpening(target, done) { return unfinished }
            if let err = box.error {
                return ToolExecutionResult(ok: false, errorCode: "open_failed", detail: err.localizedDescription, via: "nsworkspace")
            }
            // Wait briefly for macOS app activation / Space switch to settle before the next AX capture runs.
            if activate && !wasAlreadyFront, let expectedBundleID {
                for _ in 0..<12 {
                    if NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased() == expectedBundleID {
                        usleep(120_000)
                        break
                    }
                    usleep(25_000)
                }
            }
            return ToolExecutionResult(ok: true, detail: "Opened \(target)", via: "nsworkspace")
        case .folder(let path):
            guard let finder = ws.urlForApplication(withBundleIdentifier: "com.apple.finder") else {
                return ToolExecutionResult(ok: false, errorCode: "open_failed", detail: "Finder unavailable", via: "nsworkspace")
            }
            ws.open([URL(fileURLWithPath: path, isDirectory: true)], withApplicationAt: finder, configuration: cfg) { _, e in
                box.error = e
                done.signal()
            }
        }
        if let unfinished = waitForOpening(target, done) { return unfinished }
        if let err = box.error {
            return ToolExecutionResult(ok: false, errorCode: "open_failed", detail: err.localizedDescription, via: "nsworkspace")
        }
        return ToolExecutionResult(ok: true, detail: "Opened \(target)", via: "nsworkspace")
    }
}
