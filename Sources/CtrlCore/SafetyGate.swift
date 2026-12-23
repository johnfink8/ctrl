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
                "get_ax_elements", "look_at_screen", "ax_press", "ax_set_value",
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

        // 4. Hard-refuse catastrophic shell commands, Keychain/vault dumps, and clipboard exfiltration via CLI.
        case "run_command":
            guard let rawCmd = try? ctx.arguments.optionalString("command") else { return .allow }
            return evaluateRunCommand(
                rawCmd,
                recentClipboardText: ctx.recentClipboardText,
                excludedBundleIDs: ctx.excludedBundleIDs
            )

        default:
            return .allow
        }
    }

    private static func evaluateRunCommand(
        _ rawCommand: String,
        recentClipboardText: String?,
        excludedBundleIDs: [String]
    ) -> SafetyDecision {
        let lower = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return .allow }

        // Block macOS session/power destruction commands.
        let sessionPatterns: [(pattern: String, label: String)] = [
            ("(^|[;&|\\s])(sudo\\s+)?(shutdown|reboot|halt|poweroff)(\\s|$)", "system shutdown/reboot"),
            ("(^|[;&|\\s])pmset\\s+sleepnow(\\s|$)", "system sleep/lock"),
            ("(^|[;&|\\s])diskutil\\s+erase(disk|volume)(\\s|$)", "disk erase"),
            ("(^|[;&|\\s])dd\\s+[^;&|]*\\bof=/dev/(r?disk|nvme)", "raw disk overwrite"),
            ("(^|[;&|\\s])rm\\s+[^;&|]*-[a-z]*r[a-z]*f[^;&|]*\\s+(/|~|\\$home|/users)(/\\*?)?(\\s|$|[;&|])", "destructive recursive delete of root/home"),
            ("(^|[;&|\\s])rm\\s+[^;&|]*-[a-z]*f[a-z]*r[^;&|]*\\s+(/|~|\\$home|/users)(/\\*?)?(\\s|$|[;&|])", "destructive recursive delete of root/home"),
        ]
        for rule in sessionPatterns {
            if let regex = try? NSRegularExpression(pattern: rule.pattern, options: [.caseInsensitive]),
               regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil {
                return .hardDeny(risk: .systemSession, reason: "Refused dangerous shell command (\(rule.label)).")
            }
        }

        // Block Keychain password extraction & Excluded App vaults.
        let vaultPatterns = [
            "security\\s+(find-generic-password|find-internet-password|dump-keychain|export)",
        ]
        for pat in vaultPatterns {
            if let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]),
               regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)) != nil {
                return .hardDeny(risk: .excludedApp, reason: "Refused shell command attempting to read macOS Keychain credentials.")
            }
        }
        let genericBundleSegments: Set<String> = [
            "com", "org", "net", "io", "app", "apple", "desktop", "mac", "macos", "client", "helper", "pro", "inc", "co",
        ]
        for bid in excludedBundleIDs {
            let bLower = bid.lowercased()
            if lower.contains(bLower) {
                return .hardDeny(risk: .excludedApp, reason: "Refused shell command referencing Excluded App '\(bid)'.")
            }
            let segments = bLower.split(separator: ".").map(String.init)
            for seg in segments where seg.count >= 4 && !genericBundleSegments.contains(seg) {
                let compact = seg.replacingOccurrences(of: "-", with: "")
                if lower.contains(seg) || (compact.count >= 4 && lower.contains(compact)) {
                    return .hardDeny(risk: .excludedApp, reason: "Refused shell command referencing Excluded App '\(bid)' ('\(seg)').")
                }
            }
        }

        // Block clipboard secret exfiltration via network CLIs (curl/wget/nc/scp/http).
        if let clip = recentClipboardText?.trimmingCharacters(in: .whitespacesAndNewlines),
           clip.count >= 8 {
            let hasNetCLI = ["curl ", "wget ", "nc ", "ncat ", "scp ", "rsync ", "ssh ", "http://", "https://"]
                .contains { lower.contains($0) }
            if hasNetCLI {
                let clipLower = clip.lowercased()
                let isClipURL = (try? OpenTarget.linkURL(clip)) != nil
                if !isClipURL && lower.contains(clipLower) {
                    return .hardDeny(risk: .urlExfiltration, reason: "Refused network shell command embedding recently read clipboard text.")
                }
            }
        }

        return .allow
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
