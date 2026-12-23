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

    /// Press a previously listed AX element after verifying it has not shifted or vanished.
    public func axPress(entry: ElementEntry<AXNode>) -> ToolExecutionResult {
        if let reason = ElementCheck.changed(entry.snapshot, AXSearch.snapshot(entry.ref)) {
            return ToolExecutionResult(
                ok: false,
                errorCode: "stale_target",
                detail: "Element #\(entry.info.n ?? 0) is stale: \(reason)",
                via: "none"
            )
        }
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
                let postCheck = ElementCheck.changed(entry.snapshot, AXSearch.snapshot(entry.ref))
                return ToolExecutionResult(
                    ok: true,
                    detail: postCheck != nil
                        ? "Pressed #\(entry.info.n ?? 0) '\(entry.info.displayName)' (UI changed: \(postCheck!))"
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
        if let reason = ElementCheck.changed(entry.snapshot, AXSearch.snapshot(entry.ref)) {
            return ToolExecutionResult(
                ok: false,
                errorCode: "stale_target",
                detail: "Element #\(entry.info.n ?? 0) is stale: \(reason)",
                via: "none"
            )
        }
        let isAppend = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "append"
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
            guard let center = entry.snapshot.center else {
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
                    if via == "ax-set-value", let center = entry.snapshot.center {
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

    /// Reads the current text content of an AX field: prefers `AXValue`, falling back to child
    /// `AXStaticText` values for Electron/Chromium `contenteditable` editors whose root `AXValue` is nil.
    private static func readFieldText(node: AXNode) -> String? {
        if let v = node.value {
            return v
        }
        var parts: [String] = []
        var stack: [(AXNode, Int)] = node.children.prefix(16).reversed().map { ($0, 1) }
        var visited = 0
        while let (cur, depth) = stack.popLast(), visited < 64 {
            visited += 1
            if cur.role == "AXStaticText", let v = cur.value {
                parts.append(v)
            } else if depth < 4 {
                stack.append(contentsOf: cur.children.prefix(16).reversed().map { ($0, depth + 1) })
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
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
        return clickGlobal(gx: pt.x, gy: pt.y, button: button, count: count, targetPID: targetPID, coordLabel: "(\(Int(nx)),\(Int(ny)))")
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
        return clickGlobal(gx: pt.x, gy: pt.y, button: button, count: count, targetPID: targetPID, coordLabel: "(\(Int(px))px,\(Int(py))px)")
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
        if !dryRun, let pid = targetPID {
            let stack = Apps.windowStack(targetPID: pid)
            let ptr = Displays.pointer
            if let off = CaptureGeometry.offTarget(events, stack: stack, pointer: (Double(ptr.x), Double(ptr.y))) {
                let blocker = off.blocker?.owner ?? "another window or desktop"
                return ToolExecutionResult(
                    ok: false,
                    errorCode: "click_occluded",
                    detail: "Refused click at (\(Int(gx)),\(Int(gy))): target window is covered by \(blocker).",
                    via: "window-stack-guard",
                    planned: events
                )
            }
        }
        let label = "click(\(coordLabel ?? "\(gx),\(gy)") -> \(gx),\(gy))"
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
        return dragGlobal(from: a, to: b, targetPID: targetPID, coordLabel: "(\(Int(from.nx)),\(Int(from.ny)) -> \(Int(to.nx)),\(Int(to.ny)))")
    }

    public func dragPixel(
        from: (px: Double, py: Double),
        to: (px: Double, py: Double),
        mapping: Mapping,
        targetPID: pid_t? = nil
    ) -> ToolExecutionResult {
        let a = mapping.toGlobal(from.px, from.py)
        let b = mapping.toGlobal(to.px, to.py)
        return dragGlobal(from: a, to: b, targetPID: targetPID, coordLabel: "(\(Int(from.px))px,\(Int(from.py))px -> \(Int(to.px))px,\(Int(to.py))px)")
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
        return runEvents(events, label: "drag(\(coordLabel ?? "\(a.x),\(a.y) -> \(b.x),\(b.y)"))")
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

    public func readClipboard() -> ToolExecutionResult {
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        return ToolExecutionResult(ok: true, detail: "Read \(text.count) chars from clipboard", via: "nspasteboard", data: ["text": text])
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
        case .app(let path):
            let appURL = URL(fileURLWithPath: path)
            let expectedBundleID = Bundle(url: appURL)?.bundleIdentifier?.lowercased()
            let wasAlreadyFront = expectedBundleID != nil &&
                NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased() == expectedBundleID
            ws.openApplication(at: appURL, configuration: cfg) { _, e in
                box.error = e
                done.signal()
            }
            if done.wait(timeout: .now() + 5) == .timedOut {
                return ToolExecutionResult(ok: false, errorCode: "open_timeout", detail: "Timed out opening \(target)", via: "nsworkspace")
            }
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
        if done.wait(timeout: .now() + 5) == .timedOut {
            return ToolExecutionResult(ok: false, errorCode: "open_timeout", detail: "Timed out opening \(target)", via: "nsworkspace")
        }
        if let err = box.error {
            return ToolExecutionResult(ok: false, errorCode: "open_failed", detail: err.localizedDescription, via: "nsworkspace")
        }
        return ToolExecutionResult(ok: true, detail: "Opened \(target)", via: "nsworkspace")
    }
}
