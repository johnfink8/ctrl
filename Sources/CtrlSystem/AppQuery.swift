import AppKit
import Foundation

public struct AppQueryResult: Equatable, Sendable {
    public var ok: Bool
    public var app: String
    public var output: String
    public var error: String?

    public init(ok: Bool, app: String, output: String, error: String? = nil) {
        self.ok = ok
        self.app = app
        self.output = output
        self.error = error
    }
}

/// Strictly read-only OS-native query helper (`query_app`) for browsers (Safari, Chrome, Arc, Brave),
/// Finder, and first-party macOS apps (Mail, Notes, Calendar, Reminders).
/// Never executes arbitrary model-supplied AppleScript — only fixed, predefined read-only queries.
public enum AppQuery {
    public static func query(app rawApp: String, timeoutSeconds: TimeInterval = 4.0) -> AppQueryResult {
        let key = resolveAppKey(rawApp)
        guard let script = readOnlyScript(for: key) else {
            return AppQueryResult(
                ok: false,
                app: rawApp,
                output: "",
                error: "query_app supports read-only inspection for Safari, Chrome, Arc, Brave, Finder, Mail, Notes, Calendar, and Reminders (got '\(rawApp)'). Use get_ax_elements or list_menu_items for other apps."
            )
        }
        return runOSAScript(script, appName: key, timeoutSeconds: timeoutSeconds)
    }

    static func resolveAppKey(_ raw: String) -> String {
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if q.isEmpty || q == "frontmost" || q == "active" || q == "current" {
            let own = ProcessInfo.processInfo.processIdentifier
            if let front = Apps.frontmost, front.processIdentifier != own {
                let bundle = front.bundleIdentifier?.lowercased() ?? ""
                let name = front.localizedName?.lowercased() ?? ""
                return canonicalBrowserOrFinder(bundle: bundle, name: name) ?? name
            }
        }
        return canonicalBrowserOrFinder(bundle: q, name: q) ?? q
    }

    private static func canonicalBrowserOrFinder(bundle: String, name: String) -> String? {
        if bundle == "com.apple.safari" || name == "safari" { return "safari" }
        if bundle == "com.google.chrome" || name == "chrome" || name == "google chrome" { return "chrome" }
        if bundle == "company.thebrowser.browser" || name == "arc" { return "arc" }
        if bundle == "com.brave.browser" || name == "brave" || name == "brave browser" { return "brave" }
        if bundle == "com.apple.finder" || name == "finder" { return "finder" }
        if bundle == "com.apple.mail" || name == "mail" { return "mail" }
        if bundle == "com.apple.notes" || name == "notes" { return "notes" }
        if bundle == "com.apple.ical" || name == "calendar" || name == "ical" { return "calendar" }
        if bundle == "com.apple.reminders" || name == "reminders" { return "reminders" }
        return nil
    }

