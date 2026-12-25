import AVFoundation
import CtrlCore
import Foundation
import Testing
@testable import CtrlTTS

private let speechFolder = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("speech", isDirectory: true)

/// Loading takes about a quarter of a second, so the tests share one of each.
private let pronouncer = Result { try EnglishPronouncer(files: SpeechFiles(directory: speechFolder)) }
private let engine = ParadeeEngine { try SpeechFiles(directory: speechFolder) }

@Suite("Built-in voice")
struct CtrlTTSTests {
    @Test("Words with two pronunciations follow the sentence", arguments: [
        ("We're live now.", "live", "lˈIv"),
        ("Do you want to go live?", "live", "lˈIv"),
        ("Is it live?", "live", "lˈIv"),
        ("Can we watch it live?", "live", "lˈIv"),
        ("Where do your files live?", "live", "lˈɪv"),
        ("Those settings live under General.", "live", "lˈɪv"),
        ("I read the log and found two errors.", "read", "ɹˈɛd"),
        ("Have you read the email?", "read", "ɹˈɛd"),
        ("I opened the file and read it.", "read", "ɹˈɛd"),
        ("Open the file and read it.", "read", "ɹˈid"),
        ("Did you read the email?", "read", "ɹˈid"),
        ("That's a quick read.", "read", "ɹˈid"),
        ("Want me to close it?", "close", "klˈOz"),
        ("That was a close match.", "close", "klˈOs"),
        ("Memory use is at eighty percent.", "use", "jˈus"),
        ("You can use the shortcut instead.", "use", "jˈuz"),
        ("Open the file.", "the", "ðə"),
        ("Open the app.", "the", "ði"),
        ("I found a problem.", "a", "ɐ"),
        ("Your ctrl repo is ready.", "ctrl", "kəntɹˈOl"),
        ("Check the JSON.", "JSON", "ʤˈAsˌɔn"),
    ])
    func wordInContext(sentence: String, word: String, phonemes: String) async throws {
        let result = try await pronouncer.get().pronounce(sentence)
        #expect(result.words.first { $0.text == word }?.phonemes == phonemes)
    }

    @Test("Numbers, symbols and code are read as words", arguments: [
        ("It's 3:45 PM.", "It's three forty five PM ."),
        ("Memory is at 98.1%.", "Memory is at ninety eight point one percent ."),
        ("It hit 31.4 GB.", "It hit thirty one point four gigabytes ."),
        ("The invoice is for $420.00.", "The invoice is for four hundred and twenty dollars ."),
        ("It took 2.5s.", "It took two point five seconds ."),
        ("In the 90s.", "In the nineties ."),
        ("The guard tripped on batch_id=12.", "The guard tripped on batch id equals twelve ."),
        ("Open main.swift.", "Open main dot swift ."),
        ("I updated to v0.18.8.", "I updated to version zero point eighteen point eight ."),
        ("The server is 127.0.0.1.", "The server is one hundred and twenty seven dot zero dot zero dot one ."),
        ("Is x >= 5?", "Is x is at least five ?"),
        ("Your next meeting is Monday, January 5 at 10:30 AM.", "Your next meeting is Monday ; january fifth at ten thirty AM ."),
        ("It's on Friday, 25 December.", "It's on Friday ; the twenty fifth of december ."),
        ("Open System Settings > General > Login Items.", "Open System Settings , General , Login Items ."),
        ("x > 5 and a > b.", "x is greater than five and a is greater than b ."),
        ("Use ⇧⌘4 for a screenshot.", "Use shift command four for a screenshot ."),
        ("Press ⌘+Shift+P or Ctrl+C.", "Press command Shift P or Ctrl C ."),
        ("3 × 4 is 12, and 8 ÷ 2 is 4.", "three times four is twelve , and eight divided by two is four ."),
        ("Add 2½ cups and ¼ teaspoon.", "Add two and a half cups and one quarter teaspoon ."),
        ("It costs $20/month.", "It costs twenty dollars per month ."),
        ("It's 16:9.", "It's sixteen to nine ."),
        ("Found 15000 files.", "Found fifteen thousand files ."),
        ("Done👍", "Done"),
        ("It's 640x480.", "It's six hundred and forty by four hundred and eighty ."),
        ("Restart k8s in <5 minutes.", "Restart Kubernetes in less than five minutes ."),
    ])
    func writtenForms(sentence: String, spoken: String) async throws {
        let result = try await pronouncer.get().pronounce(sentence)
        #expect(result.words.map(\.text).joined(separator: " ") == spoken)
    }

    @Test("Numbers with commas and decimals keep their value", arguments: [
        ("1,234.56", "wˈʌn θˈWzᵊnd tˈu hˈʌndɹəd θˈɜɹTi fˈɔɹ pYnt fˈIv sˈɪks"),
        ("12,345.67", "twˈɛlv θˈWzᵊnd θɹˈi hˈʌndɹəd fˈɔɹTi fˈIv pYnt sˈɪks sˈɛvən"),
    ])
    func groupedDecimals(number: String, phonemes: String) async throws {
        let result = try await pronouncer.get().pronounce("The total is \(number).")
        let heard = result.phonemes.replacingOccurrences(of: ",", with: "")
        #expect(heard.contains(phonemes), "\(result.phonemes)")
    }

