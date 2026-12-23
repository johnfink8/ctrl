import AppKit
import ApplicationServices
import CtrlCore
import Foundation

public struct BrowserActionResult: Equatable, Sendable {
    public var ok: Bool
    public var app: String
    public var output: String
    public var pageURL: String?
    public var error: String?
    public var truncated: Bool
    public var truncationReason: String?

    public init(
        ok: Bool,
        app: String,
        output: String,
        pageURL: String? = nil,
        error: String? = nil,
        truncated: Bool = false,
        truncationReason: String? = nil
    ) {
        self.ok = ok
        self.app = app
        self.output = output
        self.pageURL = pageURL
        self.error = error
        self.truncated = truncated
        self.truncationReason = truncationReason
    }
}

/// Native macOS web browser hooks (`browser` tool):
/// - Tab listing, switching, and closing via fixed, non-interpolated AppleScript templates
///   (passing dynamic arguments strictly through `osascript` argv — never string interpolation)
///   for Safari, Google Chrome, Arc, Brave Browser, and Microsoft Edge.
/// - Native `readPage` via macOS Accessibility (`AXWebArea`) that extracts headings, tabs, links,
///   buttons, and readable page text across ALL browsers (including Firefox) and Electron webviews
///   with zero browser developer flags or extensions.
public enum BrowserInspector {
    public enum BrowserKind: String, Equatable, Sendable {
        case safari
        case chrome
        case arc
        case brave
        case edge

        public var appName: String {
            switch self {
            case .safari: return "Safari"
            case .chrome: return "Google Chrome"
            case .arc: return "Arc"
            case .brave: return "Brave Browser"
            case .edge: return "Microsoft Edge"
            }
        }

        public var bundleID: String {
            switch self {
            case .safari: return "com.apple.Safari"
            case .chrome: return "com.google.Chrome"
            case .arc: return "company.thebrowser.Browser"
            case .brave: return "com.brave.Browser"
            case .edge: return "com.microsoft.edgemac"
            }
        }

        public var isChromium: Bool {
            self == .chrome || self == .brave || self == .edge
        }
    }

    public static func resolveBrowserKind(_ raw: String?) -> BrowserKind? {
        let q = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty || q == "frontmost" || q == "active" || q == "current" {
            let own = ProcessInfo.processInfo.processIdentifier
            if let front = Apps.frontmost, front.processIdentifier != own {
                return matchBrowserKind(
                    bundle: front.bundleIdentifier?.lowercased() ?? "",
                    name: front.localizedName?.lowercased() ?? ""
                )
            }
            return nil
        }
        return matchBrowserKind(bundle: q, name: q)
    }

    public static func matchBrowserKind(bundle: String, name: String) -> BrowserKind? {
        if bundle == "com.apple.safari" || name == "safari" { return .safari }
        if bundle == "com.google.chrome" || bundle == "com.google.chrome.canary"
            || name == "chrome" || name == "google chrome" { return .chrome }
        if bundle == "company.thebrowser.browser" || name == "arc" { return .arc }
        if bundle == "com.brave.browser" || name == "brave" || name == "brave browser" { return .brave }
        if bundle == "com.microsoft.edgemac" || name == "edge" || name == "microsoft edge" { return .edge }
        return nil
    }

    public static func findRunningBrowserApp(_ raw: String?) -> NSRunningApplication? {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || ["frontmost", "active", "current"].contains(trimmed.lowercased()) {
            let own = ProcessInfo.processInfo.processIdentifier
            return Apps.frontmost.flatMap { $0.processIdentifier == own ? nil : $0 }
        }
        if let exact = Apps.find(trimmed) { return exact }
        if let kind = resolveBrowserKind(trimmed) {
            return Apps.find(kind.bundleID) ?? Apps.find(kind.appName)
        }
        if trimmed.lowercased() == "firefox" {
            return Apps.find("org.mozilla.firefox") ?? Apps.find("Firefox")
        }
        return nil
    }

