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
                "get_ax_elements", "open_app", "query_app", "look_at_screen", "capture_image",
                "menu_bar", "windows", "browser", "pointer", "click_point",
            ].contains(ctx.toolName)
            let actsOnFrontmost = [
                "get_ax_elements", "look_at_screen", "capture_image", "ax_press", "ax_set_value", "ax_text",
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
            if actsOnFrontmost && (explicitAppArg == nil || (ctx.toolName != "open_app" && ctx.toolName != "capture_image")) {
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
    /// Parses subcommands in command position (including inside loops, `if`/`then`, `zsh -c`, `eval`,
    /// `xargs`, `find -exec`, and isolated subshells), strips heredoc bodies, resolves `rm`/`find`
    /// targets case-insensitively against effective `cwd`, enforces Excluded Apps on app-interacting
    /// commands, blocks `open -a`/`open http...` and `defaults write com.ctrl.app`, and catches
    /// clipboard/`pbpaste` exfiltration.
    private static func evaluateRunCommand(
        _ rawCommand: String,
        explicitCwd: String?,
        defaultCwd: String?,
        frontmostAppName: String?,
        frontmostBundleID: String?,
        recentClipboardText: String?,
        excludedBundleIDs: [String],
        excludedAppNames: [String],
        recursionDepth: Int = 0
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

        // Finding #14: Strip heredoc body lines before command parsing so commit messages / input text
        // starting with `shutdown` aren't parsed as shell commands.
        let commandWithoutHeredocs = stripHeredocBodies(trimmed)
        let parsedSegments = splitShellSubcommandsStructured(commandWithoutHeredocs)
        var hasNetworkCLI = lower.contains("http://") || lower.contains("https://")
        var hasPbpaste = false
        var hasAppControlVerb = false
        let networkVerbs: Set<String> = ["curl", "wget", "nc", "ncat", "scp", "rsync", "ssh", "sftp", "ftp"]
        let powerVerbs: Set<String> = ["shutdown", "reboot", "halt", "poweroff"]
        let keychainActions: Set<String> = ["find-generic-password", "find-internet-password", "dump-keychain", "export"]
        let nestedShells: Set<String> = ["sh", "zsh", "bash", "dash", "ksh"]
        let appControlVerbs: Set<String> = ["open", "osascript", "screencapture", "killall", "pkill", "launchctl", "defaults", "sqlite3", "plutil", "lsappinfo"]

        var prevCwd = effectiveCwd
        var cwdStack: [String] = []
        var prevPipedSegment: String? = nil

        for seg in parsedSegments {
            switch seg.kind {
            case .enterSubshell:
                cwdStack.append(effectiveCwd)
                continue
            case .exitSubshell:
                if let saved = cwdStack.popLast() { effectiveCwd = saved }
                continue
            case .command(let cmdText, let pipedFromPrevious):
                let tokens = tokenizeShellWords(cmdText)
                guard let (verb, args) = extractCommandVerbAndArgs(tokens) else {
                    prevPipedSegment = cmdText
                    continue
                }
                let verbLower = verb.lowercased()
                let argsLower = args.map { $0.lowercased() }

                if networkVerbs.contains(verbLower) { hasNetworkCLI = true }
                if verbLower == "pbpaste" { hasPbpaste = true }
                if appControlVerbs.contains(verbLower) { hasAppControlVerb = true }

                // Finding #7 & #8: Recursively inspect `zsh -c '...'`, `bash -c '...'`, `sh -c '...'`, and `eval '...'`!
                if recursionDepth < 4 {
                    if nestedShells.contains(verbLower),
                       let cIdx = args.firstIndex(where: { $0 == "-c" || ($0.hasPrefix("-") && !$0.hasPrefix("--") && $0.contains("c")) }),
                       cIdx + 1 < args.count {
                        let innerCmd = args[cIdx + 1]
                        let innerDec = evaluateRunCommand(
                            innerCmd,
                            explicitCwd: effectiveCwd,
                            defaultCwd: defaultCwd,
                            frontmostAppName: frontmostAppName,
                            frontmostBundleID: frontmostBundleID,
                            recentClipboardText: recentClipboardText,
                            excludedBundleIDs: excludedBundleIDs,
                            excludedAppNames: excludedAppNames,
                            recursionDepth: recursionDepth + 1
                        )
                        if case .hardDeny = innerDec { return innerDec }
                    } else if verbLower == "eval", !args.isEmpty {
                        let innerCmd = args.joined(separator: " ")
                        let innerDec = evaluateRunCommand(
                            innerCmd,
                            explicitCwd: effectiveCwd,
                            defaultCwd: defaultCwd,
                            frontmostAppName: frontmostAppName,
                            frontmostBundleID: frontmostBundleID,
                            recentClipboardText: recentClipboardText,
                            excludedBundleIDs: excludedBundleIDs,
                            excludedAppNames: excludedAppNames,
                            recursionDepth: recursionDepth + 1
                        )
                        if case .hardDeny = innerDec { return innerDec }
                    }
                }

                // Track `cd <target>` within chained commands (handling `cd -` properly without going to `$HOME`,
                // and isolating subshell `(cd ~ && ls); ...` via `cwdStack` — Finding #14).
                if verbLower == "cd" {
                    let nonOptionArgs = args.filter { $0 == "-" || !$0.hasPrefix("-") }
                    if let dest = nonOptionArgs.first {
                        if dest == "-" {
                            let tmp = effectiveCwd
                            effectiveCwd = prevCwd
                            prevCwd = tmp
                        } else {
                            prevCwd = effectiveCwd
                            effectiveCwd = resolveShellPath(dest, cwd: effectiveCwd, homePath: homePath)
                        }
                    } else {
                        prevCwd = effectiveCwd
                        effectiveCwd = homePath
                    }
                    prevPipedSegment = cmdText
                    continue
                }

                // 1. Power / session destruction (command position only)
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

                // 3. Recursive `rm` resolving targets case-insensitively & catching unresolved vars (#7)
                if verbLower == "rm" {
                    if let rmReason = checkDangerousRM(args: args, cwd: effectiveCwd, homePath: homePath) {
                        return .hardDeny(risk: .systemSession, reason: rmReason)
                    }
                }

                // 3b. Finding #7: `... | xargs rm -rf` (extract inner rm command and check piped target / recursive rm!)
                if verbLower == "xargs" {
                    if let rmIdx = args.firstIndex(where: { URL(fileURLWithPath: $0).lastPathComponent.lowercased() == "rm" }) {
                        let rmArgs = Array(args[(rmIdx + 1)...])
                        if rmHasRecursiveFlag(rmArgs) {
                            // Check any explicit args + any paths mentioned in the piped upstream segment (or refuse unknown piped recursive rm).
                            if let rmReason = checkDangerousRM(args: rmArgs, cwd: effectiveCwd, homePath: homePath) {
                                return .hardDeny(risk: .systemSession, reason: rmReason)
                            }
                            if pipedFromPrevious, let up = prevPipedSegment {
                                let upTokens = tokenizeShellWords(up)
                                for tok in upTokens.dropFirst() {
                                    if let why = checkProtectedDeleteTarget(rawTarget: tok, cwd: effectiveCwd, homePath: homePath, verb: "xargs rm -r") {
                                        return .hardDeny(risk: .systemSession, reason: why)
                                    }
                                }
                                // Even if upstream doesn't literally name a path (e.g. `cat list | xargs rm -rf`),
                                // check if effectiveCwd is protected!
                                if let why = checkProtectedDeleteTarget(rawTarget: effectiveCwd, cwd: effectiveCwd, homePath: homePath, verb: "xargs rm -r") {
                                    return .hardDeny(risk: .systemSession, reason: why)
                                }
                            }
                        }
                    }
                }

                // 4. `find <root/home> ... -delete` OR `find <root/home> ... -exec rm ...` (#7)
                if verbLower == "find" {
                    let hasDelete = argsLower.contains("-delete")
                    let hasExecRM: Bool = {
                        for (idx, a) in argsLower.enumerated() where a == "-exec" || a == "-execdir" {
                            if idx + 1 < args.count,
                               URL(fileURLWithPath: args[idx + 1]).lastPathComponent.lowercased() == "rm" {
                                return true
                            }
                        }
                        return false
                    }()
                    if hasDelete || hasExecRM {
                        var roots: [String] = []
                        for a in args {
                            if a.hasPrefix("-") || a == "(" || a == "!" { break }
                            roots.append(a)
                        }
                        if roots.isEmpty { roots = ["."] }
                        for r in roots {
                            if let why = checkProtectedDeleteTarget(
                                rawTarget: r,
                                cwd: effectiveCwd,
                                homePath: homePath,
                                verb: hasExecRM ? "find -exec rm" : "find -delete"
                            ) {
                                return .hardDeny(risk: .systemSession, reason: why)
                            }
                        }
                    }
                }

                // 5. Keychain credential extraction
                if verbLower == "security", argsLower.contains(where: { keychainActions.contains($0) }) {
                    return .hardDeny(risk: .excludedApp, reason: "Refused shell command attempting to read macOS Keychain credentials.")
                }

                // 6. Self-protection against `defaults write/delete/import com.ctrl.app`
                if verbLower == "defaults" {
                    let mutating = argsLower.contains("write") || argsLower.contains("delete") || argsLower.contains("import")
                    if mutating && argsLower.contains(where: { $0.contains("com.ctrl.app") }) {
                        return .hardDeny(risk: .excludedApp, reason: "Refused shell command modifying ctrl's own preferences (com.ctrl.app).")
                    }
                }

                // 7. `open -a` / `open -b` / `open http...` bypasses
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

                prevPipedSegment = cmdText
            }
        }

        // 8. Excluded Apps check:
        //    - Full bundle IDs (e.g. `com.1password.1password`) are ALWAYS blocked everywhere.
        //    - Plain English display names (`Messages`, `Mail`, `Slack`) are checked ONLY when the command
        //      uses an app-interacting verb (`open`, `osascript`, `screencapture`, `killall`, `pkill`, etc.)
        //      so `rg messages src`, `cat mail.txt`, and `git log --grep slack` work cleanly (Finding #14)!
        if !excludedBundleIDs.isEmpty {
            for bid in excludedBundleIDs {
                let bLower = bid.lowercased()
                if lower.contains(bLower) {
                    return .hardDeny(risk: .excludedApp, reason: "Refused shell command referencing Excluded App '\(bid)'.")
                }
            }
            if hasAppControlVerb {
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
        }

        // 9. Clipboard & `pbpaste` network exfiltration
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

    // MARK: - Shell Parsing & Path Helpers

    private enum ShellSegmentKind {
        case enterSubshell
        case exitSubshell
        case command(String, pipedFromPrevious: Bool)
    }

    private struct ShellSegment {
        let kind: ShellSegmentKind
    }

    /// Finding #14: Removes heredoc body lines (`<<EOF ... EOF` / `<<-'EOF' ... EOF`) so plain text input
    /// (e.g. a `git commit -F -` message line starting with `shutdown`) is not parsed as shell commands.
    private static func stripHeredocBodies(_ command: String) -> String {
        guard command.contains("<<") && command.contains("\n") else { return command }
        let lines = command.components(separatedBy: "\n")
        var out: [String] = []
        var activeDelim: String? = nil
        for line in lines {
            if let delim = activeDelim {
                if line.trimmingCharacters(in: .whitespaces) == delim {
                    activeDelim = nil
                }
                continue
            }
            out.append(line)
            if let range = line.range(of: "<<") {
                var rest = line[range.upperBound...].trimmingCharacters(in: .whitespaces)
                if rest.hasPrefix("-") { rest = rest.dropFirst().trimmingCharacters(in: .whitespaces) }
                // Ignore `<<<` here-strings
                if rest.hasPrefix("<") { continue }
                let token = rest.split(whereSeparator: { $0.isWhitespace || $0 == ";" || $0 == "&" || $0 == "|" }).first.map(String.init) ?? ""
                let unquoted = token.trimmingCharacters(in: CharacterSet(charactersIn: "'\""))
                if !unquoted.isEmpty {
                    activeDelim = unquoted
                }
            }
        }
        return out.joined(separator: "\n")
    }

    /// Splits a shell command line into structured segments preserving subshell `( ... )` boundaries
    /// (so `cd` inside `(...)` does not leak out), pipe continuity (for `xargs`), and `$(...)` substitutions.
    private static func splitShellSubcommandsStructured(_ command: String) -> [ShellSegment] {
        var out: [ShellSegment] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        var nextIsPiped = false

        let chars = Array(command)
        var i = 0

        func flush(pipedAfter: Bool = false) {
            let t = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty {
                out.append(ShellSegment(kind: .command(t, pipedFromPrevious: nextIsPiped)))
            }
            current.removeAll(keepingCapacity: true)
            nextIsPiped = pipedAfter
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
                    out.append(ShellSegment(kind: .enterSubshell))
                    out.append(contentsOf: splitShellSubcommandsStructured(inner))
                    out.append(ShellSegment(kind: .exitSubshell))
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
                if c == ";" || c == "\n" {
                    flush(pipedAfter: false)
                    i += 1
                    continue
                }
                if c == "|" || c == "&" {
                    let isDouble = (i + 1 < chars.count && chars[i + 1] == c)
                    let isPipe = (c == "|" && !isDouble)
                    flush(pipedAfter: isPipe)
                    i += isDouble ? 2 : 1
                    continue
                }
                if c == "(" {
                    flush(pipedAfter: false)
                    out.append(ShellSegment(kind: .enterSubshell))
                    i += 1
                    continue
                }
                if c == ")" {
                    flush(pipedAfter: false)
                    out.append(ShellSegment(kind: .exitSubshell))
                    i += 1
                    continue
                }
                if c == "{" || c == "}" || c == "`" {
                    flush(pipedAfter: false)
                    i += 1
                    continue
                }
            }
            current.append(c)
            i += 1
        }
        flush(pipedAfter: false)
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
        // Finding #7: Skip shell control-flow keywords (`then`, `do`, `else`, `elif`, `if`, `!`, etc.)
        // and wrapper binaries (`sudo`, `nice`, `nohup`, `time`, `env`, `command`, `builtin`, `exec`).
        let controlKeywords: Set<String> = ["if", "then", "elif", "else", "fi", "do", "done", "while", "until", "!"]
        let wrappers: Set<String> = ["sudo", "command", "builtin", "exec", "nohup", "time", "env", "nice", "ionice", "stdbuf"]

        if let first = tokens.first?.lowercased(), first == "for" || first == "case" || first == "select" {
            // Loop/case header (`for f in *`) is not an executable command itself; body follows in next segment after `;` / `do`.
            return nil
        }

        while idx < tokens.count {
            let tok = tokens[idx]
            let lowerTok = tok.lowercased()
            if controlKeywords.contains(lowerTok) {
                idx += 1
                continue
            }
            if envAssignRegex.firstMatch(in: tok, range: NSRange(tok.startIndex..., in: tok)) != nil {
                idx += 1
                continue
            }
            let base = URL(fileURLWithPath: tok).lastPathComponent.lowercased()
            if wrappers.contains(base) {
                idx += 1
                // Skip wrapper flags (e.g. `sudo -n -u root`, `nice -n 10`, `env -i`).
                while idx < tokens.count {
                    let next = tokens[idx]
                    if next == "-u" || next == "-g" || next == "-C" || next == "-h" || (base == "nice" && next == "-n") {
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

    private static func rmHasRecursiveFlag(_ args: [String]) -> Bool {
        for arg in args {
            if arg == "--" { break }
            if arg == "--recursive" { return true }
            if arg.hasPrefix("-") && !arg.hasPrefix("--") && arg.count > 1 {
                let flags = arg.dropFirst()
                if flags.contains("r") || flags.contains("R") { return true }
            }
        }
        return false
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

        // Finding #7: Refuse recursive rm/delete on unresolved shell variables (`$D`, `${DIR}`, `$f` in home/root)
        // when the variable is NOT `$HOME` / `${HOME}` (which we expand below).
        let afterHomeSub = trimmed
            .replacingOccurrences(of: "${HOME}", with: homePath)
            .replacingOccurrences(of: "$HOME", with: homePath)
        if afterHomeSub.contains("$") {
            return "Refused destructive \(verb) on unresolved shell variable '\(rawTarget)' (pass an explicit literal path)."
        }

        // Normalize trailing slashes & wildcard wipes (`*`, `./*`, `/*`, `~/*`, `~/*/`, `$HOME/*`, `/Users/*`).
        var normalizedRaw = afterHomeSub
        while normalizedRaw.count > 1 && normalizedRaw.hasSuffix("/") {
            normalizedRaw.removeLast()
        }
        let strippedGlob: String
        if normalizedRaw == "*" || normalizedRaw == "./*" {
            strippedGlob = cwd
        } else if normalizedRaw.hasSuffix("/*") {
            let prefix = String(normalizedRaw.dropLast(2))
            strippedGlob = resolveShellPath(prefix.isEmpty ? "/" : prefix, cwd: cwd, homePath: homePath)
        } else {
            strippedGlob = resolveShellPath(normalizedRaw, cwd: cwd, homePath: homePath)
        }

        // Finding #7: Compare macOS paths case-insensitively (`APFS` default is case-insensitive, so `/users/john` == `/Users/john`).
        let lowerPath = strippedGlob.lowercased()
        let lowerHome = homePath.lowercased()
        let protectedRootsLower: Set<String> = [
            "/",
            "/users",
            "/system",
            "/applications",
            "/library",
            "/usr",
            "/bin",
            "/sbin",
            "/etc",
            "/var",
            "/private",
            lowerHome,
        ]
        if protectedRootsLower.contains(lowerPath) {
            return "Refused destructive \(verb) targeting protected path '\(strippedGlob)' (raw: '\(rawTarget)')."
        }
        // Refuse deleting any top-level `/Users/<name>` home directory (case-insensitive)!
        let parts = lowerPath.split(separator: "/").map(String.init)
        if parts.count == 2 && parts[0] == "users" {
            return "Refused destructive \(verb) targeting user home directory '\(strippedGlob)'."
        }
        let homeParentLower = URL(fileURLWithPath: homePath).deletingLastPathComponent().standardizedFileURL.path.lowercased()
        if lowerPath == homeParentLower {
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
        } else if expanded.hasPrefix("~") {
            // Finding #7: Resolve `~username` / `~username/...` (e.g. `~johnfink`) to `/Users/<username>`!
            let rest = String(expanded.dropFirst(1))
            if let slashIdx = rest.firstIndex(of: "/") {
                let user = String(rest[..<slashIdx])
                let tail = String(rest[slashIdx...])
                if !user.isEmpty { expanded = "/Users/\(user)\(tail)" }
            } else if !rest.isEmpty {
                expanded = "/Users/\(rest)"
            }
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
