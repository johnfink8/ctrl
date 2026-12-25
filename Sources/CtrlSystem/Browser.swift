import AppKit
import ApplicationServices
import CtrlCore
import Foundation
import os

public struct BrowserActionResult: Equatable, Sendable {
    public var ok: Bool
    public var app: String
    public var output: String
    public var pageURL: String?
    public var error: String?
    public var truncated: Bool
    public var truncationReason: String?
    /// Where the next part of a long page starts.
    public var nextOffset: Int?

    public init(
        ok: Bool,
        app: String,
        output: String,
        pageURL: String? = nil,
        error: String? = nil,
        truncated: Bool = false,
        truncationReason: String? = nil,
        nextOffset: Int? = nil
    ) {
        self.ok = ok
        self.app = app
        self.output = output
        self.pageURL = pageURL
        self.error = error
        self.truncated = truncated
        self.truncationReason = truncationReason
        self.nextOffset = nextOffset
    }
}

/// Native macOS web browser hooks (`browser` tool):
/// - Tab listing, switching, and closing via fixed, non-interpolated AppleScript templates
///   (passing dynamic arguments strictly through `osascript` argv — never string interpolation)
///   for Safari, Google Chrome, Arc, Brave Browser, and Microsoft Edge.
/// - Native `readPage` via macOS Accessibility (`AXWebArea`), which gives a page's readable text (`PageText`) in parts
///   across ALL browsers (including Firefox) and Electron webviews with zero browser developer flags or extensions.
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

    private static func runningBrowserKind() -> BrowserKind? {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
        return running.lazy.compactMap {
            matchBrowserKind(bundle: $0.bundleIdentifier?.lowercased() ?? "", name: $0.localizedName?.lowercased() ?? "")
        }.first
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

    /// With no app named, and no browser in front, this lists the tabs of whichever browser is running.
    public static func listTabs(app rawApp: String?) async -> BrowserActionResult {
        let named = !(rawApp ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard let kind = resolveBrowserKind(rawApp) ?? (named ? nil : runningBrowserKind()) else {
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
        var res = await runTabScript(script, argv: [], appName: kind.appName)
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
        dryRun: Bool = false
    ) async -> BrowserActionResult {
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
        return await runTabScript(script, argv: [idxArg, needle], appName: kind.appName)
    }

    public static func closeTab(
        app rawApp: String?,
        tabIndex: Int?,
        titleContains: String?,
        dryRun: Bool = false
    ) async -> BrowserActionResult {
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
        return await runTabScript(script, argv: [idxArg, needle], appName: kind.appName)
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

    private static func runTabScript(_ source: String, argv: [String], appName: String) async -> BrowserActionResult {
        switch await AppleScript.run(source, arguments: argv) {
        case .success(let output) where output.hasPrefix("ERR:"):
            let msg = output.dropFirst(4).trimmingCharacters(in: .whitespacesAndNewlines)
            return BrowserActionResult(ok: false, app: appName, output: "", error: msg)
        case .success(let output):
            return BrowserActionResult(ok: true, app: appName, output: output)
        case .failure(let failure):
            return BrowserActionResult(ok: false, app: appName, output: "", error: failure.message)
        }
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

    /// The page read last, so that all its parts come from the same reading.
    private static let lastPage = OSAllocatedUnfairLock<(pid: pid_t, url: String, text: PageText)?>(initialState: nil)

    /// - Parameter offset: Where to go on in a long page: the `nextOffset` of the part before.
    public static func readPage(
        app rawApp: String? = nil,
        filter: String? = nil,
        offset: Int = 0,
        messagingTimeout: Float = 0.25,
        deadlineSeconds: Double = 15,
        isCancelled: @escaping () -> Bool = { false }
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

        let known = lastPage.withLock { $0 }
        if offset > 0, let known, known.pid == target.processIdentifier, known.url == url(of: area) {
            return shown(known.text, in: area, appName: appName, filter: filter, offset: offset)
        }

        let start = ProcessInfo.processInfo.systemUptime
        var arrival = PageArrival()
        var current = area
        while true {
            let page = read(current, until: start + deadlineSeconds, isCancelled: isCancelled)
            let now = ProcessInfo.processInfo.systemUptime
            let progress = current.progress
            let isThere = (progress ?? 1) >= 1 && !page.blocks.isEmpty
            let isLate = now - start >= loadingSeconds
            if isThere || arrival.isReady(progress: progress, text: page, at: now) || isLate || isCancelled() {
                let address = url(of: current)
                lastPage.withLock { $0 = (target.processIdentifier, address, page) }
                return shown(
                    page, in: current, appName: appName, filter: filter, offset: offset, isStillLoading: isLate && (progress ?? 1) < 1
                )
            }
            Thread.sleep(forTimeInterval: 0.05)
            current = findPrimaryWebArea(in: appRoot, deadline: now + 0.5) ?? current
        }
    }

    // MARK: - Opening a Page

    /// How long a page gets to load before what it shows by then is all there is.
    private static let loadingSeconds = 10.0
    /// How long a browser gets to show a page at all. Downloads never do.
    private static let appearingSeconds = 5.0
    /// About 2,000 tokens: enough for the results of a search or the start of an article.
    private static let openedPartSize = 8_000

    /// The pages a browser shows, one for each window.
    public struct ShownPages: Sendable {
        fileprivate var pages: [(area: AXNode, url: String)] = []

        fileprivate func has(_ area: AXNode, url: String) -> Bool {
            pages.contains { CFEqual($0.area.element, area.element) && $0.url == url }
        }
    }

    /// The app that opens web addresses.
    public static func defaultBrowser(for url: URL) -> (bundleID: String, name: String)? {
        guard let path = NSWorkspace.shared.urlForApplication(toOpen: url), let id = Bundle(url: path)?.bundleIdentifier else { return nil }
        return (id, FileManager.default.displayName(atPath: path.path).replacingOccurrences(of: ".app", with: ""))
    }

    /// What a browser shows before a link opens in it, to tell the page that comes from the ones already there.
    public static func shownPages(bundleID: String) -> ShownPages {
        guard AXPermission.trusted, let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first else {
            return ShownPages()
        }
        let root = AXNode.application(pid: app.processIdentifier, timeout: 0.25)
        root.enableElectronAccessibility()
        var pages = pagesByWindow(of: root)
        if pages.isEmpty, !root.allWindows.isEmpty {
            Thread.sleep(forTimeInterval: 0.2)
            pages = pagesByWindow(of: root)
        }
        return ShownPages(pages: pages)
    }

    /// Waits for the page a link has opened, and gives its start.
    public static func openedPage(
        bundleID: String,
        name: String,
        besides before: ShownPages,
        isCancelled: @escaping () -> Bool = { false }
    ) -> BrowserActionResult {
        guard AXPermission.trusted else {
            return BrowserActionResult(ok: false, app: name, output: "", error: "Accessibility permission not granted.")
        }
        let start = ProcessInfo.processInfo.systemUptime
        var arrival = PageArrival()
        while !isCancelled() {
            let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
            let root = app.map { AXNode.application(pid: $0.processIdentifier, timeout: 0.25) }
            let new = root.flatMap { root in
                pagesByWindow(of: root).first { !$0.url.isEmpty && $0.url != "about:blank" && !before.has($0.area, url: $0.url) }
            }
            if let app, let new {
                let page = read(new.area, until: start + loadingSeconds, isCancelled: isCancelled)
                let now = ProcessInfo.processInfo.systemUptime
                let isReady = arrival.isReady(progress: new.area.progress, text: page, at: now)
                if isReady || now - start >= loadingSeconds {
                    lastPage.withLock { $0 = (app.processIdentifier, new.url, page) }
                    return shown(
                        page, in: new.area, appName: name, size: openedPartSize,
                        nextCall: "call `browser` with action=\"read_page\"", isStillLoading: !isReady
                    )
                }
            } else {
                root?.enableElectronAccessibility()
                if ProcessInfo.processInfo.systemUptime - start >= appearingSeconds {
                    return BrowserActionResult(
                        ok: false, app: name, output: "",
                        error: "No new page has appeared in \(name) after \(Int(appearingSeconds)) seconds. The link may have started a download or opened in another app."
                    )
                }
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return BrowserActionResult(ok: false, app: name, output: "", error: "Stopped while the page was loading.")
    }

    private static func pagesByWindow(of root: AXNode) -> [(area: AXNode, url: String)] {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.5
        return root.allWindows.compactMap { window in
            largestWebArea(in: [window], deadline: deadline).map { ($0, url(of: $0)) }
        }
    }

    private static func url(of area: AXNode) -> String {
        (area.string("AXURL") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func read(_ area: AXNode, until deadline: TimeInterval, isCancelled: @escaping () -> Bool) -> PageText {
        PageText(of: area.children.map(AXPageElement.init)) {
            if isCancelled() { return "stopped" }
            return ProcessInfo.processInfo.systemUptime < deadline ? nil : "it took too long to read"
        }
    }

    private static func shown(
        _ page: PageText,
        in area: AXNode,
        appName: String,
        filter: String? = nil,
        offset: Int = 0,
        size: Int = TextPart.size,
        nextCall: String = "make the same call",
        isStillLoading: Bool = false
    ) -> BrowserActionResult {
        let pageTitle = area.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let pageURL = url(of: area)
        let part = page.part(filter: filter, offset: offset, size: size, nextCall: nextCall)
        let heading = ["Page (\(appName))", pageTitle.isEmpty ? "" : "\"\(pageTitle)\"", pageURL.isEmpty ? "" : "— \(pageURL)"]
        var output = heading.filter { !$0.isEmpty }.joined(separator: " ") + "\n" + part.text
        if let reason = page.cutShort {
            output += "\n[The end of the page is missing: \(reason).]"
        }
        if isStillLoading {
            output += "\n[The page was still loading after \(Int(loadingSeconds)) seconds, so there may be more to it by now. `browser` with action=\"read_page\" reads it again.]"
        }
        return BrowserActionResult(
            ok: true,
            app: appName,
            output: output,
            pageURL: pageURL.isEmpty ? nil : pageURL,
            truncated: part.next != nil || page.cutShort != nil,
            truncationReason: page.cutShort,
            nextOffset: part.next
        )
    }

    private static func findPrimaryWebArea(in appRoot: AXNode, deadline: TimeInterval) -> AXNode? {
        largestWebArea(in: appRoot.allWindows, deadline: deadline)
    }

    private static func largestWebArea(in windows: [AXNode], deadline: TimeInterval) -> AXNode? {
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

    // MARK: - Pure Testable Helpers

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

private extension AXNode {
    /// How far a page has loaded, from 0 to 1.
    var progress: Double? { (attr("AXLoadingProgress") as? NSNumber)?.doubleValue }
}

/// Asks for everything about an element at once, because each question goes to the browser and back.
private final class AXPageElement: PageElement {
    private let node: AXNode
    private lazy var answers = node.attrs([
        kAXRoleAttribute, kAXSubroleAttribute, kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
        kAXSelectedAttribute, kAXChildrenAttribute,
    ])

    init(_ node: AXNode) { self.node = node }

    var facts: PageFacts {
        func text(_ index: Int) -> String { (answers[index] as? String) ?? (answers[index] as? NSNumber)?.stringValue ?? "" }
        return PageFacts(
            role: text(0), subrole: text(1), value: text(2), title: text(3), label: text(4), isSelected: (answers[5] as? Bool) == true
        )
    }

    func children() -> [AXPageElement] {
        (answers[6] as? [AXUIElement] ?? []).map { AXPageElement(AXNode($0, timeout: node.timeoutSeconds)) }
    }
}
