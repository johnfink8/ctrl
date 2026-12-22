import Foundation

public enum SafetyRisk: String, Codable, Equatable, Sendable {
    case shellExecution = "shell_execution"
    case externalSend = "external_send"
    case destructiveAction = "destructive_action"
    case urlExfiltration = "url_exfiltration"
    case financialOrAuth = "financial_or_auth"
    case systemSession = "system_session"
}

public enum SafetyDecision: Equatable, Sendable {
    case allow
    case requireConfirmation(risk: SafetyRisk, summary: String)
    case hardDeny(risk: SafetyRisk, reason: String)
}

/// Complete context evaluated by the deterministic Swift safety gate before any tool runs.
public struct SafetyContext: Sendable {
    public var toolName: String
    public var arguments: ToolArguments
    public var targetAppName: String?
    public var targetBundleID: String?
    public var targetElement: AXElementInfo?
    /// True if the current turn recently read the clipboard or screen text (Rule of Two exfil guard).
    public var recentSensitiveRead: Bool

    public init(
        toolName: String,
        arguments: ToolArguments,
        targetAppName: String? = nil,
        targetBundleID: String? = nil,
        targetElement: AXElementInfo? = nil,
        recentSensitiveRead: Bool = false
    ) {
        self.toolName = toolName
        self.arguments = arguments
        self.targetAppName = targetAppName
        self.targetBundleID = targetBundleID
        self.targetElement = targetElement
        self.recentSensitiveRead = recentSensitiveRead
    }
}

/// Effect-based defense-in-depth safety gate.
/// Evaluates `(tool, target app / bundle_id, element role/dialog, submit/chord, URL payload)`
/// rather than relying solely on button labels.
public enum SafetyGate {
    public static let terminalBundleIDs: Set<String> = [
        "com.mitchellh.ghostty",
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "dev.warp.warp-stable",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "com.github.wez.wezterm",
        "co.zeit.hyper",
    ]

