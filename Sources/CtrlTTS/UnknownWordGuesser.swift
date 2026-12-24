import CoreML
import Foundation

struct UnknownWordGuesserError: LocalizedError {
    let reason: String
    var errorDescription: String? { "Word pronunciation model: \(reason)" }
}

/// Pronounces American English words the dictionaries lack, using Paradee's own word list and spelling model.
///
/// FluidAudio has this too, but only reachable through its English frontend, which needs a second set of
/// dictionaries and writes a cache beside the models, where a signed app must not change.
struct UnknownWordGuesser {
    private struct WordFile: Decodable {
        struct Vocabulary: Decodable {
            let `in`: [String]
            let out: [String]
        }
        struct Words: Decodable {
            let w: [String: String]
        }
        let vocab: Vocabulary
        let lexicon: [String: Words]
    }

    private static let maxLetters = 60

    private static func isLatin(_ scalar: Unicode.Scalar) -> Bool {
        scalar.value < 0x250 || (0x1E00...0x1EFF).contains(scalar.value)
    }

    private let model: MLModel
    private let inputs: [String: Int32]
    private let outputs: [String]
    private let words: [String: String]
    private let language: Int32
    private let wordStart: Int32
    private let wordEnd: Int32
    private let unknown: Int32
    private let noNeighbour: Int32

    init(model modelURL: URL, words wordsURL: URL) throws {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuOnly
        model = try MLModel(contentsOf: modelURL, configuration: configuration)

        let file = try JSONDecoder().decode(WordFile.self, from: Data(contentsOf: wordsURL))
        let inputs = Dictionary(uniqueKeysWithValues: file.vocab.in.enumerated().map { ($1, Int32($0)) })
        func symbol(_ name: String) throws -> Int32 {
            guard let id = inputs[name] else { throw UnknownWordGuesserError(reason: "symbol \(name) missing") }
            return id
        }
        guard let listed = file.lexicon["en-us"]?.w else {
            throw UnknownWordGuesserError(reason: "American English word list missing")
        }
        language = try symbol("<en-us>")
        wordStart = try symbol("<s1>")
        wordEnd = try symbol("<s2>")
        unknown = try symbol("<unk>")
        noNeighbour = try symbol("#")
        self.inputs = inputs
        outputs = file.vocab.out
        words = Dictionary(listed.map { ($0.key.lowercased(), $0.value) }) { first, _ in first }
    }

    /// Returns `nil` for text with digits, without letters, or in another alphabet, which the model turns into noise.
    func pronounce(_ word: String) throws -> String? {
        let core = word.precomposedStringWithCanonicalMapping.lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "-.,/:'’"))
        guard core.contains(where: \.isLetter), !core.contains(where: \.isNumber),
              core.unicodeScalars.allSatisfy({ !$0.properties.isAlphabetic || Self.isLatin($0) })
        else { return nil }
        if let listed = words[core] { return listed }

        let letters = core.unicodeScalars.prefix(Self.maxLetters).map { inputs[String($0)] ?? unknown }
        let row = [language, noNeighbour, wordStart] + letters + [wordEnd, noNeighbour]
        let shape = [1, NSNumber(value: row.count)]
        let chars = try MLMultiArray(shape: shape, dataType: .int32)
        let padding = try MLMultiArray(shape: shape, dataType: .int32)
        for (i, id) in row.enumerated() {
            chars[i] = NSNumber(value: id)
            padding[i] = 0
        }
        let input = try MLDictionaryFeatureProvider(dictionary: ["chars": chars, "pad": padding])
        guard let best = try model.prediction(from: input).featureValue(for: "best")?.multiArrayValue else {
            throw UnknownWordGuesserError(reason: "no output for \(word)")
        }

        var phonemes = ""
        var previous = 0
        for step in 0..<(3 * row.count) {
            let id = best[[0, NSNumber(value: step)]].intValue
            if id != previous, id != 0 {
                guard outputs.indices.contains(id) else {
                    throw UnknownWordGuesserError(reason: "output \(id) is out of range for \(word)")
                }
                phonemes += outputs[id]
            }
            previous = id
        }
        return phonemes.isEmpty ? nil : phonemes
    }
}
