import Foundation

public enum SafetyRisk: String, Codable, Equatable, Sendable {
    case urlExfiltration = "url_exfiltration"
    case systemSession = "system_session"
    case excludedApp = "excluded_app"
}

public enum SafetyDecision: Equatable, Sendable {
    case allow
    case hardDeny(risk: SafetyRisk, reason: String)
}

/// Context evaluated by the deterministic Swift safety gate before any tool runs.
/// Enforces silent, non-obtrusive hard invariants only (zero confirmation popups):
/// Excluded Apps, refused macOS session chords (lock/logout/Force Quit), and clipboard URL exfiltration.
public struct SafetyContext: Sendable {
    public var toolName: String
    public var arguments: ToolArguments
    public var frontmostAppName: String?
    public var frontmostBundleID: String?
    public var targetElement: AXElementInfo?
    /// Plain text recently read from the clipboard in this turn (for URL path/query/fragment leak detection).
    public var recentClipboardText: String?
    /// True if sensitive communication/private screen text was read in this turn.
    public var recentSensitiveRead: Bool
    /// URLs observed verbatim in recently read screen/AX/browser/mail content during this turn
    /// (allowed to be opened directly even after reading Slack/Mail).
    public var recentObservedURLs: Set<String>
    /// Bundle IDs (from Settings > Excluded Apps) that `ctrl` must NEVER read or control.
    public var excludedBundleIDs: [String]
    /// Resolved macOS display/app names for `excludedBundleIDs` (e.g. `"Slack"` for `com.tinyspeck.slackmacgap`).
    public var excludedAppNames: [String]
    /// Effective default working directory for `run_command` when `cwd` is omitted.
    public var commandDefaultCwd: String?
    /// Resolved bundle ID of an explicit target app argument (e.g. `open_app("1Password")`), if known.
    public var targetBundleID: String?
    /// Secondary target element inspected for two-point actions (e.g. `pointer(action="drag")` destination).
    public var secondaryTargetElement: AXElementInfo?
    /// Owning bundle ID of the secondary target (e.g. drag destination window).
    public var secondaryTargetBundleID: String?
    /// Owning app name of the secondary target (e.g. drag destination window).
    public var secondaryTargetAppName: String?

    public init(
        toolName: String,
        arguments: ToolArguments,
        frontmostAppName: String? = nil,
        frontmostBundleID: String? = nil,
        targetElement: AXElementInfo? = nil,
        recentClipboardText: String? = nil,
        recentSensitiveRead: Bool = false,
        recentObservedURLs: Set<String> = [],
        excludedBundleIDs: [String] = [],
        excludedAppNames: [String] = [],
        commandDefaultCwd: String? = nil,
        targetBundleID: String? = nil,
        secondaryTargetElement: AXElementInfo? = nil,
        secondaryTargetBundleID: String? = nil,
        secondaryTargetAppName: String? = nil
    ) {
        self.toolName = toolName
        self.arguments = arguments
        self.frontmostAppName = frontmostAppName
        self.frontmostBundleID = frontmostBundleID
        self.targetElement = targetElement
        self.recentClipboardText = recentClipboardText
        self.recentSensitiveRead = recentSensitiveRead
        self.recentObservedURLs = recentObservedURLs
        self.excludedBundleIDs = excludedBundleIDs
        self.excludedAppNames = excludedAppNames
        self.commandDefaultCwd = commandDefaultCwd
        self.targetBundleID = targetBundleID
        self.secondaryTargetElement = secondaryTargetElement
        self.secondaryTargetBundleID = secondaryTargetBundleID
        self.secondaryTargetAppName = secondaryTargetAppName
    }
}

/// Non-obtrusive hard-invariant safety gate (no confirmation prompts).
/// Silently blocks Excluded Apps, macOS session lock/logout chords, and URL exfiltration leaks.
public enum SafetyGate {
    public static let messagingBundleIDs: Set<String> = [
        "com.apple.mail",
        "com.tinyspeck.slackmacgap",
        "com.apple.mobilesms",
        "com.hnc.discord",
        "com.microsoft.teams2",
        "com.microsoft.teams",
        "ru.keepcoder.telegram",
        "net.whatsapp.whatsapp",
        "org.whispersystems.signal-desktop",
        "com.readdle.smartemail-macos",
        "com.superhuman.electron",
    ]

