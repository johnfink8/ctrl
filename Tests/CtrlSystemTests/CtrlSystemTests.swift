import AVFoundation
import CtrlCore
import CtrlSystem
import Foundation
import Testing

@Suite("CtrlSystem")
struct CtrlSystemTests {
    @Test("FrameGate detects unchanged frames vs small UI changes and produces stable quantized hashes")
    func frameGateAndHash() {
        var gate = FrameGate(threshold: 6)
        let blank = [UInt8](repeating: 128, count: FrameGate.cols * FrameGate.rows)

        let first = gate.feed(blank, width: 1280, height: 800)
        #expect(first == [0, 0, 1280, 800])

        // Identical frame returns nil
        #expect(gate.feed(blank, width: 1280, height: 800) == nil)

        // Small quantization noise within 8-level bucket preserves frameHash
        var noisy = blank
        noisy[10] = 130
        #expect(FrameGate.frameHash(of: blank) == FrameGate.frameHash(of: noisy))

        // Real change triggers rect and alters hash
        var changed = blank
        changed[FrameGate.cols * 80 + 128] = 240
        let rect = gate.feed(changed, width: 1280, height: 800)
        #expect(rect != nil)
        #expect(FrameGate.frameHash(of: blank) != FrameGate.frameHash(of: changed))
    }

    @Test("DesktopExecutor dry-run plans norm1000 clicks and blocks dangerous chords/schemes")
    func executorDryRunAndSafety() {
        let recorder = RecordingPoster()
        let exec = DesktopExecutor(dryRun: true, poster: recorder)

        let mapping = Mapping(
            shotW: 1280,
            shotH: 800,
            display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1280, heightPt: 800, scale: 2)
        )
        let click = exec.clickNorm1000(nx: 500, ny: 250, mapping: mapping)
        #expect(click.ok)
        #expect(click.via == "dry-run")
        #expect(recorder.log.count == 3) // move, down, up
        #expect(recorder.log[1].0.x == 640.0)
        #expect(recorder.log[1].0.y == 200.0)

        let locked = exec.keyChord("ctrl+cmd+q")
        #expect(!locked.ok)
        #expect(locked.errorCode == "refused_chord")

