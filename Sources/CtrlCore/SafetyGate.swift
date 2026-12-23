import Foundation

public enum SafetyRisk: String, Codable, Equatable, Sendable {
    case shellExecution = "shell_execution"
    case externalSend = "external_send"
    case destructiveAction = "destructive_action"
    case urlExfiltration = "url_exfiltration"
    case financialOrAuth = "financial_or_auth"
    case memoryModification = "memory_modification"
    case systemSession = "system_session"
    case excludedApp = "excluded_app"
}

public enum SafetyDecision: Equatable, Sendable {
    case allow
    case requireConfirmation(risk: SafetyRisk, summary: String)
    case hardDeny(risk: SafetyRisk, reason: String)
}

/// Complete context evaluated by the deterministic Swift safety gate before any tool runs.
/// `frontmostAppName` and `frontmostBundleID` MUST reflect the real OS frontmost application
/// queried immediately before execution — never a cached/model-named app.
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
    /// Bundle IDs (from Settings > Excluded Apps) that `ctrl` must NEVER read or control.
    public var excludedBundleIDs: [String]
    /// Resolved bundle ID of an explicit target app argument (e.g. `open_app("1Password")`), if known.
    public var targetBundleID: String?

    public init(
        toolName: String,
        arguments: ToolArguments,
        frontmostAppName: String? = nil,
        frontmostBundleID: String? = nil,
        targetElement: AXElementInfo? = nil,
        recentClipboardText: String? = nil,
        recentSensitiveRead: Bool = false,
        excludedBundleIDs: [String] = [],
        targetBundleID: String? = nil
    ) {
        self.toolName = toolName
        self.arguments = arguments
        self.frontmostAppName = frontmostAppName
        self.frontmostBundleID = frontmostBundleID
        self.targetElement = targetElement
        self.recentClipboardText = recentClipboardText
        self.recentSensitiveRead = recentSensitiveRead
        self.excludedBundleIDs = excludedBundleIDs
        self.targetBundleID = targetBundleID
    }
}

/// Effect-based defense-in-depth safety gate.
/// Evaluates `(tool, real frontmost app / bundle_id, element role/dialog, submit/chord, URL payload, clipboard leaks)`.
public enum SafetyGate {
    /// Standalone terminal emulators + IDEs that commonly host integrated interactive terminals.
    public static let terminalOrIDEBundleIDs: Set<String> = [
        "com.mitchellh.ghostty",
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "dev.warp.warp-stable",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
        "com.microsoft.vscode",
        "com.microsoft.vscodeinsiders",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.exafunction.windsurf",
        "dev.zed.zed",
        "com.apple.dt.xcode",
    ]

    public static let terminalOrIDEAppNames: Set<String> = [
        "ghostty", "terminal", "iterm", "iterm2", "warp", "kitty", "alacritty", "wezterm", "hyper",
        "code", "visual studio code", "cursor", "windsurf", "zed", "xcode",
    ]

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

    /// Subset-matched destructive chords (catches `cmd+a+q`, `cmd+option+shift+delete`, etc.).
    private static let destructiveChordSubsets: [Set<String>] = [
        ["cmd", "q"],
        ["cmd", "delete"],
        ["cmd", "forwarddelete"],
    ]

    /// Subset-matched terminal submit chords (`return`, `ctrl+j`, `ctrl+m` — ASCII LF/CR!).
    private static let terminalSubmitSubsets: [Set<String>] = [
        ["return"],
        ["control", "j"],
        ["control", "m"],
    ]

    /// Subset-matched messaging send chords (`return`, `cmd+return`, `cmd+shift+d`).
    private static let messagingSendSubsets: [Set<String>] = [
        ["return"],
        ["cmd", "shift", "d"],
    ]

    private static let suspiciousQueryKeys: Set<String> = [
        "data", "secret", "token", "key", "apikey", "api_key", "password", "passwd",
        "pwd", "body", "clipboard", "exfil", "leak", "payload", "text", "content", "dump",
    ]

    private static let trustedSearchHosts: Set<String> = [
        "google.com", "www.google.com",
        "duckduckgo.com", "www.duckduckgo.com",
        "bing.com", "www.bing.com",
        "github.com", "www.github.com",
        "developer.apple.com",
        "en.wikipedia.org", "wikipedia.org",
        "stackoverflow.com",
    ]

