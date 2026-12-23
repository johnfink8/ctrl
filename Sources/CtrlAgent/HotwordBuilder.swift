import CtrlCore
import CtrlSystem
import Foundation

/// Builds the dynamically ranked ≤95-term `contextualStrings` hotword list for `DictationTranscriber`.
///
/// Priority order (matching Apple's ≤100 phrase limit with headroom):
/// 1. User-pinned hotwords (SQLite `hotwords`)
/// 2. Learned STT corrections (`source = "learned_stt"`)
/// 3. Frontmost AX labels (concise 1–3 word button/tab titles on the active screen)
/// 4. Local projects (`~/projects/*`) and installed/running app names
/// 5. Technical terms / proper nouns extracted from the Settings user profile
public enum HotwordBuilder {
    public static let maxTerms = 95

    public static func build(
        store: CtrlStore?,
        inventory: SystemInventory?,
        activeAXElements: [AXElementInfo] = [],
        profileText: String = "",
        limit: Int = maxTerms
    ) -> [String] {
        let cap = min(max(1, limit), maxTerms)
        var seen = Set<String>()
        var out: [String] = []

        func push(_ raw: String) {
            guard out.count < cap else { return }
            let clean = raw
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
            guard clean.count >= 2, clean.count <= 32 else { return }
            let words = clean.split(separator: " ")
            guard words.count <= 3 else { return }
            let key = clean.lowercased()
            if seen.insert(key).inserted {
                out.append(clean)
            }
        }

        // 1 & 2: Pinned + learned_stt + frequent hotwords from SQLite (already ranked!)
        if let store, let stored = try? store.rankedHotwords(limit: cap) {
            for rec in stored { push(rec.term) }
        }

        // 3: Concise actionable AX labels on the active screen (e.g. "Restart Worker 2", "Allow")
        for el in activeAXElements.prefix(40) {
            if let t = el.title { push(t) }
            if let l = el.label { push(l) }
        }

        // 3.5: Built-in local voice-control commands so Apple Dictation hears "pause control" instead of "Paw Patrol".
        for builtin in ["pause control", "resume control", "mute control", "stop control"] {
            push(builtin)
        }

        // 4: Projects & installed apps
        if let inv = inventory {
            for p in inv.projects { push(p) }
            for a in inv.installedApps { push(a) }
        }

        // 5: Proper nouns / CamelCase / technical tokens from Settings profile
        for token in extractProfileTerms(profileText) {
            push(token)
        }

        return out
    }

    private static func extractProfileTerms(_ text: String) -> [String] {
        let rawTokens = text
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_.")).inverted)
            .filter { $0.count >= 3 && $0.count <= 28 }

        var out: [String] = []
        for tok in rawTokens {
            let hasUpper = tok.contains(where: \.isUppercase)
            let hasDigit = tok.contains(where: \.isNumber)
            let hasDash = tok.contains("-") || tok.contains("_")
            if hasUpper || hasDigit || hasDash {
                out.append(tok)
            }
        }
        return out
    }
}