        let badURL = exec.openURL("file:///etc/hosts")
        #expect(!badURL.ok)
        #expect(badURL.errorCode == "open_scheme_refused")
    }

    @Test("PCMChunker and AudioPreRollBuffer preserve boundaries cleanly")
    func audioBuffers() {
        var chunker = PCMChunker(chunkMs: 20, sampleRate: 24_000) // 480 samples per chunk = 960 bytes
        let samples = [Int16](repeating: 1000, count: 1000)
        let chunks = chunker.push(samples)
        #expect(chunks.count == 2)
        #expect(chunks[0].count == 960)
        let tail = chunker.flush()
        #expect(tail?.count == 80) // 40 remaining samples * 2 bytes

        var preRoll = AudioPreRollBuffer(maxChunks: 2)
        preRoll.append(Data([1]))
        preRoll.append(Data([2]))
        preRoll.append(Data([3]))
        #expect(preRoll.drain() == [Data([2]), Data([3])])
        #expect(preRoll.drain().isEmpty)
    }

    @Test("ReadyChime is a click-free 200 ms WAV whose second note is higher than its first")
    func readyChimeWaveform() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ready-chime-\(UUID().uuidString).wav")
        try ReadyChime.wavData.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try AVAudioFile(forReading: url)
        #expect(file.fileFormat.sampleRate == 24_000)
        #expect(file.fileFormat.channelCount == 1)
        #expect(file.length == 4_800)

        let buf = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4_800))
        try file.read(into: buf)
        let x = Array(UnsafeBufferPointer(start: try #require(buf.floatChannelData)[0], count: 4_800))

        let peak = x.map(abs).max() ?? 0
        #expect(peak > 0.2 && peak < 0.3)
        #expect(abs(x[0]) < 0.001)
        #expect(abs(x[4_799]) < 0.001)

        // Upward zero crossings per second approximate pitch.
        func pitch(_ range: Range<Int>) -> Double {
            let rises = range.dropFirst().filter { x[$0 - 1] < 0 && x[$0] >= 0 }.count
            return Double(rises) / (Double(range.count) / 24_000)
        }
        #expect(abs(pitch(120..<1_440) - 1_175) < 60)
        #expect(abs(pitch(2_400..<4_300) - 1_760) < 60)
    }

    @Test("MenuBarInspector formats macOS AX menu shortcuts and normalizes breadcrumb paths")
    func menuBarShortcutAndPathFormatting() {
        // Bit 0 = shift, bit 1 = option, bit 2 = ctrl, bit 3 = NO cmd
        #expect(MenuBarInspector.formatShortcut(cmdChar: "N", modifiers: 0) == "cmd+n")
        #expect(MenuBarInspector.formatShortcut(cmdChar: "P", modifiers: 1) == "shift+cmd+p")
        #expect(MenuBarInspector.formatShortcut(cmdChar: "K", modifiers: 2) == "option+cmd+k")
        #expect(MenuBarInspector.formatShortcut(cmdChar: "F", modifiers: 8) == "f") // no cmd
        #expect(MenuBarInspector.formatShortcut(cmdChar: nil, modifiers: 0, virtualKey: 36) == "cmd+return")
        #expect(MenuBarInspector.formatShortcut(cmdChar: nil, modifiers: nil, virtualKey: nil) == nil)

        #expect(MenuBarInspector.splitPath("View > Command Palette...") == ["view", "command palette…"])
        #expect(MenuBarInspector.splitPath("File → New Window") == ["file", "new window"])
    }

    @Test("BrowserInspector matches browser kinds, filters page text order-independently, and flags sensitive webmail")
    func browserInspectorHelpers() {
        #expect(BrowserInspector.matchBrowserKind(bundle: "com.google.chrome", name: "google chrome") == .chrome)
        #expect(BrowserInspector.matchBrowserKind(bundle: "com.apple.safari", name: "safari") == .safari)
        #expect(BrowserInspector.matchBrowserKind(bundle: "company.thebrowser.browser", name: "arc") == .arc)
        #expect(BrowserInspector.matchBrowserKind(bundle: "com.brave.browser", name: "brave") == .brave)
        #expect(BrowserInspector.matchBrowserKind(bundle: "com.microsoft.edgemac", name: "edge") == .edge)
        #expect(BrowserInspector.matchBrowserKind(bundle: "com.apple.finder", name: "finder") == nil)

        // Order-independent word matching: "changed files" matches "Files changed 12"
        #expect(BrowserInspector.matchesTokenFilter("[Tab] Files changed 12", filter: "changed files"))
        #expect(!BrowserInspector.matchesTokenFilter("[Tab] Conversation 4", filter: "changed files"))

        let page = BrowserInspector.formatPageOutput(
            appName: "Google Chrome",
            pageTitle: "PR #62",
            pageURL: "https://github.com/acme/repo/pull/62",
            lines: [
                "[H] Fix parser",
                "[H] Fix parser",
                "[Tab*] Conversation 3",
                "[Tab] Commits 2",
                "[Tab] Files changed 7",
                "[Btn] Merge pull request",
            ],
            filter: "changed files",
            maxChars: 2000
        )
        #expect(page.contains("PR #62"))
        #expect(page.contains("[Tab] Files changed 7"))
        #expect(page.contains("[Tab] Commits 2")) // +/-1 context line
        #expect(!page.contains("[H] Fix parser"))

        #expect(BrowserInspector.isSensitiveWebURL("https://mail.google.com/mail/u/0/#inbox"))
        #expect(BrowserInspector.isSensitiveWebURL("https://app.slack.com/client/T1/C1"))
        #expect(!BrowserInspector.isSensitiveWebURL("https://github.com/acme/repo/pull/62"))
    }

    @Test("AXSearch.filterMatchScore matches reordered keywords and falls back to partial multi-word tokens")
    func axSearchFilterMatching() {
        let filesTab = AXElementInfo(role: "AXLink", title: "Files changed 7", x: 10, y: 20, w: 80, h: 24)
        let convoTab = AXElementInfo(role: "AXLink", title: "Conversation 3", x: 10, y: 20, w: 80, h: 24)
        let mergeBtn = AXElementInfo(role: "AXButton", label: "Merge pull request", x: 10, y: 80, w: 120, h: 30)

        #expect(AXSearch.filterMatchScore(info: filesTab, filter: "changed files") == 2)
        #expect(AXSearch.filterMatchScore(info: convoTab, filter: "changed files") == 0)
        #expect(AXSearch.filterMatchScore(info: mergeBtn, filter: "merge") == 2)
        #expect(AXSearch.filterMatchScore(info: filesTab, filter: "files diff") == 1)
    }

    @Test("DesktopExecutor field value verification rejects mid-sentence spliced text and accepts normalized matches")
    func executorFieldValueVerification() {
        // Exact matches & editor normalizations (CRLF, NBSP, trailing newline) pass
        #expect(DesktopExecutor.valueMatchesExpected(actual: "Hello world", expected: "Hello world"))
        #expect(DesktopExecutor.valueMatchesExpected(actual: "Hello\u{00A0}world\n", expected: "Hello world"))
        #expect(DesktopExecutor.valueMatchesExpected(actual: "line1\r\nline2", expected: "line1\nline2"))
        #expect(DesktopExecutor.valueMatchesExpected(actual: "\n", expected: ""))

        // Mid-sentence splicing MUST FAIL strict replace verification!
        #expect(!DesktopExecutor.valueMatchesExpected(
            actual: "First message spliced Second message here",
            expected: "Second message"
        ))
        #expect(!DesktopExecutor.valueMatchesExpected(
            actual: "Old draft\nNew message",
            expected: "New message"
        ))

        // Append verification accepts suffix match and rejects mid-sentence splice
        #expect(DesktopExecutor.valueEndsWithExpected(
            actual: "First part. Second part.\n",
            expected: "Second part."
        ))
        #expect(!DesktopExecutor.valueEndsWithExpected(
            actual: "First Second part. leftover",
            expected: "Second part."
        ))

        // Submit verification catches messages still sitting in the composer (even if Return added a newline)
        #expect(DesktopExecutor.didComposerClearAfterSubmit(actual: "", writtenText: "Hello there"))
        #expect(DesktopExecutor.didComposerClearAfterSubmit(actual: "\n", writtenText: "Hello there"))
        #expect(!DesktopExecutor.didComposerClearAfterSubmit(actual: "Hello there", writtenText: "Hello there"))
        #expect(!DesktopExecutor.didComposerClearAfterSubmit(actual: "Hello there\n\n", writtenText: "Hello there"))
    }

    @Test("SpeechSpeaker tracks pending synthesis as speaking and reports synthesis failures instead of dropping text (#4, #11)")
    @MainActor
    func speechSpeakerTracksPendingAndReportsFailure() async {
        let speaker = SpeechSpeaker()
        var failedTexts: [String] = []
        speaker.onSpeechFailed = { text, _ in
            failedTexts.append(text)
        }

        var cfg = CtrlConfig()
        cfg.ttsBackend = .openAICompatible
        // Port 1 on loopback fails immediately with ECONNREFUSED
        cfg.ttsServerURL = URL(string: "http://127.0.0.1:1/v1")!

        speaker.speakSentence("Fallback visible reply.", config: cfg)
        // #11: Immediately reported as speaking/pending while request is queued/in-flight
        #expect(speaker.isSpeaking)
        #expect(speaker.hasPendingSpeech)

        // Wait briefly for the immediate connection-refused failure to surface
        for _ in 0..<40 {
            if !speaker.hasPendingSpeech { break }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }

        // #4: Failure surfaced to caller so speak-only replies are never silently lost!
        #expect(failedTexts == ["Fallback visible reply."])
        #expect(!speaker.isSpeaking)
        #expect(!speaker.hasPendingSpeech)

        // Cancelling immediately suppresses failure callbacks for the cancelled generation
        failedTexts.removeAll()
        speaker.speakSentence("Cancelled sentence.", config: cfg)
        #expect(speaker.hasPendingSpeech)
        speaker.stop()
        #expect(!speaker.isSpeaking)
        #expect(!speaker.hasPendingSpeech)
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(failedTexts.isEmpty)
    }

    @Test("SpeechSpeaker plays an in-process engine's sentences in order and reports the one that fails")
    @MainActor
    func speechSpeakerUsesInProcessEngine() async {
        struct FakeEngine: SpeechEngine {
            struct Failure: Error {}
            func prepare() async throws {}
            func unload() async {}
            func synthesize(_ text: String, config: CtrlConfig) async throws -> Data {
                if text == "Broken." { throw Failure() }
                return Data(text.utf8)
            }
        }
        let speaker = SpeechSpeaker(engines: [.paradee: FakeEngine()])
        var played: [String] = []
        var failed: [String] = []
        speaker.playIntegratedWAV = { data, rate, onFinished in
            played.append("\(String(decoding: data, as: UTF8.self)) \(rate)")
            onFinished()
            return true
        }
        speaker.onSpeechFailed = { text, _ in failed.append(text) }

        var cfg = CtrlConfig()
        cfg.ttsBackend = .paradee
        cfg.ttsRate = 1.5
        speaker.prepareBackend(for: cfg)
        for sentence in ["One.", "Broken.", "Two."] { speaker.speakSentence(sentence, config: cfg) }
        #expect(speaker.hasPendingSpeech)
        for _ in 0..<80 where speaker.hasPendingSpeech { try? await Task.sleep(for: .milliseconds(25)) }

        #expect(played == ["One. 1.5", "Two. 1.5"])
        #expect(failed == ["Broken."])
        #expect(!speaker.isSpeaking)
        #expect(speaker.backendStatus == "Ready")

        let withoutEngine = SpeechSpeaker()
        withoutEngine.onSpeechFailed = { text, _ in failed.append(text) }
        withoutEngine.speakSentence("Nobody can say this.", config: cfg)
        for _ in 0..<80 where withoutEngine.hasPendingSpeech { try? await Task.sleep(for: .milliseconds(25)) }
        #expect(failed.last == "Nobody can say this.")
    }

    private struct SlowEngine: SpeechEngine {
        func prepare() async throws {}
        func unload() async {}
        func synthesize(_ text: String, config: CtrlConfig) async throws -> Data {
            // Like the real voice, keeps going when its caller is cancelled.
            await Task.detached { try? await Task.sleep(for: .milliseconds(80)) }.value
            return Data(text.utf8)
        }
    }

    @Test("A sentence spoken straight after a stop stays pending until it plays, and the stopped one never does")
    @MainActor
    func speechSpeakerRestartsAfterStop() async {
        let speaker = SpeechSpeaker(engines: [.paradee: SlowEngine()])
        var played: [String] = []
        speaker.playIntegratedWAV = { data, _, _ in
            played.append(String(decoding: data, as: UTF8.self))
            return true
        }
        speaker.speakSentence("Old.", config: CtrlConfig())
        try? await Task.sleep(for: .milliseconds(30))
        speaker.stop()
        speaker.speakSentence("New.", config: CtrlConfig())
        for _ in 0..<200 where played.isEmpty {
            #expect(speaker.isSpeaking && speaker.hasPendingSpeech)
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(played == ["New."])
    }

    @Test("A device change that cuts off one sentence moves on to the next, and a lone emoji is skipped")
    @MainActor
    func speechSpeakerSurvivesDeviceChange() async {
        let speaker = SpeechSpeaker(engines: [.paradee: SlowEngine()])
        var played: [String] = []
        var failed: [String] = []
        speaker.playIntegratedWAV = { data, _, _ in
            played.append(String(decoding: data, as: UTF8.self))
            return true
        }
        speaker.onSpeechFailed = { text, _ in failed.append(text) }
        for sentence in ["One.", "🎉", "Two."] { speaker.speakSentence(sentence, config: CtrlConfig()) }
        try? await Task.sleep(for: .milliseconds(400))
        #expect(played == ["One."])

        speaker.integratedPlaybackInterrupted()
        #expect(played == ["One.", "Two."])
        speaker.integratedPlaybackInterrupted()
        #expect(!speaker.isSpeaking)
        speaker.integratedPlaybackInterrupted()
        #expect(played.count == 2)
        #expect(failed.isEmpty)
    }

    @Test("BrowserInspector.closeTab refuses tab_index <= 0 instead of closing active tab (#16)")
    func browserCloseTabRefusesNonPositiveIndex() {
        let zero = BrowserInspector.closeTab(app: "Safari", tabIndex: 0, titleContains: nil, dryRun: true)
        #expect(!zero.ok)
        #expect(zero.error?.contains(">= 1") == true)

        let neg = BrowserInspector.closeTab(app: "Safari", tabIndex: -2, titleContains: nil, dryRun: true)
        #expect(!neg.ok)
        #expect(neg.error?.contains(">= 1") == true)

        let active = BrowserInspector.closeTab(app: "Safari", tabIndex: nil, titleContains: nil, dryRun: true)
        #expect(active.ok)
    }

    @Test("DesktopExecutor supports keyChord repeatCount and honors cancelActiveActions (#3, #6)")
    func executorKeyChordRepeatAndCancel() {
        let recorder = RecordingPoster()
        let exec = DesktopExecutor(dryRun: true, poster: recorder)
        let res = exec.keyChord("cmd+z", repeatCount: 5)
        #expect(res.ok)
        #expect(res.detail.contains("x5"))
        #expect(res.planned.count >= 10)

        exec.cancelActiveActions()
        let cancelled = exec.keyChord("cmd+z", repeatCount: 3)
        #expect(!cancelled.ok)
        #expect(cancelled.errorCode == "cancelled")
        exec.resetCancellation()
        #expect(!exec.isCancelled)
    }

    @Test("SystemInventory includes >30 projects and explicitly reports omitted count above cap (#25)")
    func systemInventoryProjectListing() {
        let projects = (1...50).map { String(format: "proj-%02d", $0) }
        let inv = SystemInventory(
            osVersion: "26.0", hostName: "mac", displays: [],
            installedApps: ["Safari", "Ghostty"],
            projects: projects,
            defaultBrowser: "Safari"
        )
        let block = inv.formattedPromptBlock()
        #expect(block.contains("proj-01"))
        #expect(block.contains("proj-50"))
        #expect(!block.contains("omitted"))

        let manyProjects = (1...115).map { String(format: "p%03d", $0) }
        let bigInv = SystemInventory(
            osVersion: "26.0", hostName: "mac", displays: [],
            installedApps: [], projects: manyProjects, defaultBrowser: nil
        )
        #expect(bigInv.formattedPromptBlock().contains("(+15 more omitted)"))
    }
}
