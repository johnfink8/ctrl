import Foundation

/// Converts assistant Markdown replies into clean, natural spoken prose so TTS never reads
/// asterisks, backticks, heading hashes, or raw file URLs aloud.
public enum SpeechTextSanitizer {
    public static func cleanForSpeech(_ raw: String) -> String {
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n")

        // Replace fenced code blocks with a brief pause rather than reading punctuation/braces aloud.
        if let codeBlockRegex = try? NSRegularExpression(pattern: "```[\\s\\S]*?```", options: []) {
            text = codeBlockRegex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..., in: text),
                withTemplate: " "
            )
        }

        // Markdown links: `[label](url)` -> `label`
        if let linkRegex = try? NSRegularExpression(pattern: "\\[([^\\]]+)\\]\\([^)]+\\)", options: []) {
            text = linkRegex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..., in: text),
                withTemplate: "$1"
            )
        }

        // Bare URLs: shorten to host name so TTS doesn't spell out query strings.
        if let urlRegex = try? NSRegularExpression(pattern: "https?://[^\\s)]+", options: []) {
            let matches = urlRegex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed()
            for m in matches {
                guard let r = Range(m.range, in: text) else { continue }
                let rawURL = String(text[r])
                let replacement = URL(string: rawURL)?.host ?? "link"
                text.replaceSubrange(r, with: replacement)
            }
        }

        // Strip line-start markdown headings, blockquotes, and bullet dashes.
        let cleanedLines: [String] = text.components(separatedBy: "\n").map { line in
            var s = line.trimmingCharacters(in: .whitespaces)
            while s.hasPrefix("#") { s.removeFirst() }
            if s.hasPrefix("> ") { s = String(s.dropFirst(2)) }
            if s.hasPrefix("- ") || s.hasPrefix("* ") || s.hasPrefix("• ") {
                s = String(s.dropFirst(2))
            }
            return s.trimmingCharacters(in: .whitespaces)
        }
        text = cleanedLines.filter { !$0.isEmpty }.joined(separator: " ")

        // Strip inline code ticks and bold/italic markers.
        text = text.replacingOccurrences(of: "`", with: "")
        text = text.replacingOccurrences(of: "**", with: "")
        text = text.replacingOccurrences(of: "__", with: "")
        text = text.replacingOccurrences(of: "~~", with: "")
        // Single `*` used for italics when adjacent to letters (preserve `3 * 4`).
        if let italicRegex = try? NSRegularExpression(pattern: "(?<!\\s)\\*(?=\\S)|(?<=\\S)\\*(?!\\s)", options: []) {
            text = italicRegex.stringByReplacingMatches(
                in: text,
                range: NSRange(text.startIndex..., in: text),
                withTemplate: ""
            )
        }

        // Collapse whitespace cleanly.
        return text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}

/// Buffers streamed LLM tokens and emits complete, sanitized sentences as soon as a sentence
/// boundary arrives (so TTS begins speaking on sentence 1 without waiting for the whole reply).
public struct SentenceStreamBuffer: Sendable {
    private var pending: String = ""
    private var insideCodeFence: Bool = false

    public init() {}

    /// Appends a streamed token delta and returns zero or more ready-to-speak sentences.
    public mutating func append(_ delta: String) -> [String] {
        guard !delta.isEmpty else { return [] }
        pending.append(delta)
        return extractReadySentences()
    }

    /// Flushes any remaining buffered text at the end of a turn.
    public mutating func flushRemaining() -> [String] {
        let rest = pending
        pending = ""
        insideCodeFence = false
        let cleaned = SpeechTextSanitizer.cleanForSpeech(rest)
        return cleaned.isEmpty ? [] : [cleaned]
    }

    private mutating func extractReadySentences() -> [String] {
        // Hold back while inside an unclosed fenced code block.
        let fenceCount = pending.components(separatedBy: "```").count - 1
        if fenceCount % 2 == 1 {
            insideCodeFence = true
            return []
        }
        insideCodeFence = false

        var emitted: [String] = []
        while let splitIdx = nextBoundaryIndex(in: pending) {
            let chunk = String(pending[..<splitIdx])
            pending = String(pending[splitIdx...])
            let cleaned = SpeechTextSanitizer.cleanForSpeech(chunk)
            if !cleaned.isEmpty {
                emitted.append(cleaned)
            }
        }
        return emitted
    }

    /// Finds the index just past a sentence-ending punctuation + whitespace or paragraph break,
    /// avoiding false splits on filenames (`Executor.swift`), decimals (`3.14`), and abbreviations (`e.g.`).
    private func nextBoundaryIndex(in s: String) -> String.Index? {
        // Paragraph breaks (`\n\n`) always finish the current chunk.
        if let para = s.range(of: "\n\n") {
            return para.upperBound
        }

        var idx = s.startIndex
        while idx < s.endIndex {
            let ch = s[idx]
            if ch == "." || ch == "!" || ch == "?" {
                let next = s.index(after: idx)
                guard next < s.endIndex else { return nil }
                let after = s[next]
                // Must be followed by whitespace (or closing quote/paren then whitespace) — skips `Ctrl.app`, `3.14`, URLs.
                let boundaryEnd: String.Index?
                if after.isWhitespace {
                    boundaryEnd = s.index(after: next)
                } else if (after == "\"" || after == "'" || after == ")" || after == "]") {
                    let afterClose = s.index(after: next)
                    if afterClose < s.endIndex && s[afterClose].isWhitespace {
                        boundaryEnd = s.index(after: afterClose)
                    } else {
                        boundaryEnd = nil
                    }
                } else {
                    boundaryEnd = nil
                }

                if let end = boundaryEnd {
                    if ch == "." && isLikelyAbbreviation(prefix: s[..<next]) {
                        idx = next
                        continue
                    }
                    // Avoid tiny fragments like "1." in numbered lists.
                    let prefixTrimmed = s[..<next].trimmingCharacters(in: .whitespacesAndNewlines)
                    if ch == "." && prefixTrimmed.count <= 4 && prefixTrimmed.dropLast().allSatisfy(\.isNumber) {
                        idx = next
                        continue
                    }
                    return end
                }
            }
            idx = s.index(after: idx)
        }
        return nil
    }

    private func isLikelyAbbreviation(prefix: Substring) -> Bool {
        let lower = prefix.lowercased()
        let abbrevs = ["e.g.", "i.e.", "vs.", "mr.", "mrs.", "ms.", "dr.", "st.", "jr.", "sr.", "etc.", "no.", "fig."]
        return abbrevs.contains { lower.hasSuffix($0) }
    }
}
