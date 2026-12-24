import FluidAudio
import Foundation
import MisakiG2P

/// Turns one English sentence into the phonemes Paradee was trained on.
actor EnglishPronouncer {
    struct Word: Sendable {
        let text: String
        /// `nil` if no dictionary, rule or guess could pronounce it.
        let phonemes: String?

        var hasLettersOrDigits: Bool { text.contains { $0.isLetter || $0.isNumber } }

        /// True for anything except punctuation that the listener will not hear.
        var isSilent: Bool { (phonemes ?? "").isEmpty && !text.allSatisfy { $0.isPunctuation || $0.isWhitespace } }
    }

    struct Result: Sendable {
        /// The whole sentence, without the words that could not be pronounced.
        let phonemes: String
        let words: [Word]
    }

    private static let unknown = "❓"

    /// Names and jargon the dictionaries lack or read as something else. Tried as written, then in lowercase.
    private static let names: [String: String] = [
        "US": "jˌuˈɛs",
        "VS": "vˌiˈɛs",
        "async": "ˈAsˌɪŋk",
        "cmd": "kəmˈænd",
        "ctrl": "kəntɹˈOl",
        "enum": "ˈinˌʌm",
        "ghostty": "ɡˈOsti",
        "id": "ˌIdˈi",
        "json": "ʤˈAsˌɔn",
        "kubectl": "kjˈubkəntɹˌOl",
        "kubernetes": "kˌubəɹnˈɛTiz",
        "nginx": "ˌɛnʤənˈɛks",
        "npx": "ˌɛnpˌiˈɛks",
        "pnpm": "pˌiˌɛnpˌiˈɛm",
        "postgres": "pˈOstɡɹˌɛs",
        "qwen": "kwˈɛn",
        "readme": "ɹˈidmˌi",
        "redis": "ɹˈɛdəs",
        "sqlite": "sˈikwəlˌIt",
        "stderr": "stˌændəɹd ˈɛɹəɹ",
        "stdin": "stˌændəɹd ˈɪn",
        "stdout": "stˌændəɹd ˈWt",
        "sudo": "sˈudu",
        "tmux": "tˈimˌʌks",
        "txt": "tˈɛkst",
        "url": "jˌuˌɑɹˈɛl",
        "uv": "jˌuvˈi",
        "yaml": "jˈæmᵊl",
        "zsh": "zˌiˌɛsˈAʧ",
    ]

    private let numbers = TextNormalizer()
    private let rules: EnglishG2P

    init(files: SpeechFiles) throws {
        let guesser = try UnknownWordGuesser(model: files.guesserModel, words: files.guesserWords)
        rules = try EnglishG2P(
            dictionaries: files.dictionaries,
            unk: Self.unknown,
            pronounceInContext: { index, words in
                let word = words[index].text
                return Self.names[word] ?? Self.names[word.lowercased()]
                    ?? WordsInContext.pronunciation(of: index, in: words)
            },
            guess: guesser.pronounce)
    }

    func pronounce(_ text: String) throws -> Result {
        let spoken = numbers.tnNormalizeSentence(SpokenText.expandSymbols(text))
        let result = try applyRules(to: spoken)
        let unreadable = result.words.filter { $0.isSilent && $0.text.contains(where: \.isNumber) }
        guard !unreadable.isEmpty else { return result }

        // Mixed codes such as "7e73ea30" are spelled out one character at a time.
        return try applyRules(to: unreadable.reduce(spoken) { text, word in
            text.replacingOccurrences(of: word.text, with: word.text.uppercased().map(String.init).joined(separator: " "))
        })
    }

    private func applyRules(to text: String) throws -> Result {
        let (phonemes, tokens) = try rules.phonemize(text: text, performPreprocess: false)
        return Result(
            phonemes: phonemes.replacingOccurrences(of: Self.unknown, with: ""),
            words: tokens.map { token in
                Word(text: token.text, phonemes: token.phonemes.flatMap { $0.contains(Self.unknown) ? nil : $0 })
            })
    }
}