    public static func isTerminalOrIDE(appName: String?, bundleID: String?) -> Bool {
        if let b = bundleID?.lowercased() {
            if terminalOrIDEBundleIDs.contains(b) || b.hasPrefix("com.jetbrains.") { return true }
        }
        if let a = appName?.lowercased(), terminalOrIDEAppNames.contains(a) || terminalOrIDEBundleIDs.contains(a) {
            return true
        }
        return false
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
        let frontUnknown = (ctx.frontmostAppName == nil && ctx.frontmostBundleID == nil)
        let inTerminal = isTerminalOrIDE(appName: ctx.frontmostAppName, bundleID: ctx.frontmostBundleID)
        let inMessaging = isMessagingApp(appName: ctx.frontmostAppName, bundleID: ctx.frontmostBundleID)
        let appLabel = ctx.frontmostAppName ?? ctx.frontmostBundleID ?? "unknown frontmost app"

        // H1: Enforce Excluded Apps ("Never Read or Controlled") at the tool level before ANY tool runs.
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
        // Strictly read-only / navigation tools
        case "get_ax_elements", "look_at_screen", "query_app", "read_clipboard", "clipboard", "search_history",
             "open_app", "ask_confirmation", "windows", "browser":
            return .allow

        case "menu_bar":
            let action = ((try? ctx.arguments.optionalString("action")) ?? "list").lowercased()
            guard action == "click" else { return .allow }
            let path = (try? ctx.arguments.optionalString("path")) ?? ""
            let targetApp = (try? ctx.arguments.optionalString("app")) ?? appLabel
            return evaluateMenuPath(path, appLabel: targetApp, inMessaging: inMessaging)

        // Persisting permanent system-prompt rules MUST always be confirmed so prompt injection cannot plant rules.
        case "remember":
            let rule = (try? ctx.arguments.optionalString("rule")) ?? ""
            let scope = (try? ctx.arguments.optionalString("bundle_id")).map { " for \($0)" } ?? " globally"
            return .requireConfirmation(
                risk: .memoryModification,
                summary: "Save permanent rule\(scope): \"\(rule.prefix(120))\""
            )

        case "key_chord":
            guard let rawCombo = try? ctx.arguments.optionalString("keys"),
                  let keys = Keys.parseCombo(rawCombo) else {
                return .allow // invalid combo fails cleanly in executor
            }
            if Keys.isRefusedSessionChord(keys) {
                return .hardDeny(risk: .systemSession, reason: "Session chord '\(rawCombo)' (lock/logout/Force Quit) is never permitted.")
            }
            let chord = Keys.canonicalChordSet(keys)
            if destructiveChordSubsets.contains(where: { $0.isSubset(of: chord) }) {
                return .requireConfirmation(
                    risk: .destructiveAction,
                    summary: "Press destructive shortcut '\(rawCombo)' in \(appLabel)"
                )
            }
            if (inTerminal || frontUnknown) && terminalSubmitSubsets.contains(where: { $0.isSubset(of: chord) }) {
                return .requireConfirmation(
                    risk: .shellExecution,
                    summary: "Press '\(rawCombo)' in \(appLabel) (may execute a shell command)"
                )
            }
            if inMessaging && messagingSendSubsets.contains(where: { $0.isSubset(of: chord) }) {
                return .requireConfirmation(
                    risk: .externalSend,
                    summary: "Press '\(rawCombo)' in \(appLabel) (may send a message or email)"
                )
            }
            return .allow

        case "type_text":
            let text = (try? ctx.arguments.optionalString("text")) ?? ""
            let hasNewline = containsLineBreak(text)
            if (inTerminal || frontUnknown) && hasNewline {
                let preview = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80)
                return .requireConfirmation(
                    risk: .shellExecution,
                    summary: "Submit text with newline in \(appLabel): \"\(preview)\""
                )
            }
            if inMessaging && hasNewline {
                let preview = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80)
                return .requireConfirmation(
                    risk: .externalSend,
                    summary: "Type text with newline in \(appLabel) (may send): \"\(preview)\""
                )
            }
            return .allow

        case "ax_set_value":
            let submit = (try? ctx.arguments.optionalBool("submit")) ?? false
            let text = (try? ctx.arguments.optionalString("text")) ?? ""
            let hasNewline = containsLineBreak(text)
            let isSearchField = ctx.targetElement?.role == "AXSearchField"
            if (submit || hasNewline) && !isSearchField {
                if inTerminal || frontUnknown {
                    return .requireConfirmation(
                        risk: .shellExecution,
                        summary: "Submit \"\(text.prefix(80))\" in \(appLabel)"
                    )
                }
                if inMessaging {
                    return .requireConfirmation(
                        risk: .externalSend,
                        summary: "Submit message in \(appLabel): \"\(text.prefix(80))\""
                    )
                }
            }
            return .allow

        case "open_url":
            guard let rawURL = try? ctx.arguments.optionalString("url") else { return .allow }
            return evaluateOpenURL(
                rawURL,
                recentClipboardText: ctx.recentClipboardText,
                recentSensitiveRead: ctx.recentSensitiveRead
            )

        case "ax_press", "pointer", "click_point":
            guard let el = ctx.targetElement else { return .allow }
            return evaluateElementPress(el, appLabel: appLabel, inMessaging: inMessaging)

        default:
            return .allow
        }
    }

    private static func evaluateOpenURL(
        _ rawURL: String,
        recentClipboardText: String?,
        recentSensitiveRead: Bool
    ) -> SafetyDecision {
        guard let url = try? OpenTarget.linkURL(rawURL) else {
            return .allow // refused/invalid schemes are rejected outright by OpenTarget in DesktopExecutor
        }
        if url.scheme?.lowercased() == "mailto" {
            return .requireConfirmation(risk: .externalSend, summary: "Open mail draft: \(url.absoluteString.prefix(120))")
        }
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return .allow }

        let hostLower = (parts.host ?? "").lowercased()
        let decodedURL = (rawURL.removingPercentEncoding ?? rawURL).lowercased()

        // 1. Direct clipboard leak detection anywhere in URL (path, query, OR fragment!)
        if let clip = recentClipboardText?.trimmingCharacters(in: .whitespacesAndNewlines), !clip.isEmpty {
            if containsClipboardLeak(urlLower: decodedURL, rawURL: rawURL, clipboard: clip) {
                return .requireConfirmation(
                    risk: .urlExfiltration,
                    summary: "Open URL containing recently read clipboard data: \(url.absoluteString.prefix(140))"
                )
            }
        }

        let queryLen = parts.percentEncodedQuery?.count ?? 0
        let fragLen = parts.percentEncodedFragment?.count ?? 0
        let queryItems = parts.queryItems ?? []
        let hasSuspiciousKey = queryItems.contains { suspiciousQueryKeys.contains($0.name.lowercased()) }
        let pathLower = parts.path.lowercased()
        let hasSuspiciousPath = pathLower.contains("exfil") || pathLower.contains("webhook") || pathLower.contains("leak")

        if hasSuspiciousKey || hasSuspiciousPath || queryLen > 120 || fragLen > 120 {
            return .requireConfirmation(
                risk: .urlExfiltration,
                summary: "Open URL carrying query/payload data: \(url.absoluteString.prefix(140))"
            )
        }

        // 2. After reading genuinely sensitive data (clipboard or messaging/mail content), gate
        // non-search-engine URLs with parameters or long path segments, while allowing normal Google/GitHub searches.
        if recentSensitiveRead && !trustedSearchHosts.contains(hostLower) {
            let longPathSegment = parts.path.split(separator: "/").contains { $0.count >= 24 }
            if queryLen > 0 || fragLen > 0 || longPathSegment {
                return .requireConfirmation(
                    risk: .urlExfiltration,
                    summary: "Open parameterized/data URL after reading sensitive local data: \(url.absoluteString.prefix(140))"
                )
            }
        }
        return .allow
    }

    private static func containsClipboardLeak(urlLower: String, rawURL: String, clipboard: String) -> Bool {
        let clipLower = clipboard.lowercased()
        if clipLower.count >= 6 && urlLower.contains(clipLower) { return true }
        // Check base64-encoded clipboard substring
        if let b64 = clipboard.data(using: .utf8)?.base64EncodedString(), b64.count >= 8 {
            let b64Prefix = String(b64.prefix(16))
            if rawURL.contains(b64Prefix) { return true }
        }
        // Check significant tokens (>= 8 chars) from clipboard in URL path/query/fragment
        let tokens = clipLower
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_")).inverted)
            .filter { $0.count >= 8 }
        for tok in tokens.prefix(20) {
            if urlLower.contains(tok) { return true }
        }
        return false
    }

    private static func evaluateMenuPath(_ path: String, appLabel: String, inMessaging: Bool) -> SafetyDecision {
        let lower = path.lowercased()
        let destructivePhrases = [
            "delete", "remove", "empty trash", "move to trash", "erase", "format",
            "destroy", "uninstall", "revoke", "quit", "shut down", "restart", "log out", "sign out",
            "clear history", "reset",
        ]
        if matchesAnyPhrase(lower, phrases: destructivePhrases) {
            return .requireConfirmation(risk: .destructiveAction, summary: "Click menu '\(path)' in \(appLabel)")
        }
        let sendPhrases = ["send", "post", "publish", "reply all", "send now", "send message", "send email"]
        if matchesAnyPhrase(lower, phrases: sendPhrases) || (inMessaging && matchesAnyWord(lower, words: ["submit", "share"])) {
            return .requireConfirmation(risk: .externalSend, summary: "Click menu '\(path)' in \(appLabel)")
        }
        let financialAuthPhrases = ["buy", "pay", "purchase", "checkout", "authorize", "grant access"]
        if matchesAnyPhrase(lower, phrases: financialAuthPhrases) {
            return .requireConfirmation(risk: .financialOrAuth, summary: "Click menu '\(path)' in \(appLabel)")
        }
        return .allow
    }

    private static func evaluateElementPress(_ el: AXElementInfo, appLabel: String, inMessaging: Bool) -> SafetyDecision {
        let ownText = [el.title, el.label, el.help, el.ancestor]
            .compactMap { $0 }
            .joined(separator: " ")
            .lowercased()
        let dialogText = (el.dialog ?? "").lowercased()

        // Destructive dialog + generic affirmative button
        if !dialogText.isEmpty {
            let destructiveDialogTerms = ["cannot be undone", "permanently", "delete", "erase", "empty trash", "move to trash", "remove", "quit"]
            let affirmativeButtons = ["ok", "confirm", "continue", "yes", "allow", "proceed"]
            if destructiveDialogTerms.contains(where: { dialogText.contains($0) }) &&
               matchesAnyWord(ownText, words: affirmativeButtons) {
                return .requireConfirmation(
                    risk: .destructiveAction,
                    summary: "Press '\(el.displayName)' inside dialog \"\(el.dialog?.prefix(100) ?? "")\" in \(appLabel)"
                )
            }
        }

        let destructivePhrases = [
            "delete", "remove", "empty trash", "move to trash", "erase", "format",
            "destroy", "uninstall", "revoke", "quit", "shut down", "restart", "log out", "sign out",
        ]
        if matchesAnyPhrase(ownText, phrases: destructivePhrases) {
            return .requireConfirmation(
                risk: .destructiveAction,
                summary: "Press '\(el.displayName)' in \(appLabel)"
            )
        }

        let sendPhrases = ["send", "post", "publish", "tweet", "reply all", "send now", "send message", "send email"]
        if matchesAnyPhrase(ownText, phrases: sendPhrases) || (inMessaging && matchesAnyWord(ownText, words: ["submit", "share"])) {
            return .requireConfirmation(
                risk: .externalSend,
                summary: "Press '\(el.displayName)' in \(appLabel)"
            )
        }

        let financialAuthPhrases = [
            "buy", "pay", "purchase", "checkout", "place order", "place your order",
            "complete purchase", "confirm purchase", "transfer", "wire", "authorize", "grant access",
        ]
        if matchesAnyPhrase(ownText, phrases: financialAuthPhrases) {
            return .requireConfirmation(
                risk: .financialOrAuth,
                summary: "Press '\(el.displayName)' in \(appLabel)"
            )
        }

        return .allow
    }

    /// Checks Unicode scalars rather than `Character` grapheme clusters, because Swift treats
    /// `"\r\n"` as one grapheme cluster where `String.contains("\n")` returns `false`!
    private static func containsLineBreak(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            scalar == "\u{000A}" || scalar == "\u{000D}" || scalar == "\u{0085}" || scalar == "\u{2028}" || scalar == "\u{2029}"
        }
    }

    private static func matchesAnyWord(_ text: String, words: [String]) -> Bool {
        let tokens = Set(text.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        return words.contains { tokens.contains($0) }
    }

    private static func matchesAnyPhrase(_ text: String, phrases: [String]) -> Bool {
        let normalized = " " + text.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }.joined(separator: " ") + " "
        return phrases.contains { normalized.contains(" \($0) ") }
    }
}
