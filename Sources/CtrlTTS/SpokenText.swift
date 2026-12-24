import Foundation

/// Rewrites symbols and code-style names into words before numbers are read out.
enum SpokenText {
    private static let month =
        "(?:January|February|March|April|May|June|July|August|September|October|November|December"
        + "|Jan|Feb|Mar|Apr|Jun|Jul|Aug|Sept?|Oct|Nov|Dec)\\b"

    private static let rules: [(NSRegularExpression, String)] = [
        // Emoji have no words, and one touching a word would garble it.
        (#"[\x{1F000}-\x{1FAFF}\x{2600}-\x{27BF}\x{2B00}-\x{2BFF}\x{FE0F}\x{200D}]+"#, " "),
        // "⇧⌘4", "⌘+Shift+4" and "Ctrl+C"
        ("⌘", " command "),
        ("⇧", " shift "),
        ("⌥", " option "),
        ("⌃", " control "),
        ("[⏎↩]", " return "),
        ("⎋", " escape "),
        ("⇥", " tab "),
        ("⌫", " delete "),
        (#"(?i)\b(command|cmd|control|ctrl|option|opt|alt|shift|fn)\s*\+\s*(?=\S)"#, "$1 "),
        // The number reader joins a date to the word before its comma: "Monday, January 5" -> "Mondayjanuary fifth"
        (#",(?=\s+"# + month + #"\.?\s+\d)"#, ";"),
        (#",(?=\s+\d{1,2}(?:st|nd|rd|th)?\s+(?:of\s+)?"# + month + ")", ";"),
        // "2½" -> "2 and a half"
        (#"(?<=\d)\s?½"#, " and a half"),
        (#"(?<=\d)\s?¼"#, " and a quarter"),
        (#"(?<=\d)\s?¾"#, " and three quarters"),
        ("½", "one half"),
        ("¼", "one quarter"),
        ("¾", "three quarters"),
        (#"\s*×\s*"#, " times "),
        (#"\s*÷\s*"#, " divided by "),
        // "1920x1080" -> "1920 by 1080", but not "0x10"
        (#"(?<=\d)(?<!\b0)x(?=\d)"#, " by "),
        // "15000 files" -> "15,000 files", but not "ZIP code 90210"
        (#"(?<![\d.,#$€£-])([1-9]\d{1,2})(\d{3})(?=\s+(?!(?:is|was|are|and|or|has|in|on|at|for|to|from|with|by|as)\b)\p{Ll}{2})"#, "$1,$2"),
        // "16:9" -> "16 to 9". Minutes always have two digits.
        (#"(?<![\d:])(\d{1,3}):(\d)(?![\d:])"#, "$1 to $2"),
        // "$20/month" -> "$20 per month"
        (#"(?<=\d)/(?=\p{L}{2})"#, " per "),
        (#"\bk8s\b"#, "Kubernetes"),
        // "v0.18.8" and "127.0.0.1" -> "version 0 point 18 point 8" and "127 dot 0 dot 0 dot 1"
        (#"\bv(?=\d)"#, "version "),
        (#"\b(\d+)\.(\d+)\.(\d+)\.(\d+)\b"#, "$1 dot $2 dot $3 dot $4"),
        (#"\b(\d+)\.(\d+)\.(\d+)\b"#, "$1 point $2 point $3"),
        // "2.5s", "30s" and "300ms", but not "1990s" or "the 90s"
        (#"(?<=\d)\s?ms\b"#, " milliseconds"),
        (#"(?<=\d\.\d|\d\.\d\d)s\b"#, " seconds"),
        (#"(?<!\b(?:the|my|his|her|their|your|early|mid|late)[ -])(?<![\d.'’\p{L}])(\d{1,2})s\b"#, "$1 seconds"),
        (#"\b24/7\b"#, "24 7"),
        (#"#(?=\d)"#, "number "),
        (#"\bC#"#, "C sharp"),
        (#"\s(?:>=|≥)\s"#, " is at least "),
        (#"\s(?:<=|≤)\s"#, " is at most "),
        (#"(?:>=|≥)\s?(?=\d)"#, "at least "),
        (#"(?:<=|≤)\s?(?=\d)"#, "at most "),
        // "x > 5" is maths, but "Settings > General" is a menu path.
        (#"(?<=\d|\b\p{L})\s>\s|\s>\s(?=\d|\p{L}\b)"#, " is greater than "),
        (#"\s>\s"#, ", "),
        (#"\s<\s"#, " is less than "),
        (#"(?<![\S])>(?=\d)"#, "more than "),
        (#"(?<![\S])<(?=\d)"#, "less than "),
        ("≠", " is not "),
        // "batch_id" -> "batch id"
        (#"(?<=[\p{L}\d])_+(?=[\p{L}\d])"#, " "),
        (#"\s*!={1,2}\s*"#, " is not "),
        // "x=4", "a == b" -> "equals"
        (#"\s*(?<![<>=])={1,3}(?![=>])\s*"#, " equals "),
        (#"\s*(?:->|=>|→)\s*"#, " to "),
        // "~22" -> "about 22"
        (#"(?<![\p{L}\d/])[~≈]\s?(?=[$€£]?\d)"#, "about "),
        // "main.swift", "example.com" -> "main dot swift"
        (#"(?<=[\p{L}\d]{2})\.(?=\p{L}{2})"#, " dot "),
        // "src/main", "and/or"
        (#"(?<=\p{L})/(?=\p{L})"#, " slash "),
        (#"(?<=\S)@(?=\S)"#, " at "),
        // "qwen4" -> "qwen 4"
        (#"(?<=\p{L}{2})(?=\d)"#, " "),
        (#"\s{2,}"#, " "),
    ].map { pattern, replacement in
        (try! NSRegularExpression(pattern: pattern), replacement)
    }

    static func expandSymbols(_ text: String) -> String {
        rules.reduce(text) { text, rule in
            rule.0.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: rule.1)
        }
    }
}