    // MARK: - Tab Management (AppleScript with argv, zero interpolation)

    public static func listTabs(app rawApp: String?, timeoutSeconds: TimeInterval = 4.0) -> BrowserActionResult {
        guard let kind = resolveBrowserKind(rawApp) else {
            return unsupportedBrowserError(rawApp: rawApp, action: "tabs")
        }
        let script: String
        switch kind {
        case .safari:
            script = """
            tell application "Safari"
                if not running then return "ERR:Safari is not running."
                if (count of windows) is 0 then return "ERR:Safari has no open windows."
                set outLines to {}
                set curTab to current tab of front window
                set end of outLines to "Active tab: " & (name of curTab) & " — " & (URL of curTab)
                set totalTabs to count of tabs of front window
                set tabIdx to 0
                repeat with t in tabs of front window
                    set tabIdx to tabIdx + 1
                    if tabIdx > 30 then
                        set end of outLines to ("  ... (truncated: showing first 30 of " & totalTabs & " tabs)")
                        exit repeat
                    end if
                    set end of outLines to ("  [" & tabIdx & "] " & (name of t) & " — " & (URL of t))
                end repeat
                set AppleScript's text item delimiters to linefeed
                return outLines as text
            end tell
            """
        case .chrome, .brave, .edge, .arc:
            script = """
            tell application "\(kind.appName)"
                if not running then return "ERR:\(kind.appName) is not running."
                if (count of windows) is 0 then return "ERR:\(kind.appName) has no open windows."
                set outLines to {}
                set curTab to active tab of front window
                set end of outLines to "Active tab: " & (title of curTab) & " — " & (URL of curTab)
                set totalTabs to count of tabs of front window
                set tabIdx to 0
                repeat with t in tabs of front window
                    set tabIdx to tabIdx + 1
                    if tabIdx > 30 then
                        set end of outLines to ("  ... (truncated: showing first 30 of " & totalTabs & " tabs)")
                        exit repeat
                    end if
                    set end of outLines to ("  [" & tabIdx & "] " & (title of t) & " — " & (URL of t))
                end repeat
                set AppleScript's text item delimiters to linefeed
                return outLines as text
            end tell
            """
        }
        var res = runTabScript(script, argv: [], appName: kind.appName, timeoutSeconds: timeoutSeconds)
        if res.output.contains("truncated: showing first 30") {
            res.truncated = true
            res.truncationReason = "tab cap (30)"
        }
        return res
    }

