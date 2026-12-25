import Foundation

/// Validated structured final assistant reply separating spoken (`speak`) and visual (`print`) output.
public struct StructuredReply: Codable, Equatable, Sendable {
    public var speak: String
    public var print: String

    public init(speak: String, print: String) {
        self.speak = speak
        self.print = print
    }

    /// Combined text representation for durable logs, CLI output, and eval assertions.
    public var combinedDisplayText: String {
        switch (speak.isEmpty, print.isEmpty) {
        case (true, true):
            return ""
        case (true, false):
            return print
        case (false, true):
            return speak
        case (false, false):
            if print == speak || print.localizedCaseInsensitiveContains(speak) {
                return print
            }
            return "\(speak)\n\n\(print)"
        }
    }

    /// Strictly parses a raw JSON object emitted as the assistant's final non-tool reply.
    ///
    /// Rules:
    /// - Must be a single raw JSON object with no markdown fences or surrounding text.
    /// - When `ttsEnabled == true`: MUST contain both `"speak"` and `"print"` string fields (and no other keys).
    /// - When `ttsEnabled == false`: MUST contain ONLY `"print"` as a string field; ANY `"speak"` key is refused.
    public static func parse(_ raw: String, ttsEnabled: Bool) throws(StructuredReplyError) -> StructuredReply {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw StructuredReplyError.notJSONObject("empty response")
        }
        // Reject only outer markdown-fenced replies; allow fenced code blocks inside JSON string values (e.g. `print`).
        if trimmed.hasPrefix("```") {
            throw StructuredReplyError.markdownFenced
        }
        guard trimmed.hasPrefix("{") && trimmed.hasSuffix("}") else {
            throw StructuredReplyError.notJSONObject("response must start with '{' and end with '}'")
        }

        let obj: Any
        do {
            obj = try JSONSerialization.jsonObject(with: Data(trimmed.utf8), options: [])
        } catch {
            throw StructuredReplyError.notJSONObject("invalid JSON syntax: \(error.localizedDescription)")
        }

        guard let dict = obj as? [String: Any] else {
            throw StructuredReplyError.notJSONObject("top-level JSON value must be an object")
        }

        // Refuse `"speak"` explicitly when speech output is OFF so the model gets an unmistakable reason.
        if !ttsEnabled && dict.keys.contains("speak") {
            throw StructuredReplyError.speakForbiddenWhenSpeechOff
        }

        let allowedKeys: Set<String> = ttsEnabled ? ["speak", "print"] : ["print"]
        let unknown = dict.keys.filter { !allowedKeys.contains($0) }.sorted()
        if !unknown.isEmpty {
            throw StructuredReplyError.unknownKeys(unknown)
        }

        let speakValue: String
        if ttsEnabled {
            guard let rawSpeak = dict["speak"] else {
                throw StructuredReplyError.missingRequiredField("speak")
            }
            guard let s = rawSpeak as? String else {
                throw StructuredReplyError.invalidFieldType(key: "speak")
            }
            speakValue = s.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            speakValue = ""
        }

        guard let rawPrint = dict["print"] else {
            throw StructuredReplyError.missingRequiredField("print")
        }
        guard let p = rawPrint as? String else {
            throw StructuredReplyError.invalidFieldType(key: "print")
        }
        let printValue = p.trimmingCharacters(in: .whitespacesAndNewlines)

        return StructuredReply(speak: speakValue, print: printValue)
    }

    /// What a reply in the wrong format says: the two texts if they are there, or else all of it. `nil` if it says
    /// nothing, or if it is JSON that cannot be read and `evenIfBroken` is not set.
    public init?(asWritten raw: String, ttsEnabled: Bool, evenIfBroken: Bool) {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```"), let firstLine = text.firstIndex(of: "\n") {
            text = text[firstLine...].replacingOccurrences(of: "```", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty else { return nil }
        func object(_ json: Substring) -> [String: Any]? {
            (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        }
        var fields = object(text[...])
        if fields == nil, let open = text.firstIndex(of: "{"), let close = text.lastIndex(of: "}"), open < close,
           let inside = object(text[open...close]), inside["speak"] != nil || inside["print"] != nil {
            fields = inside
        }
        guard let fields else {
            let broken = text.contains(#/"(speak|print)"\s*:/#)
            guard evenIfBroken || !broken else { return nil }
            self.init(speak: ttsEnabled ? text : "", print: text)
            return
        }
        let speak = fields["speak"] as? String
        let print = fields["print"] as? String
        if speak == nil && print == nil {
            let texts = fields.sorted { $0.key < $1.key }.compactMap { $0.value as? String }
            let whole = texts.isEmpty ? text : texts.joined(separator: "\n\n")
            self.init(speak: ttsEnabled ? whole : "", print: whole)
        } else {
            self.init(speak: ttsEnabled ? speak ?? "" : "", print: ttsEnabled ? print ?? "" : [print, speak].compactMap { $0 }.first { !$0.isEmpty } ?? "")
        }
    }
}

public enum StructuredReplyError: Error, Equatable, CustomStringConvertible, Sendable {
    case markdownFenced
    case notJSONObject(String)
    case speakForbiddenWhenSpeechOff
    case unknownKeys([String])
    case missingRequiredField(String)
    case invalidFieldType(key: String)

    public var description: String {
        switch self {
        case .markdownFenced:
            return "reply was wrapped in markdown code fences"
        case .notJSONObject(let detail):
            return "reply was not a valid raw JSON object (\(detail))"
        case .speakForbiddenWhenSpeechOff:
            return "included forbidden \"speak\" field while speech output is OFF"
        case .unknownKeys(let keys):
            return "included unexpected JSON key(s): \(keys.joined(separator: ", "))"
        case .missingRequiredField(let key):
            return "missing required JSON key \"\(key)\""
        case .invalidFieldType(let key):
            return "JSON key \"\(key)\" must be a string"
        }
    }

    /// Direct refusal feedback appended to the conversation so the model immediately corrects its output.
    public func correctionPrompt(ttsEnabled: Bool) -> String {
        let schema = ttsEnabled
            ? "{\"speak\": \"...\", \"print\": \"...\"} (both string keys required; use \"\" for an unused channel)"
            : "{\"print\": \"...\"} (ONLY the \"print\" string key; do NOT include \"speak\")"

        switch self {
        case .markdownFenced:
            return "Output refused: your reply was wrapped in markdown code fences. Return ONLY a raw JSON object with no backticks or surrounding prose. Required format: \(schema)."
        case .notJSONObject(let detail):
            return "Output refused: your reply was not a valid raw JSON object (\(detail)). Return ONLY a raw JSON object with no surrounding text. Required format: \(schema)."
        case .speakForbiddenWhenSpeechOff:
            return "Output refused: speech output is currently OFF, so the \"speak\" field is forbidden (even if empty). Return ONLY {\"print\": \"...\"} with no \"speak\" key."
        case .unknownKeys(let keys):
            return "Output refused: unexpected JSON key(s): \(keys.joined(separator: ", ")). Required format: \(schema)."
        case .missingRequiredField(let key):
            return "Output refused: missing required JSON key \"\(key)\". Required format: \(schema)."
        case .invalidFieldType(let key):
            return "Output refused: key \"\(key)\" must be a JSON string (use \"\" if empty, never null/bool/array/object). Required format: \(schema)."
        }
    }
}