    @Test("Nothing with letters or digits is left silent", arguments: [
        "That's 9,223,372,036,854,775,808.5.", "It fell to -1,234.5.",
        "Commit 7e73ea30 is live.", "Room 105 and 1,000,000 more.", "The qwen4-35b-a3b model.", "Set 0x1F to A1b2.",
        "It's 99999999999999999999999999.", "Zyxqwv and Brontlewick replied.",
    ])
    func nothingDropped(sentence: String) async throws {
        let result = try await pronouncer.get().pronounce(sentence)
        #expect(result.words.filter(\.isSilent).map(\.text) == [])
    }

    @Test("An amount too big for an Int is read instead of crashing")
    func hugeAmount() async throws {
        #expect(try await pronouncer.get().pronounce("That's $9,223,372,036,854,775,808.00.").phonemes.count > 40)
    }

    @Test("Another alphabet is reported as unreadable instead of being read as noise")
    func otherAlphabets() async throws {
        for word in ["東京", "Меню", "안녕"] {
            let result = try await pronouncer.get().pronounce("The word \(word) means something.")
            #expect(result.words.filter(\.isSilent).map(\.text).joined() == word, "\(result.phonemes)")
        }
        let accented = try await pronouncer.get().pronounce("The café in Zürich.")
        #expect(accented.words.filter(\.isSilent).isEmpty)
        await #expect(throws: ParadeeEngineError.self) { try await engine.synthesize("Привет, как дела?", config: HostSettings()) }
    }

    @Test("A one-word reply is heard in both voices", arguments: BuiltInVoice.allCases.map(\.id))
    func oneWordReply(voice: String) async throws {
        var config = HostSettings()
        config.ttsParadeeVoice = voice
        let word = try AVAudioPlayer(data: await engine.synthesize("Done.", config: config))
        #expect(word.format.sampleRate == 24_000)
        #expect(word.duration > 0.4)
    }

    @Test("Both voices are about as loud as each other, without clipping", arguments: BuiltInVoice.allCases.map(\.id))
    func level(voice: String) async throws {
        var config = HostSettings()
        config.ttsParadeeVoice = voice
        let wav = try await engine.synthesize("Honestly, I didn't expect the build to pass on the first try.", config: config)
        let samples = stride(from: 44, to: wav.count, by: 2).map { i in
            Double(Int16(bitPattern: UInt16(wav[i]) | UInt16(wav[i + 1]) << 8)) / 32_767
        }
        let loudness = (samples.reduce(0) { $0 + $1 * $1 } / Double(samples.count)).squareRoot()
        #expect((0.08...0.14).contains(loudness))
        #expect(samples.allSatisfy { abs($0) < 1 })
    }

    /// FluidAudio 0.18.7 lost the first and last word of every sentence in optimized builds, so run this with
    /// `swift test -c release -Xswiftc -enable-testing --filter CtrlTTSTests` as well.
    @Test("The first and last words are spoken")
    func firstAndLastWords() async throws {
        let config = HostSettings()
        func seconds(_ text: String) async throws -> Double {
            try AVAudioPlayer(data: await engine.synthesize(text, config: config)).duration
        }
        let middle = try await seconds("the timer is now.")
        #expect(try await seconds("Unfortunately the timer is now.") > middle + 0.3)
        #expect(try await seconds("the timer is now unavailable.") > middle + 0.3)
    }

    @Test("Text with nothing to say, or an unknown voice, fails instead of playing silence")
    func unspeakable() async {
        await #expect(throws: (any Error).self) { try await engine.synthesize("👍", config: HostSettings()) }
        var config = HostSettings()
        config.ttsParadeeVoice = "mary"
        await #expect(throws: ParadeeEngineError.self) { try await engine.synthesize("Hello.", config: config) }
    }

    @Test("Missing voice files are named, never downloaded")
    func missingFiles() async throws {
        let empty = FileManager.default.temporaryDirectory.appendingPathComponent("ctrl-tts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }

        let error = #expect(throws: SpeechFilesMissing.self) { try SpeechFiles(directory: empty) }
        #expect(error?.missing == SpeechFiles.required)
        let broken = ParadeeEngine { try SpeechFiles(directory: empty) }
        await #expect(throws: SpeechFilesMissing.self) { try await broken.prepare() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: empty.path).isEmpty)
    }

    @Test("The voice loads again after being unloaded")
    func reload() async throws {
        let engine = ParadeeEngine { try SpeechFiles(directory: speechFolder) }
        try await engine.prepare()
        await engine.unload()
        #expect(try await engine.synthesize("Hello again.", config: HostSettings()).count > 10_000)
    }
}