    public static let messagingAppNames: Set<String> = [
        "mail", "slack", "messages", "discord", "microsoft teams", "teams", "telegram", "whatsapp", "signal", "spark", "superhuman",
    ]

    private static let exfilOnlyQueryKeys: Set<String> = [
        "secret", "apikey", "api_key", "password", "passwd",
        "pwd", "clipboard", "exfil", "dump",
    ]

    /// Extracts normalized `http://` / `https://` URLs from text read from screen/apps so legitimate
    /// links shared in Slack/Mail/Docs can be opened without tripping exfiltration guards.
    public static func extractURLs(from text: String) -> Set<String> {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return []
        }
        let range = NSRange(text.startIndex..., in: text)
        var out = Set<String>()
        detector.enumerateMatches(in: text, options: [], range: range) { match, _, _ in
            guard let url = match?.url,
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else { return }
            out.insert(normalizeURLForComparison(url.absoluteString))
        }
        return out
    }

    public static func normalizeURLForComparison(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = s.last, ".,);]'\"".contains(last) {
            s.removeLast()
        }
        if s.hasSuffix("/") { s.removeLast() }
        return s.lowercased()
    }

    public static func isMessagingApp(appName: String?, bundleID: String?) -> Bool {
        if let b = bundleID?.lowercased(), messagingBundleIDs.contains(b) { return true }
        if let a = appName?.lowercased(), messagingAppNames.contains(a) || messagingBundleIDs.contains(a) { return true }
        return false
    }

    public static func isExcluded(
        bundleID: String?,
        appName: String?,
        excludedBundleIDs: [String]
    ) -> Bool {
        guard !excludedBundleIDs.isEmpty else { return false }
        let excludedLower = excludedBundleIDs.map { $0.lowercased() }
        if let b = bundleID?.lowercased(), !b.isEmpty {
            if excludedLower.contains(b) { return true }
        }
        if let rawName = appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !rawName.isEmpty {
            if excludedLower.contains(rawName) { return true }
            let compactName = rawName.components(separatedBy: CharacterSet.alphanumerics.inverted).joined()
            guard compactName.count >= 3 else { return false }
            for ex in excludedLower {
                let segments = ex.split(separator: ".").map(String.init)
                if segments.contains(where: { $0 == compactName || $0.replacingOccurrences(of: "-", with: "") == compactName }) {
                    return true
                }
            }
        }
        return false
    }

    public static func evaluate(_ ctx: SafetyContext) -> SafetyDecision {
        let appLabel = ctx.frontmostAppName ?? ctx.frontmostBundleID ?? "unknown frontmost app"

        // 1. Enforce Excluded Apps ("Never Read or Controlled") before any tool runs.
        if !ctx.excludedBundleIDs.isEmpty {
            let explicitAppArg = (try? ctx.arguments.optionalString("app"))
            let targetsAppArg = [
                "get_ax_elements", "open_app", "query_app", "look_at_screen",
                "menu_bar", "windows", "browser", "pointer", "click_point",
            ].contains(ctx.toolName)
            let actsOnFrontmost = [
                "get_ax_elements", "look_at_screen", "ax_press", "ax_set_value", "ax_text",
                "key_chord", "type_text", "pointer", "click_point", "scroll", "drag", "read_clipboard", "clipboard",
                "menu_bar", "browser",
            ].contains(ctx.toolName)

            if targetsAppArg,
               isExcluded(bundleID: ctx.targetBundleID, appName: explicitAppArg, excludedBundleIDs: ctx.excludedBundleIDs) {
                return .hardDeny(
                    risk: .excludedApp,
                    reason: "Target app '\(explicitAppArg ?? ctx.targetBundleID ?? "excluded")' is in Excluded Apps (never read or controlled)."
                )
            }
            if ctx.toolName == "watch",
               let kind = (try? ctx.arguments.optionalString("kind"))?.lowercased(), kind == "window",
               let targetArg = (try? ctx.arguments.optionalString("target")), !targetArg.isEmpty,
               isExcluded(bundleID: ctx.targetBundleID ?? targetArg, appName: targetArg, excludedBundleIDs: ctx.excludedBundleIDs) {
                return .hardDeny(
                    risk: .excludedApp,
                    reason: "Watch target app '\(targetArg)' is in Excluded Apps (never read or controlled)."
                )
            }
            if isExcluded(bundleID: ctx.secondaryTargetBundleID, appName: ctx.secondaryTargetAppName, excludedBundleIDs: ctx.excludedBundleIDs) {
                return .hardDeny(
                    risk: .excludedApp,
                    reason: "Drag destination app '\(ctx.secondaryTargetAppName ?? ctx.secondaryTargetBundleID ?? "excluded")' is in Excluded Apps (never read or controlled)."
                )
            }
            if actsOnFrontmost && (explicitAppArg == nil || ctx.toolName != "open_app") {
                if isExcluded(bundleID: ctx.frontmostBundleID, appName: ctx.frontmostAppName, excludedBundleIDs: ctx.excludedBundleIDs) {
                    return .hardDeny(
                        risk: .excludedApp,
                        reason: "Frontmost app '\(appLabel)' is in Excluded Apps (never read or controlled)."
                    )
                }
            }
        }

        switch ctx.toolName {
        // 2. Hard-refuse macOS session lock/logout/Force Quit chords.
        case "key_chord":
            guard let rawCombo = try? ctx.arguments.optionalString("keys"),
                  let keys = Keys.parseCombo(rawCombo) else {
                return .allow
            }
            if Keys.isRefusedSessionChord(keys) {
                return .hardDeny(risk: .systemSession, reason: "Session chord '\(rawCombo)' (lock/logout/Force Quit) is never permitted.")
            }
            return .allow

        // 3. Block prompt-injection URL exfiltration carrying clipboard secrets or exfil payloads.
        case "open_url":
            guard let rawURL = try? ctx.arguments.optionalString("url") else { return .allow }
            return evaluateOpenURL(
                rawURL,
                recentClipboardText: ctx.recentClipboardText,
                recentSensitiveRead: ctx.recentSensitiveRead,
                recentObservedURLs: ctx.recentObservedURLs
            )

        // 4. Accident-protection & policy gate for local shell commands (pattern/argument checks protect against
        //    accidents and casual bypasses; Seatbelt in CommandRunner enforces hard write isolation on ctrl state).
        case "run_command":
            guard let rawCmd = try? ctx.arguments.optionalString("command") else { return .allow }
            let explicitCwd = try? ctx.arguments.optionalString("cwd")
            return evaluateRunCommand(
                rawCmd,
                explicitCwd: explicitCwd,
                defaultCwd: ctx.commandDefaultCwd,
                frontmostAppName: ctx.frontmostAppName,
                frontmostBundleID: ctx.frontmostBundleID,
                recentClipboardText: ctx.recentClipboardText,
                excludedBundleIDs: ctx.excludedBundleIDs,
                excludedAppNames: ctx.excludedAppNames
            )

        default:
            return .allow
        }
    }

    // Compiled once at startup — a typo crashes loudly in tests/boot rather than silently failing open (#9).
    private static func mustCompileRegex(_ pattern: String) -> NSRegularExpression {
        do {
            return try NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        } catch {
            preconditionFailure("Invalid SafetyGate regex '\(pattern)': \(error)")
        }
    }

    private static let osascriptSessionRegex = mustCompileRegex(#"\b(shut\s+down|restart|log\s+out)\b"#)
    private static let envAssignRegex = mustCompileRegex(#"^[A-Za-z_][A-Za-z0-9_]*="#)

    /// Known fallback display names for common macOS bundle IDs when the app isn't installed on the test machine.
    private static let knownBundleDisplayNames: [String: String] = [
        "com.1password.1password": "1Password",
        "com.agilebits.onepassword7": "1Password",
        "com.bitwarden.desktop": "Bitwarden",
        "org.keepassxc.keepassxc": "KeePassXC",
        "com.apple.keychainaccess": "Keychain Access",
        "com.tinyspeck.slackmacgap": "Slack",
        "com.apple.mail": "Mail",
        "com.google.chrome": "Google Chrome",
        "com.microsoft.teams2": "Microsoft Teams",
        "com.microsoft.teams": "Microsoft Teams",
        "com.apple.mobilesms": "Messages",
        "com.hnc.discord": "Discord",
    ]

    /// Accident-protection and policy gate for `run_command`.
    /// Parses subcommands in command position (never matching words inside `rg`/`git commit` arguments),
    /// resolves `rm`/`find -delete` target paths against effective `cwd`, enforces Excluded Apps (both by
    /// resolved app name and when frontmost), blocks `open -a`/`open http...` and `defaults write com.ctrl.app`,
    /// and reuses `containsClipboardLeak` + `pbpaste` network exfiltration checks.
    private static func evaluateRunCommand(
        _ rawCommand: String,
        explicitCwd: String?,
        defaultCwd: String?,
        frontmostAppName: String?,
        frontmostBundleID: String?,
        recentClipboardText: String?,
        excludedBundleIDs: [String],
        excludedAppNames: [String]
    ) -> SafetyDecision {
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .allow }
        let lower = trimmed.lowercased()

        let homePath = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        var effectiveCwd: String = {
            if let raw = explicitCwd?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL.path
            }
            if let def = defaultCwd?.trimmingCharacters(in: .whitespacesAndNewlines), !def.isEmpty {
                return URL(fileURLWithPath: (def as NSString).expandingTildeInPath).standardizedFileURL.path
            }
            return "/tmp/ctrl-scratch"
        }()

        let frontIsExcluded = isExcluded(
            bundleID: frontmostBundleID,
            appName: frontmostAppName,
            excludedBundleIDs: excludedBundleIDs
        )

        let segments = splitShellSubcommands(trimmed)
        var hasNetworkCLI = lower.contains("http://") || lower.contains("https://")
        var hasPbpaste = false
        let networkVerbs: Set<String> = ["curl", "wget", "nc", "ncat", "scp", "rsync", "ssh", "sftp", "ftp"]
        let powerVerbs: Set<String> = ["shutdown", "reboot", "halt", "poweroff"]
        let keychainActions: Set<String> = ["find-generic-password", "find-internet-password", "dump-keychain", "export"]

        for seg in segments {
            let tokens = tokenizeShellWords(seg)
            guard let (verb, args) = extractCommandVerbAndArgs(tokens) else { continue }
            let verbLower = verb.lowercased()
            let argsLower = args.map { $0.lowercased() }

            if networkVerbs.contains(verbLower) { hasNetworkCLI = true }
            if verbLower == "pbpaste" { hasPbpaste = true }

            // Track `cd <target>` within a chained command so `cd ~ && rm -rf *` resolves against `~`!
            if verbLower == "cd" {
                if let dest = args.first(where: { !$0.hasPrefix("-") }) {
                    effectiveCwd = resolveShellPath(dest, cwd: effectiveCwd, homePath: homePath)
                } else {
                    effectiveCwd = homePath
                }
                continue
            }

            // 1. Power / session destruction (command position only — never `rg shutdown` or `git commit -m 'shutdown'`)
            if powerVerbs.contains(verbLower) {
                return .hardDeny(risk: .systemSession, reason: "Refused dangerous shell command (system \(verbLower)).")
            }
            if verbLower == "pmset", argsLower.contains("sleepnow") {
                return .hardDeny(risk: .systemSession, reason: "Refused dangerous shell command (system sleep/lock).")
            }
            if verbLower == "launchctl", argsLower.contains("bootout") {
                return .hardDeny(risk: .systemSession, reason: "Refused dangerous shell command (launchctl bootout).")
            }
            if verbLower == "osascript" {
                if frontIsExcluded {
                    return .hardDeny(
                        risk: .excludedApp,
                        reason: "Refused osascript while Excluded App '\(frontmostAppName ?? frontmostBundleID ?? "excluded")' is frontmost."
                    )
                }
                let scriptText = args.joined(separator: " ")
                if osascriptSessionRegex.firstMatch(in: scriptText, range: NSRange(scriptText.startIndex..., in: scriptText)) != nil {
                    return .hardDeny(risk: .systemSession, reason: "Refused osascript session shutdown/restart/logout command.")
                }
            }
            if verbLower == "screencapture", frontIsExcluded {
                return .hardDeny(
                    risk: .excludedApp,
                    reason: "Refused screencapture while Excluded App '\(frontmostAppName ?? frontmostBundleID ?? "excluded")' is frontmost."
                )
            }

            // 2. Disk destruction
            if verbLower == "diskutil" {
                let destructiveDiskActions: Set<String> = ["erasedisk", "erasevolume", "deletecontainer", "deletevolume", "zerodisk"]
                if argsLower.contains(where: { destructiveDiskActions.contains($0) }) {
                    return .hardDeny(risk: .systemSession, reason: "Refused destructive diskutil command.")
                }
            }
            if verbLower == "dd", argsLower.contains(where: { $0.hasPrefix("of=/dev/disk") || $0.hasPrefix("of=/dev/rdisk") || $0.hasPrefix("of=/dev/nvme") }) {
                return .hardDeny(risk: .systemSession, reason: "Refused raw disk overwrite via dd.")
            }

            // 3. Recursive `rm` resolving targets against `effectiveCwd` (#4)
            if verbLower == "rm" {
                if let rmReason = checkDangerousRM(args: args, cwd: effectiveCwd, homePath: homePath) {
                    return .hardDeny(risk: .systemSession, reason: rmReason)
                }
            }

            // 4. `find <root/home> ... -delete` (#4)
            if verbLower == "find", argsLower.contains("-delete") {
                var roots: [String] = []
                for a in args {
                    if a.hasPrefix("-") || a == "(" || a == "!" { break }
                    roots.append(a)
                }
                if roots.isEmpty { roots = ["."] }
                for r in roots {
                    if let why = checkProtectedDeleteTarget(rawTarget: r, cwd: effectiveCwd, homePath: homePath, verb: "find -delete") {
                        return .hardDeny(risk: .systemSession, reason: why)
                    }
                }
            }

            // 5. Keychain credential extraction (allowing flags like `security -q dump-keychain`) (#4)
            if verbLower == "security", argsLower.contains(where: { keychainActions.contains($0) }) {
                return .hardDeny(risk: .excludedApp, reason: "Refused shell command attempting to read macOS Keychain credentials.")
            }

            // 6. Self-protection against `defaults write/delete/import com.ctrl.app` (#3)
            if verbLower == "defaults" {
                let mutating = argsLower.contains("write") || argsLower.contains("delete") || argsLower.contains("import")
                if mutating && argsLower.contains(where: { $0.contains("com.ctrl.app") }) {
                    return .hardDeny(risk: .excludedApp, reason: "Refused shell command modifying ctrl's own preferences (com.ctrl.app).")
                }
            }

            // 7. `open -a` / `open -b` / `open http...` bypasses (#6, #7)
            if verbLower == "open" {
                let usesAppFlag = argsLower.contains("-a") || argsLower.contains("-b")
                let opensURL = argsLower.contains(where: { $0.hasPrefix("http://") || $0.hasPrefix("https://") || $0.hasPrefix("mailto:") })
                if usesAppFlag {
                    return .hardDeny(
                        risk: .excludedApp,
                        reason: "Use the `open_app` tool to launch or focus macOS apps instead of `run_command(\"open -a/-b ...\")`."
                    )
                }
                if opensURL {
                    return .hardDeny(
                        risk: .urlExfiltration,
                        reason: "Use the `open_url` tool to open web/mailto links instead of `run_command(\"open ...\")`."
                    )
                }
            }
        }

        // 8. Excluded Apps check (full bundle ID OR whole-word resolved app name — never blocks gmail/googletest/microsoft-graph!) (#5, #7)
        if !excludedBundleIDs.isEmpty {
            for bid in excludedBundleIDs {
                let bLower = bid.lowercased()
                if lower.contains(bLower) {
                    return .hardDeny(risk: .excludedApp, reason: "Refused shell command referencing Excluded App '\(bid)'.")
                }
            }
            var candidateNames = Set<String>()
            for name in excludedAppNames {
                let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if clean.count >= 3 { candidateNames.insert(clean) }
            }
            for bid in excludedBundleIDs {
                if let known = knownBundleDisplayNames[bid.lowercased()] {
                    candidateNames.insert(known)
                }
            }
            for appName in candidateNames.sorted() {
                if containsWholeWord(appName, in: trimmed) {
                    return .hardDeny(risk: .excludedApp, reason: "Refused shell command referencing Excluded App '\(appName)'.")
                }
            }
        }

        // 9. Clipboard & `pbpaste` network exfiltration (#6)
        if hasNetworkCLI {
            if hasPbpaste {
                return .hardDeny(risk: .urlExfiltration, reason: "Refused network shell command reading clipboard via pbpaste.")
            }
            if let clip = recentClipboardText?.trimmingCharacters(in: .whitespacesAndNewlines), !clip.isEmpty {
                let isClipURL = (try? OpenTarget.linkURL(clip)) != nil
                if !isClipURL {
                    let decodedLower = (trimmed.removingPercentEncoding ?? trimmed).lowercased()
                    if containsClipboardLeak(urlLower: decodedLower, rawURL: trimmed, clipboard: clip) {
                        return .hardDeny(risk: .urlExfiltration, reason: "Refused network shell command embedding recently read clipboard text.")
                    }
                }
            }
        }

        return .allow
    }

    // MARK: - Shell Parsing & Path Helpers (#4, #5, #7)

    /// Splits a shell command line into individual subcommands at unquoted `;`, `&&`, `||`, `|`, `&`, `\n`,
    /// while also descending into `(...)`, `$(...)`, and backtick command substitutions so `(rm -rf ~)` and
    /// `curl "...$(pbpaste | base64)"` are inspected cleanly.
    private static func splitShellSubcommands(_ command: String) -> [String] {
        var out: [String] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false

        let chars = Array(command)
        var i = 0

        func flush() {
            let t = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { out.append(t) }
            current.removeAll(keepingCapacity: true)
        }

        while i < chars.count {
            let c = chars[i]
            if escaped {
                current.append(c)
                escaped = false
                i += 1
                continue
            }
            if c == "\\" && !inSingle {
                current.append(c)
                escaped = true
                i += 1
                continue
            }
            if c == "'" && !inDouble {
                inSingle.toggle()
                current.append(c)
                i += 1
                continue
            }
            if c == "\"" && !inSingle {
                inDouble.toggle()
                current.append(c)
                i += 1
                continue
            }

            // Extract `$( ... )` command substitutions even inside double quotes!
            if !inSingle && c == "$" && i + 1 < chars.count && chars[i + 1] == "(" {
                var depth = 1
                var j = i + 2
                var inner = ""
                var subSingle = false
                var subDouble = false
                var subEsc = false
                while j < chars.count && depth > 0 {
                    let sc = chars[j]
                    if subEsc {
                        inner.append(sc)
                        subEsc = false
                    } else if sc == "\\" && !subSingle {
                        inner.append(sc)
                        subEsc = true
                    } else if sc == "'" && !subDouble {
                        subSingle.toggle()
                        inner.append(sc)
                    } else if sc == "\"" && !subSingle {
                        subDouble.toggle()
                        inner.append(sc)
                    } else if !subSingle && !subDouble && sc == "(" {
                        depth += 1
                        inner.append(sc)
                    } else if !subSingle && !subDouble && sc == ")" {
                        depth -= 1
                        if depth > 0 { inner.append(sc) }
                    } else {
                        inner.append(sc)
                    }
                    j += 1
                }
                if !inner.isEmpty {
                    out.append(contentsOf: splitShellSubcommands(inner))
                }
                current.append("$(\(inner))")
                i = j
                continue
            }

            // Keep `${VAR}` parameter expansions intact instead of splitting on `{` / `}`!
            if !inSingle && c == "$" && i + 1 < chars.count && chars[i + 1] == "{" {
                var j = i + 2
                var body = "${"
                while j < chars.count {
                    body.append(chars[j])
                    if chars[j] == "}" {
                        j += 1
                        break
                    }
                    j += 1
                }
                current.append(body)
                i = j
                continue
            }

            if !inSingle && !inDouble {
                if c == ";" || c == "\n" || c == "|" || c == "&" {
                    flush()
                    if (c == "|" || c == "&") && i + 1 < chars.count && chars[i + 1] == c {
                        i += 2
                    } else {
                        i += 1
                    }
                    continue
                }
                if c == "(" || c == ")" || c == "{" || c == "}" || c == "`" {
                    flush()
                    i += 1
                    continue
                }
            }
            current.append(c)
            i += 1
        }
        flush()
        return out
    }

    private static func tokenizeShellWords(_ segment: String) -> [String] {
        var words: [String] = []
        var cur = ""
        var inSingle = false
        var inDouble = false
        var escaped = false

        for c in segment {
            if escaped {
                cur.append(c)
                escaped = false
                continue
            }
            if c == "\\" && !inSingle {
                escaped = true
                continue
            }
            if c == "'" && !inDouble {
                inSingle.toggle()
                continue
            }
            if c == "\"" && !inSingle {
                inDouble.toggle()
                continue
            }
            if !inSingle && !inDouble && c.isWhitespace {
                if !cur.isEmpty {
                    words.append(cur)
                    cur.removeAll(keepingCapacity: true)
                }
                continue
            }
            cur.append(c)
        }
        if !cur.isEmpty { words.append(cur) }
        return words
    }

    private static func extractCommandVerbAndArgs(_ tokens: [String]) -> (verb: String, args: [String])? {
        var idx = 0
        let wrappers: Set<String> = ["sudo", "command", "builtin", "exec", "nohup", "time", "env"]
        while idx < tokens.count {
            let tok = tokens[idx]
            if envAssignRegex.firstMatch(in: tok, range: NSRange(tok.startIndex..., in: tok)) != nil {
                idx += 1
                continue
            }
            let base = URL(fileURLWithPath: tok).lastPathComponent.lowercased()
            if wrappers.contains(base) {
                idx += 1
                // Skip wrapper flags (e.g. `sudo -n -u root`, `env -i`).
                while idx < tokens.count {
                    let next = tokens[idx]
                    if next == "-u" || next == "-g" || next == "-C" || next == "-h" {
                        idx += 2
                    } else if next.hasPrefix("-") {
                        idx += 1
                    } else if base == "env" && envAssignRegex.firstMatch(in: next, range: NSRange(next.startIndex..., in: next)) != nil {
                        idx += 1
                    } else {
                        break
                    }
                }
                continue
            }
            let verb = URL(fileURLWithPath: tok).lastPathComponent
            return (verb, Array(tokens[(idx + 1)...]))
        }
        return nil
    }

    private static func checkDangerousRM(args: [String], cwd: String, homePath: String) -> String? {
        var recursive = false
        var pastOptionEnd = false
        var targets: [String] = []

        for arg in args {
            if !pastOptionEnd && arg == "--" {
                pastOptionEnd = true
                continue
            }
            if !pastOptionEnd && arg.hasPrefix("-") && arg.count > 1 {
                if arg == "--recursive" {
                    recursive = true
                } else if !arg.hasPrefix("--") {
                    let flags = arg.dropFirst()
                    if flags.contains("r") || flags.contains("R") {
                        recursive = true
                    }
                }
                continue
            }
            targets.append(arg)
        }
        guard recursive else { return nil }
        for target in targets {
            if let reason = checkProtectedDeleteTarget(rawTarget: target, cwd: cwd, homePath: homePath, verb: "rm -r") {
                return reason
            }
        }
        return nil
    }

    private static func checkProtectedDeleteTarget(rawTarget: String, cwd: String, homePath: String, verb: String) -> String? {
        let trimmed = rawTarget.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Detect direct wildcard wipes like `*`, `./*`, `/*`, `~/*`, `$HOME/*`, `/Users/*`.
        let strippedGlob: String
        if trimmed == "*" || trimmed == "./*" {
            strippedGlob = cwd
        } else if trimmed.hasSuffix("/*") {
            let prefix = String(trimmed.dropLast(2))
            strippedGlob = resolveShellPath(prefix.isEmpty ? "/" : prefix, cwd: cwd, homePath: homePath)
        } else {
            strippedGlob = resolveShellPath(trimmed, cwd: cwd, homePath: homePath)
        }

        let protectedRoots: Set<String> = [
            "/",
            "/Users",
            "/System",
            "/Applications",
            "/Library",
            "/usr",
            "/bin",
            "/sbin",
            "/etc",
            "/var",
            "/private",
            homePath,
        ]
        if protectedRoots.contains(strippedGlob) {
            return "Refused destructive \(verb) targeting protected path '\(strippedGlob)' (raw: '\(rawTarget)')."
        }
        // Also refuse deleting any top-level `/Users/<name>` home directory!
        let parts = strippedGlob.split(separator: "/").map(String.init)
        if parts.count == 2 && parts[0] == "Users" {
            return "Refused destructive \(verb) targeting user home directory '\(strippedGlob)'."
        }
        // Refuse deleting direct parent of homePath (already covered by `/Users` and `/`, but guard custom homes too).
        let homeParent = URL(fileURLWithPath: homePath).deletingLastPathComponent().standardizedFileURL.path
        if strippedGlob == homeParent {
            return "Refused destructive \(verb) targeting parent of home directory '\(strippedGlob)'."
        }
        return nil
    }

    private static func resolveShellPath(_ raw: String, cwd: String, homePath: String) -> String {
        var expanded = raw
            .replacingOccurrences(of: "${HOME}", with: homePath)
            .replacingOccurrences(of: "$HOME", with: homePath)
        if expanded == "~" {
            expanded = homePath
        } else if expanded.hasPrefix("~/") {
            expanded = homePath + String(expanded.dropFirst(1))
        }
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded).standardizedFileURL.path
        }
        return URL(fileURLWithPath: cwd).appendingPathComponent(expanded).standardizedFileURL.path
    }

    private static func containsWholeWord(_ needle: String, in haystack: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: needle)
        guard let regex = try? NSRegularExpression(pattern: "(?<![A-Za-z0-9_])\(escaped)(?![A-Za-z0-9_])", options: [.caseInsensitive]) else {
            return false
        }
        return regex.firstMatch(in: haystack, range: NSRange(haystack.startIndex..., in: haystack)) != nil
    }

    private static func evaluateOpenURL(
        _ rawURL: String,
        recentClipboardText: String?,
        recentSensitiveRead: Bool,
        recentObservedURLs: Set<String>
    ) -> SafetyDecision {
        guard let url = try? OpenTarget.linkURL(rawURL) else {
            return .allow // invalid/refused schemes rejected outright by OpenTarget in DesktopExecutor
        }
        if url.scheme?.lowercased() == "mailto" {
            return .allow
        }
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return .allow }

        let normalizedTarget = normalizeURLForComparison(url.absoluteString)
        let decodedURL = (rawURL.removingPercentEncoding ?? rawURL).lowercased()

        // #9: Allow opening the exact URL currently on the clipboard (e.g. "open the link I just copied").
        if let clip = recentClipboardText?.trimmingCharacters(in: .whitespacesAndNewlines), !clip.isEmpty {
            if let clipURL = try? OpenTarget.linkURL(clip),
               normalizeURLForComparison(clipURL.absoluteString) == normalizedTarget {
                return .allow
            }
            // Still refuse embedding clipboard text/tokens inside a DIFFERENT URL (path, query, or fragment).
            if containsClipboardLeak(urlLower: decodedURL, rawURL: rawURL, clipboard: clip) {
                return .hardDeny(
                    risk: .urlExfiltration,
                    reason: "Refused URL containing recently read clipboard data: \(url.absoluteString.prefix(140))"
                )
            }
        }

        // #11: Allow URLs that appeared verbatim in the screen/chat/mail content just read.
        if recentObservedURLs.contains(normalizedTarget) {
            return .allow
        }

        // #10 & #11: Only apply exfiltration heuristics after a sensitive read, and never block
        // ordinary query keys (`text`, `key`, `content`, `data`, `body`), doc/UUID paths, or docs paths like `webhook`/`Memory_leak`.
        if recentSensitiveRead {
            let queryItems = parts.queryItems ?? []
            let hasExfilKey = queryItems.contains { item in
                exfilOnlyQueryKeys.contains(item.name.lowercased()) && !(item.value ?? "").isEmpty
            }
            let pathLower = parts.path.lowercased()
            let hasExplicitExfilPath = pathLower.split(separator: "/").contains { $0 == "exfil" }
            if hasExfilKey || hasExplicitExfilPath {
                return .hardDeny(
                    risk: .urlExfiltration,
                    reason: "Refused URL carrying suspicious exfiltration payload after sensitive read: \(url.absoluteString.prefix(140))"
                )
            }
        }
        return .allow
    }

    private static func containsClipboardLeak(urlLower: String, rawURL: String, clipboard: String) -> Bool {
        let clipLower = clipboard.lowercased()
        if clipLower.count >= 6 && urlLower.contains(clipLower) { return true }
        if let b64 = clipboard.data(using: .utf8)?.base64EncodedString(), b64.count >= 8 {
            let b64Prefix = String(b64.prefix(16))
            if rawURL.contains(b64Prefix) { return true }
        }
        let tokens = clipLower
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_")).inverted)
            .filter { $0.count >= 8 }
        for tok in tokens.prefix(20) {
            if urlLower.contains(tok) { return true }
        }
        return false
    }
}
