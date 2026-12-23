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
}