    public static func switchTab(
        app rawApp: String?,
        tabIndex: Int?,
        titleContains: String?,
        dryRun: Bool = false,
        timeoutSeconds: TimeInterval = 4.0
    ) -> BrowserActionResult {
        guard let kind = resolveBrowserKind(rawApp) else {
            return unsupportedBrowserError(rawApp: rawApp, action: "switch_tab")
        }
        let needle = (titleContains ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard (tabIndex ?? 0) > 0 || !needle.isEmpty else {
            return BrowserActionResult(
                ok: false,
                app: kind.appName,
                output: "",
                error: "switch_tab requires either tab_index (1-based) or title_contains."
            )
        }
        if dryRun {
            return BrowserActionResult(
                ok: true,
                app: kind.appName,
                output: "Dry-run: would switch tab in \(kind.appName) (index=\(tabIndex.map(String.init) ?? "nil"), match=\"\(needle)\")"
            )
        }
        let idxArg = String(max(0, tabIndex ?? 0))
        let script = switchTabScript(for: kind)
        return runTabScript(script, argv: [idxArg, needle], appName: kind.appName, timeoutSeconds: timeoutSeconds)
    }

    public static func closeTab(
        app rawApp: String?,
        tabIndex: Int?,
        titleContains: String?,
        dryRun: Bool = false,
        timeoutSeconds: TimeInterval = 4.0
    ) -> BrowserActionResult {
        guard let kind = resolveBrowserKind(rawApp) else {
            return unsupportedBrowserError(rawApp: rawApp, action: "close_tab")
        }
        // #16: Refuse invalid 0/negative tab_index instead of silently closing the user's active tab!
        if let idx = tabIndex, idx < 1 {
            return BrowserActionResult(
                ok: false,
                app: kind.appName,
                output: "",
                error: "close_tab requires tab_index >= 1 (1-based); got \(idx). Omit both tab_index and title_contains to close the active tab."
            )
        }
        let needle = (titleContains ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if dryRun {
            return BrowserActionResult(
                ok: true,
                app: kind.appName,
                output: "Dry-run: would close tab in \(kind.appName) (index=\(tabIndex.map(String.init) ?? "active"), match=\"\(needle)\")"
            )
        }
        let idxArg = String(tabIndex ?? 0)
        let script = closeTabScript(for: kind)
        return runTabScript(script, argv: [idxArg, needle], appName: kind.appName, timeoutSeconds: timeoutSeconds)
    }

    private static func switchTabScript(for kind: BrowserKind) -> String {
        switch kind {
        case .safari:
            return """
            on run argv
                set targetIdx to (item 1 of argv) as integer
                set needle to (item 2 of argv) as text
                tell application "Safari"
                    if not running then return "ERR:Safari is not running."
                    if (count of windows) is 0 then return "ERR:Safari has no open windows."
                    if targetIdx > 0 then
                        set w to front window
                        if targetIdx > (count of tabs of w) then return "ERR:Tab index out of range."
                        set t to tab targetIdx of w
                        set current tab of w to t
                        activate
                        return "Switched to [" & targetIdx & "] " & (name of t) & " — " & (URL of t)
                    end if
                    repeat with w in windows
                        set tabIdx to 0
                        repeat with t in tabs of w
                            set tabIdx to tabIdx + 1
                            set tName to (name of t) as text
                            set tURL to ""
                            try
                                set tURL to (URL of t) as text
                            end try
                            ignoring case
                                if (tName contains needle) or (tURL contains needle) then
                                    set current tab of w to t
                                    set index of w to 1
                                    activate
                                    return "Switched to [" & tabIdx & "] " & tName & " — " & tURL
                                end if
                            end ignoring
                        end repeat
                    end repeat
                    return "ERR:No Safari tab matching '" & needle & "'."
                end tell
            end run
            """
        case .chrome, .brave, .edge:
            return """
            on run argv
                set targetIdx to (item 1 of argv) as integer
                set needle to (item 2 of argv) as text
                tell application "\(kind.appName)"
                    if not running then return "ERR:\(kind.appName) is not running."
                    if (count of windows) is 0 then return "ERR:\(kind.appName) has no open windows."
                    if targetIdx > 0 then
                        set w to front window
                        if targetIdx > (count of tabs of w) then return "ERR:Tab index out of range."
                        set active tab index of w to targetIdx
                        set t to active tab of w
                        activate
                        return "Switched to [" & targetIdx & "] " & (title of t) & " — " & (URL of t)
                    end if
                    repeat with w in windows
                        set tabIdx to 0
                        repeat with t in tabs of w
                            set tabIdx to tabIdx + 1
                            set tTitle to (title of t) as text
                            set tURL to ""
                            try
                                set tURL to (URL of t) as text
                            end try
                            ignoring case
                                if (tTitle contains needle) or (tURL contains needle) then
                                    set active tab index of w to tabIdx
                                    set index of w to 1
                                    activate
                                    return "Switched to [" & tabIdx & "] " & tTitle & " — " & tURL
                                end if
                            end ignoring
                        end repeat
                    end repeat
                    return "ERR:No \(kind.appName) tab matching '" & needle & "'."
                end tell
            end run
            """
        case .arc:
            return """
            on run argv
                set targetIdx to (item 1 of argv) as integer
                set needle to (item 2 of argv) as text
                tell application "Arc"
                    if not running then return "ERR:Arc is not running."
                    if (count of windows) is 0 then return "ERR:Arc has no open windows."
                    if targetIdx > 0 then
                        set w to front window
                        if targetIdx > (count of tabs of w) then return "ERR:Tab index out of range."
                        set t to tab targetIdx of w
                        tell t to select
                        activate
                        return "Switched to [" & targetIdx & "] " & (title of t) & " — " & (URL of t)
                    end if
                    repeat with w in windows
                        set tabIdx to 0
                        repeat with t in tabs of w
                            set tabIdx to tabIdx + 1
                            set tTitle to (title of t) as text
                            set tURL to ""
                            try
                                set tURL to (URL of t) as text
                            end try
                            ignoring case
                                if (tTitle contains needle) or (tURL contains needle) then
                                    tell t to select
                                    activate
                                    return "Switched to [" & tabIdx & "] " & tTitle & " — " & tURL
                                end if
                            end ignoring
                        end repeat
                    end repeat
                    return "ERR:No Arc tab matching '" & needle & "'."
                end tell
            end run
            """
        }
    }

    private static func closeTabScript(for kind: BrowserKind) -> String {
        switch kind {
        case .safari:
            return """
            on run argv
                set targetIdx to (item 1 of argv) as integer
                set needle to (item 2 of argv) as text
                tell application "Safari"
                    if not running then return "ERR:Safari is not running."
                    if (count of windows) is 0 then return "ERR:Safari has no open windows."
                    set w to front window
                    if targetIdx > 0 then
                        if targetIdx > (count of tabs of w) then return "ERR:Tab index out of range."
                        set t to tab targetIdx of w
                        set label to (name of t) as text
                        close t
                        return "Closed tab [" & targetIdx & "] " & label
                    else if needle is "" then
                        set t to current tab of w
                        set label to (name of t) as text
                        close t
                        return "Closed active tab: " & label
                    end if
                    repeat with t in tabs of w
                        set tName to (name of t) as text
                        set tURL to ""
                        try
                            set tURL to (URL of t) as text
                        end try
                        ignoring case
                            if (tName contains needle) or (tURL contains needle) then
                                close t
                                return "Closed tab: " & tName
                            end if
                        end ignoring
                    end repeat
                    return "ERR:No Safari tab matching '" & needle & "'."
                end tell
            end run
            """
        case .chrome, .brave, .edge, .arc:
            return """
            on run argv
                set targetIdx to (item 1 of argv) as integer
                set needle to (item 2 of argv) as text
                tell application "\(kind.appName)"
                    if not running then return "ERR:\(kind.appName) is not running."
                    if (count of windows) is 0 then return "ERR:\(kind.appName) has no open windows."
                    set w to front window
                    if targetIdx > 0 then
                        if targetIdx > (count of tabs of w) then return "ERR:Tab index out of range."
                        set t to tab targetIdx of w
                        set label to (title of t) as text
                        close t
                        return "Closed tab [" & targetIdx & "] " & label
                    else if needle is "" then
                        set t to active tab of w
                        set label to (title of t) as text
                        close t
                        return "Closed active tab: " & label
                    end if
                    repeat with t in tabs of w
                        set tTitle to (title of t) as text
                        set tURL to ""
                        try
                            set tURL to (URL of t) as text
                        end try
                        ignoring case
                            if (tTitle contains needle) or (tURL contains needle) then
                                close t
                                return "Closed tab: " & tTitle
                            end if
                        end ignoring
                    end repeat
                    return "ERR:No \(kind.appName) tab matching '" & needle & "'."
                end tell
            end run
            """
        }
    }

    private static func runTabScript(
        _ source: String,
        argv: [String],
        appName: String,
        timeoutSeconds: TimeInterval
    ) -> BrowserActionResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", source, "--"] + argv
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            return BrowserActionResult(ok: false, app: appName, output: "", error: "Failed to run osascript: \(error.localizedDescription)")
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while proc.isRunning && Date() < deadline {
            usleep(10_000)
        }
        if proc.isRunning {
            proc.terminate()
            return BrowserActionResult(ok: false, app: appName, output: "", error: "Browser action on '\(appName)' timed out after \(timeoutSeconds)s")
        }

        let stdout = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stderr = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard proc.terminationStatus == 0 else {
            return BrowserActionResult(
                ok: false,
                app: appName,
                output: "",
                error: stderr.isEmpty ? "osascript exited \(proc.terminationStatus)" : stderr
            )
        }
        if stdout.hasPrefix("ERR:") {
            let msg = String(stdout.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            return BrowserActionResult(ok: false, app: appName, output: "", error: msg)
        }
        return BrowserActionResult(ok: true, app: appName, output: stdout)
    }

    private static func unsupportedBrowserError(rawApp: String?, action: String) -> BrowserActionResult {
        BrowserActionResult(
            ok: false,
            app: rawApp ?? "frontmost",
            output: "",
            error: "browser(action=\"\(action)\") supports Safari, Google Chrome, Arc, Brave Browser, and Microsoft Edge (got '\(rawApp ?? "frontmost")'). Use read_page or get_ax_elements for other browsers/webviews."
        )
    }

    // MARK: - Native AXWebArea Page Reader (all browsers + Electron, zero browser dev flags)

    public static func readPage(
        app rawApp: String? = nil,
        filter: String? = nil,
        maxChars: Int = 4000,
        messagingTimeout: Float = 0.25,
        deadlineSeconds: Double = 0.65
    ) -> BrowserActionResult {
        guard AXPermission.trusted else {
            return BrowserActionResult(ok: false, app: rawApp ?? "frontmost", output: "", error: "Accessibility permission not granted.")
        }
        guard let target = findRunningBrowserApp(rawApp) else {
            return BrowserActionResult(ok: false, app: rawApp ?? "frontmost", output: "", error: "Browser or target app '\(rawApp ?? "frontmost")' is not running.")
        }

        let appName = target.localizedName ?? target.bundleIdentifier ?? "pid:\(target.processIdentifier)"
        let appRoot = AXNode.application(pid: target.processIdentifier, timeout: messagingTimeout)
        _ = appRoot.enableElectronAccessibility()

        var webArea = findPrimaryWebArea(in: appRoot, deadline: ProcessInfo.processInfo.systemUptime + 0.35)
        if webArea == nil {
            // Cold Chromium/WebKit AX wake retry
            Thread.sleep(forTimeInterval: 0.2)
            _ = appRoot.enableElectronAccessibility()
            webArea = findPrimaryWebArea(in: appRoot, deadline: ProcessInfo.processInfo.systemUptime + 0.45)
        }

        guard let area = webArea else {
            return BrowserActionResult(
                ok: false,
                app: appName,
                output: "",
                error: "No live web page (AXWebArea) found in \(appName). Use get_ax_elements or windows to inspect it."
            )
        }

        let pageTitle = area.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let pageURL = (area.string("AXURL") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        let (rawLines, walkStoppedReason) = extractWebAreaLines(
            from: area,
            maxNodes: 8000,
            deadline: ProcessInfo.processInfo.systemUptime + deadlineSeconds
        )
        var formatted = formatPageOutput(
            appName: appName,
            pageTitle: pageTitle,
            pageURL: pageURL,
            lines: rawLines,
            filter: filter,
            maxChars: maxChars
        )
        let charTruncated = formatted.contains("... (truncated")
        let stoppedEarly = (walkStoppedReason != nil) || charTruncated
        let reason = walkStoppedReason ?? (charTruncated ? "output length cap (\(maxChars) chars)" : nil)
        if let walkReason = walkStoppedReason {
            formatted += "\n[Note: page scan stopped early (\(walkReason)); content further down the page was not inspected.]"
        }
        return BrowserActionResult(
            ok: true,
            app: appName,
            output: formatted,
            pageURL: pageURL.isEmpty ? nil : pageURL,
            truncated: stoppedEarly,
            truncationReason: reason
        )
    }

    private static func findPrimaryWebArea(in appRoot: AXNode, deadline: TimeInterval) -> AXNode? {
        let windows = appRoot.allWindows
        guard !windows.isEmpty else { return nil }
        var best: (node: AXNode, area: CGFloat)?
        var stack: [AXNode] = windows.reversed()
        var seen = 0

        while let node = stack.popLast(), seen < 1500, ProcessInfo.processInfo.systemUptime < deadline {
            seen += 1
            let role = node.role
            if role == "AXWebArea" {
                let f = node.frame ?? .zero
                let area = max(0, f.width) * max(0, f.height)
                if best == nil || area > best!.area {
                    best = (node, area)
                    if area >= 150_000 { return node } // large main page viewport — stop early!
                }
                continue
            }
            if ElementContext.isSecure(role: role, subrole: node.subrole) { continue }
            stack.append(contentsOf: node.children.reversed())
        }
        return best?.node
    }

    private static func extractWebAreaLines(
        from webArea: AXNode,
        maxNodes: Int,
        deadline: TimeInterval
    ) -> (lines: [String], stoppedReason: String?) {
        var lines: [String] = []
        var stack: [(node: AXNode, inheritedLabel: String?)] = webArea.children.reversed().map { ($0, nil) }
        var seen = 0
        var stoppedReason: String? = nil

        while let (node, inheritedLabel) = stack.popLast() {
            if seen >= maxNodes {
                stoppedReason = "node limit (\(maxNodes) AX nodes)"
                break
            }
            if ProcessInfo.processInfo.systemUptime >= deadline {
                stoppedReason = "time limit"
                break
            }
            seen += 1
            let role = node.role
            let subrole = node.subrole
            if ElementContext.isSecure(role: role, subrole: subrole) { continue }

            var emittedForNode: String? = nil

            switch role {
            case "AXHeading":
                let text = bestReadableText(for: node, synthesize: true)
                if !text.isEmpty {
                    lines.append("[H] \(text)")
                    emittedForNode = text.lowercased()
                }
            case "AXTab":
                let text = bestReadableText(for: node, synthesize: true)
                if !text.isEmpty {
                    let selected = ((node.attr(kAXSelectedAttribute) as? Bool) == true) || node.value == "1"
                    lines.append(selected ? "[Tab*] \(text)" : "[Tab] \(text)")
                    emittedForNode = text.lowercased()
                }
            case "AXLink":
                let text = bestReadableText(for: node, synthesize: true)
                if !text.isEmpty {
                    lines.append("[Link] \(text)")
                    emittedForNode = text.lowercased()
                }
            case "AXButton":
                let text = bestReadableText(for: node, synthesize: true)
                if !text.isEmpty {
                    lines.append("[Btn] \(text)")
                    emittedForNode = text.lowercased()
                }
            case "AXStaticText":
                let text = bestReadableText(for: node, synthesize: false)
                let lower = text.lowercased()
                if !text.isEmpty {
                    // Avoid repeating text already emitted by an enclosing [Link]/[Btn]/[H]/[Tab].
                    if let parentText = inheritedLabel, (parentText == lower || parentText.contains(lower)) {
                        break
                    }
                    lines.append(text)
                }
            default:
                break
            }

            let nextInherited = emittedForNode ?? inheritedLabel
            stack.append(contentsOf: node.children.reversed().map { ($0, nextInherited) })
        }
        return (lines, stoppedReason)
    }

    private static func bestReadableText(for node: AXNode, synthesize: Bool) -> String {
        let candidates = [
            node.role == "AXStaticText" ? (node.value ?? "") : "",
            node.title,
            node.label,
        ]
        for c in candidates {
            let trimmed = collapseWhitespace(c)
            if !trimmed.isEmpty { return String(trimmed.prefix(240)) }
        }
        if synthesize {
            let synth = collapseWhitespace(node.synthesizedChildLabel())
            if !synth.isEmpty { return String(synth.prefix(240)) }
        }
        return ""
    }

    // MARK: - Pure Testable Helpers

    public static func collapseWhitespace(_ raw: String) -> String {
        raw.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Checks whether a line/label matches a space-separated query (order-independent so
    /// `"changed files"` matches `"Files changed"`).
    public static func matchesTokenFilter(_ text: String, filter: String) -> Bool {
        let tokens = filterTokens(filter)
        guard !tokens.isEmpty else { return true }
        let lower = text.lowercased()
        return tokens.allSatisfy { lower.contains($0) }
    }

    public static func filterTokens(_ filter: String) -> [String] {
        filter.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// Deduplicates consecutive identical lines, applies optional token filter with +/-1 line context,
    /// and formats a compact page readout bounded to `maxChars`.
    public static func formatPageOutput(
        appName: String,
        pageTitle: String,
        pageURL: String,
        lines rawLines: [String],
        filter: String?,
        maxChars: Int = 4000
    ) -> String {
        // Deduplicate adjacent identical lines
        var deduped: [String] = []
        var prevLower = ""
        for line in rawLines {
            let clean = collapseWhitespace(line)
            guard !clean.isEmpty else { continue }
            let lower = clean.lowercased()
            if lower == prevLower { continue }
            prevLower = lower
            deduped.append(clean)
        }

        let trimmedFilter = (filter ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let selectedLines: [String]
        var filterNote = ""
        if !trimmedFilter.isEmpty {
            let tokens = filterTokens(trimmedFilter)
            var matchedIndices = Set<Int>()
            for (i, line) in deduped.enumerated() where matchesTokenFilter(line, filter: trimmedFilter) {
                matchedIndices.insert(i)
                if i > 0 { matchedIndices.insert(i - 1) }
                if i + 1 < deduped.count { matchedIndices.insert(i + 1) }
            }
            if matchedIndices.isEmpty && tokens.count > 1 {
                // Soft fallback: any token >= 3 chars
                let longTokens = tokens.filter { $0.count >= 3 }
                for (i, line) in deduped.enumerated() {
                    let lower = line.lowercased()
                    if longTokens.contains(where: { lower.contains($0) }) {
                        matchedIndices.insert(i)
                    }
                }
            }
            selectedLines = matchedIndices.sorted().map { deduped[$0] }
            filterNote = " [filter=\"\(trimmedFilter)\", \(selectedLines.count) lines]"
        } else {
            selectedLines = deduped
        }

        var headerParts: [String] = ["Page (\(appName))"]
        if !pageTitle.isEmpty { headerParts.append("\"\(pageTitle)\"") }
        if !pageURL.isEmpty { headerParts.append("— \(pageURL)") }
        var out = headerParts.joined(separator: " ") + filterNote + "\n"

        if selectedLines.isEmpty {
            out += trimmedFilter.isEmpty
                ? "(no readable text extracted from AXWebArea)"
                : "(no page elements matched filter \"\(trimmedFilter)\")"
            return out
        }

        let budget = max(400, maxChars)
        var truncated = false
        for line in selectedLines {
            if out.count + line.count + 1 > budget {
                truncated = true
                break
            }
            out += line + "\n"
        }
        if truncated {
            out += "… [truncated; pass filter=\"keyword\" to narrow]"
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Heuristic for `SafetyGate` URL-exfiltration guard: flags webmail / messaging web apps.
    public static func isSensitiveWebURL(_ urlString: String?) -> Bool {
        guard let raw = urlString?.lowercased(), !raw.isEmpty else { return false }
        let sensitiveHosts = [
            "mail.google.com", "outlook.live.com", "outlook.office.com", "mail.yahoo.com",
            "mail.proton.me", "app.slack.com", "discord.com", "web.whatsapp.com",
            "messages.google.com", "teams.microsoft.com",
        ]
        return sensitiveHosts.contains { raw.contains($0) }
    }
}