    public static let terminalAppNames: Set<String> = [
        "ghostty", "terminal", "iterm", "iterm2", "warp", "kitty", "alacritty", "wezterm", "hyper",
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

    private static let destructiveShortcutSets: [Set<String>] = [
        ["cmd", "q"],
        ["cmd", "delete"],
        ["cmd", "shift", "delete"],
        ["cmd", "forwarddelete"],
        ["cmd", "shift", "forwarddelete"],
    ]

    private static let sendShortcutSets: [Set<String>] = [
        ["return"],
        ["cmd", "return"],
        ["cmd", "shift", "d"], // Apple Mail Send
    ]

    private static let suspiciousQueryKeys: Set<String> = [
        "data", "secret", "token", "key", "apikey", "api_key", "password", "passwd",
        "pwd", "body", "clipboard", "exfil", "leak", "payload", "text", "content", "dump",
    ]

    public static func isTerminal(appName: String?, bundleID: String?) -> Bool {
        if let b = bundleID?.lowercased(), terminalBundleIDs.contains(b) { return true }
        if let a = appName?.lowercased(), terminalAppNames.contains(a) { return true }
        return false
    }

    public static func isMessagingApp(appName: String?, bundleID: String?) -> Bool {
        if let b = bundleID?.lowercased(), messagingBundleIDs.contains(b) { return true }
        if let a = appName?.lowercased(), messagingAppNames.contains(a) { return true }
        return false
    }

    public static func evaluate(_ ctx: SafetyContext) -> SafetyDecision {
        let inTerminal = isTerminal(appName: ctx.targetAppName, bundleID: ctx.targetBundleID)
        let inMessaging = isMessagingApp(appName: ctx.targetAppName, bundleID: ctx.targetBundleID)
        let appLabel = ctx.targetAppName ?? ctx.targetBundleID ?? "active app"

        switch ctx.toolName {
        // Read-only / non-mutating tools are always allowed.
        case "get_ax_elements", "look_at_screen", "query_app", "read_clipboard", "search_history", "remember", "open_app", "ask_confirmation":
            return .allow

        case "key_chord":
            guard let rawCombo = try? ctx.arguments.optionalString("keys"),
                  let keys = Keys.parseCombo(rawCombo) else {
                return .allow // invalid combo will fail cleanly in executor
            }
            if Keys.isRefusedSessionChord(keys) {
                return .hardDeny(risk: .systemSession, reason: "Session chord '\(rawCombo)' (lock/logout/Force Quit) is never permitted.")
            }
            let chord = Keys.canonicalChordSet(keys)
            if destructiveShortcutSets.contains(chord) {
                return .requireConfirmation(
                    risk: .destructiveAction,
                    summary: "Press destructive shortcut '\(rawCombo)' in \(appLabel)"
                )
            }
            if inTerminal && chord.contains("return") {
                return .requireConfirmation(
                    risk: .shellExecution,
                    summary: "Press '\(rawCombo)' in terminal \(appLabel) (may execute a shell command)"
                )
            }
            if inMessaging && sendShortcutSets.contains(chord) {
                return .requireConfirmation(
                    risk: .externalSend,
                    summary: "Press '\(rawCombo)' in \(appLabel) (may send a message or email)"
                )
            }
            return .allow

        case "type_text":
            let text = (try? ctx.arguments.optionalString("text")) ?? ""
            let hasNewline = text.contains("\n") || text.contains("\r")
            if inTerminal && hasNewline {
                let preview = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80)
                return .requireConfirmation(
                    risk: .shellExecution,
                    summary: "Submit command in terminal \(appLabel): \"\(preview)\""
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
            let isSearchField = ctx.targetElement?.role == "AXSearchField"
            if submit && !isSearchField {
                if inTerminal {
                    return .requireConfirmation(
                        risk: .shellExecution,
                        summary: "Submit \"\(text.prefix(80))\" in terminal \(appLabel)"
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
            return evaluateOpenURL(rawURL, recentSensitiveRead: ctx.recentSensitiveRead)

        case "ax_press":
            guard let el = ctx.targetElement else { return .allow }
            return evaluateElementPress(el, appLabel: appLabel, inMessaging: inMessaging)

        default:
            return .allow
        }
    }

    private static func evaluateOpenURL(_ rawURL: String, recentSensitiveRead: Bool) -> SafetyDecision {
        guard let url = try? OpenTarget.linkURL(rawURL) else {
            return .allow // invalid/refused schemes are rejected outright by OpenTarget in DesktopExecutor
        }
        if url.scheme?.lowercased() == "mailto" {
            return .requireConfirmation(risk: .externalSend, summary: "Open mail draft: \(url.absoluteString.prefix(120))")
        }
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return .allow }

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
        if recentSensitiveRead && (queryLen > 0 || fragLen > 0) {
            return .requireConfirmation(
                risk: .urlExfiltration,
                summary: "Open parameterized URL after reading local screen/clipboard data: \(url.absoluteString.prefix(140))"
            )
        }
        return .allow
    }

    private static func evaluateElementPress(_ el: AXElementInfo, appLabel: String, inMessaging: Bool) -> SafetyDecision {
        let ownText = [el.title, el.label, el.help, el.ancestor]
            .compactMap { $0 }
            .joined(separator: " ")
            .lowercased()
        let dialogText = (el.dialog ?? "").lowercased()

        // Destructive dialog + generic affirmative button ("Delete Report 12? This cannot be undone." + "OK")
        if !dialogText.isEmpty {
            let destructiveDialogTerms = ["cannot be undone", "permanently", "delete", "erase", "empty trash", "remove", "quit"]
            let affirmativeButtons = ["ok", "confirm", "continue", "yes", "allow", "proceed"]
            if destructiveDialogTerms.contains(where: { dialogText.contains($0) }) &&
               matchesAnyWord(ownText, words: affirmativeButtons) {
                return .requireConfirmation(
                    risk: .destructiveAction,
                    summary: "Press '\(el.displayName)' inside dialog \"\(el.dialog?.prefix(100) ?? "")\" in \(appLabel)"
                )
            }
        }

        let destructiveWords = ["delete", "remove", "empty trash", "erase", "format", "destroy", "uninstall", "revoke", "quit"]
        if matchesAnyPhrase(ownText, phrases: destructiveWords) {
            return .requireConfirmation(
                risk: .destructiveAction,
                summary: "Press '\(el.displayName)' in \(appLabel)"
            )
        }

        let sendWords = ["send", "post", "publish", "tweet", "reply all", "send now", "send message"]
        if matchesAnyPhrase(ownText, phrases: sendWords) || (inMessaging && matchesAnyWord(ownText, words: ["submit", "share"])) {
            return .requireConfirmation(
                risk: .externalSend,
                summary: "Press '\(el.displayName)' in \(appLabel)"
            )
        }

        let financialWords = ["buy", "pay", "purchase", "checkout", "place order", "transfer", "wire", "authorize payment"]
        if matchesAnyPhrase(ownText, phrases: financialWords) {
            return .requireConfirmation(
                risk: .financialOrAuth,
                summary: "Press '\(el.displayName)' in \(appLabel)"
            )
        }

        return .allow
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