    private static func readOnlyScript(for key: String) -> String? {
        switch key {
        case "safari":
            return """
            tell application "Safari"
                if not running then return "Safari is not running."
                if (count of windows) is 0 then return "Safari has no open windows."
                set outLines to {}
                set curTab to current tab of front window
                set end of outLines to "Active tab: " & (name of curTab) & " — " & (URL of curTab)
                set tabIdx to 0
                repeat with t in tabs of front window
                    set tabIdx to tabIdx + 1
                    if tabIdx > 25 then exit repeat
                    set end of outLines to ("  [" & tabIdx & "] " & (name of t) & " — " & (URL of t))
                end repeat
                set AppleScript's text item delimiters to linefeed
                return outLines as text
            end tell
            """
        case "chrome":
            return chromiumScript(appName: "Google Chrome")
        case "arc":
            return chromiumScript(appName: "Arc")
        case "brave":
            return chromiumScript(appName: "Brave Browser")
        case "finder":
            return """
            tell application "Finder"
                if not running then return "Finder is not running."
                set outLines to {}
                try
                    set curFolder to POSIX path of (target of front Finder window as alias)
                    set end of outLines to "Folder: " & curFolder
                on error
                    set end of outLines to "Folder: (no open Finder window)"
                end try
                set selItems to selection
                set end of outLines to "Selected (" & (count of selItems) & "):"
                set idx to 0
                repeat with itemRef in selItems
                    set idx to idx + 1
                    if idx > 25 then exit repeat
                    try
                        set end of outLines to "  - " & (POSIX path of (itemRef as alias))
                    end try
                end repeat
                set AppleScript's text item delimiters to linefeed
                return outLines as text
            end tell
            """
        case "mail":
            return """
            tell application "Mail"
                if not running then return "Mail is not running."
                set outLines to {}
                set unreadTotal to unread count of inbox
                set end of outLines to "Inbox unread: " & unreadTotal
                set msgs to messages of inbox
                set cap to count of msgs
                if cap > 10 then set cap to 10
                repeat with i from 1 to cap
                    set m to item i of msgs
                    set rFlag to "[read]"
                    if not (read status of m) then set rFlag to "[UNREAD]"
                    set end of outLines to ("  " & i & ". " & rFlag & " " & (subject of m) & " — from " & (sender of m) & " (" & ((date received of m) as string) & ")")
                end repeat
                set AppleScript's text item delimiters to linefeed
                return outLines as text
            end tell
            """
        case "notes":
            return """
            tell application "Notes"
                if not running then return "Notes is not running."
                set outLines to {}
                set allNotes to notes
                set cap to count of allNotes
                if cap > 15 then set cap to 15
                set end of outLines to "Recent Notes (" & cap & " of " & (count of allNotes) & "):"
                repeat with i from 1 to cap
                    set n to item i of allNotes
                    set folderName to ""
                    try
                        set folderName to "[" & (name of container of n) & "] "
                    end try
                    set end of outLines to ("  " & i & ". " & folderName & (name of n) & " (updated " & ((modification date of n) as string) & ")")
                end repeat
                set AppleScript's text item delimiters to linefeed
                return outLines as text
            end tell
            """
        case "calendar":
            return """
            tell application "Calendar"
                if not running then return "Calendar is not running."
                set nowDate to current date
                set startDay to nowDate - (time of nowDate)
                set endDay to startDay + (2 * days)
                set outLines to {"Upcoming events (today & tomorrow):"}
                set found to 0
                repeat with c in calendars
                    try
                        set evs to (every event of c whose start date >= startDay and start date < endDay)
                        repeat with e in evs
                            set found to found + 1
                            if found > 20 then exit repeat
                            set end of outLines to ("  - [" & (name of c) & "] " & (summary of e) & " (" & ((start date of e) as string) & ")")
                        end repeat
                    end try
                    if found > 20 then exit repeat
                end repeat
                if found is 0 then set end of outLines to "  (no events today or tomorrow)"
                set AppleScript's text item delimiters to linefeed
                return outLines as text
            end tell
            """
        case "reminders":
            return """
            tell application "Reminders"
                if not running then return "Reminders is not running."
                set outLines to {"Incomplete reminders:"}
                set found to 0
                repeat with lst in lists
                    try
                        set rems to (every reminder of lst whose completed is false)
                        repeat with r in rems
                            set found to found + 1
                            if found > 25 then exit repeat
                            set dueStr to ""
                            try
                                set d to due date of r
                                if d is not missing value then set dueStr to " (due " & (d as string) & ")"
                            end try
                            set end of outLines to ("  - [" & (name of lst) & "] " & (name of r) & dueStr)
                        end repeat
                    end try
                    if found > 25 then exit repeat
                end repeat
                if found is 0 then set end of outLines to "  (none)"
                set AppleScript's text item delimiters to linefeed
                return outLines as text
            end tell
            """
        default:
            return nil
        }
    }

    private static func chromiumScript(appName: String) -> String {
        """
        tell application "\(appName)"
            if not running then return "\(appName) is not running."
            if (count of windows) is 0 then return "\(appName) has no open windows."
            set outLines to {}
            set curTab to active tab of front window
            set end of outLines to "Active tab: " & (title of curTab) & " — " & (URL of curTab)
            set tabIdx to 0
            repeat with t in tabs of front window
                set tabIdx to tabIdx + 1
                if tabIdx > 25 then exit repeat
                set end of outLines to ("  [" & tabIdx & "] " & (title of t) & " — " & (URL of t))
            end repeat
            set AppleScript's text item delimiters to linefeed
            return outLines as text
        end tell
        """
    }

    private static func runOSAScript(_ source: String, appName: String, timeoutSeconds: TimeInterval) -> AppQueryResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", source]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        do {
            try proc.run()
        } catch {
            return AppQueryResult(ok: false, app: appName, output: "", error: "Failed to run osascript: \(error.localizedDescription)")
        }

        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while proc.isRunning && Date() < deadline {
            usleep(10_000)
        }
        if proc.isRunning {
            proc.terminate()
            return AppQueryResult(ok: false, app: appName, output: "", error: "query_app('\(appName)') timed out after \(timeoutSeconds)s")
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        let stdout = String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let stderr = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)

        guard proc.terminationStatus == 0 else {
            return AppQueryResult(
                ok: false,
                app: appName,
                output: "",
                error: stderr.isEmpty ? "osascript exited \(proc.terminationStatus)" : stderr
            )
        }
        return AppQueryResult(ok: true, app: appName, output: stdout)
    }
}
