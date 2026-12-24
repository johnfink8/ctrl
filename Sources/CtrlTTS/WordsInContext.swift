import MisakiG2P
import NaturalLanguage

/// Pronunciations that depend on neighbouring words in ways Apple's part-of-speech tags do not capture:
/// past-tense "read", and "live" at the end of a phrase.
enum WordsInContext {
    private static let have: Set<String> = ["have", "has", "had", "having", "'ve"]
    private static let be: Set<String> = ["am", "is", "are", "was", "were", "be", "been", "being", "'m", "'s", "'re"]
    private static let takesPlainVerb: Set<String> = [
        "do", "does", "did", "to", "will", "'ll", "would", "'d", "can", "ca", "could", "should", "may", "might", "must",
        "shall", "wo", "let", "lets", "help", "make", "makes", "please",
    ]
    private static let staysLive: Set<String> = [
        "go", "goes", "going", "went", "gone", "stay", "stays", "stayed", "now", "currently", "still", "already", "not",
    ]
    private static let objects: Set<String> = ["it", "them", "this", "that", "him", "her", "me", "us"]
    private static let irregularPast: Set<String> = [
        "found", "went", "got", "took", "made", "ran", "saw", "wrote", "sent", "did", "began", "chose", "kept", "left",
    ]
    private static let pastSubjects: Set<String> = ["i", "he", "she", "it", "who"]

    static func pronunciation(of index: Int, in words: [EnglishG2P.Word]) -> String? {
        switch normalized(words[index]) {
        case "read": return isPastRead(index, words) ? "ɹˈɛd" : nil
        case "live": return isVerbLive(index, words).map { $0 ? "lˈɪv" : "lˈIv" }
        default: return nil
        }
    }

    private static func isPastRead(_ index: Int, _ words: [EnglishG2P.Word]) -> Bool {
        if index + 1 < words.count, words[index + 1].text.hasPrefix("-") { return false }
        guard let previous = clause(before: index, in: words).first(where: { $0.tag != .adverb }),
              previous.tag != .determiner, previous.tag != .adjective
        else { return false }
        if let helper = helperVerb(before: index, in: words) {
            return have.contains(helper) || be.contains(helper)
        }
        let word = normalized(previous)
        if ["and", "then", "but"].contains(word) {
            return words[..<index].contains {
                ($0.tag == .verb && $0.text.lowercased().hasSuffix("ed")) || irregularPast.contains(normalized($0))
            }
        }
        if pastSubjects.contains(word) { return true }
        let isBeforeNoun = index + 1 < words.count && words[index + 1].tag == .noun
        return words[index].tag == .verb && !isBeforeNoun
            && [.noun, .personalName, .organizationName].contains(previous.tag)
    }

    /// Returns `nil` when the part-of-speech tag should decide.
    private static func isVerbLive(_ index: Int, _ words: [EnglishG2P.Word]) -> Bool? {
        guard let previous = clause(before: index, in: words).first else { return nil }
        if staysLive.contains(normalized(previous)) { return false }
        if let helper = helperVerb(before: index, in: words) { return takesPlainVerb.contains(helper) }
        return objects.contains(normalized(previous)) ? false : nil
    }

    /// The nearest auxiliary (or "to", "let", "help") in the clause before `index`, unless another verb comes between them.
    private static func helperVerb(before index: Int, in words: [EnglishG2P.Word]) -> String? {
        for word in clause(before: index, in: words) {
            let text = normalized(word)
            if have.contains(text) || be.contains(text) || takesPlainVerb.contains(text) { return text }
            if word.tag == .verb || word.tag == .conjunction { return nil }
        }
        return nil
    }

    /// The words before `index`, nearest first, back to the previous punctuation mark.
    private static func clause(before index: Int, in words: [EnglishG2P.Word]) -> [EnglishG2P.Word] {
        words[..<index].reversed().prefix { word in word.text.contains { $0.isLetter || $0.isNumber } }
    }

    private static func normalized(_ word: EnglishG2P.Word) -> String {
        word.text.lowercased().replacingOccurrences(of: "’", with: "'")
    }
}
