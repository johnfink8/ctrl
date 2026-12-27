import CtrlCore
@testable import CtrlSystem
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
        #expect(click.detail == "Dry-run: click(500,250)", "the model gets back the position it gave, not one in another scale")
        #expect(recorder.log.count == 3) // move, down, up
        #expect(recorder.log[1].0.x == 640.0)
        #expect(recorder.log[1].0.y == 200.0)
        #expect(exec.dragNorm1000(from: (500, 250), to: (500, 300), mapping: mapping).detail == "Dry-run: drag(500,250 -> 500,300)")

        let locked = exec.keyChord("ctrl+cmd+q")
        #expect(!locked.ok)
        #expect(locked.errorCode == "refused_chord")

        let badURL = exec.openURL("file:///etc/hosts")
        #expect(!badURL.ok)
        #expect(badURL.errorCode == "open_scheme_refused")
    }

    @Test("The questions ctrl asks Apple's apps are valid AppleScript", arguments: ["finder", "safari", "mail", "notes", "calendar", "reminders"])
    @MainActor
    func appQueriesCompile(app: String) throws {
        let source = try #require(AppQuery.readOnlyScript(for: app))
        let script = try #require(NSAppleScript(source: source))
        var problem: NSDictionary?
        let compiles = script.compileAndReturnError(&problem)
        #expect(compiles, "\(problem ?? [:])")
    }

    @Test("Files open in the app they belong to or the one asked for, but never in an excluded one")
    func openFiles() throws {
        let exec = DesktopExecutor(dryRun: true)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ctrl open \(UUID().uuidString).txt")
        try "x".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        func open(_ path: String, app: String? = nil, excluded: [String] = []) -> ToolExecutionResult {
            exec.openFile(path, app: app, excludedBundleIDs: excluded)
        }
        #expect(open(file.path).ok)
        #expect(open(file.path, app: "TextEdit").detail.hasSuffix(".txt in TextEdit.app"))
        #expect(open(file.path, app: "com.apple.TextEdit").ok)
        #expect(open(file.path, app: "TextEdit", excluded: ["com.apple.TextEdit"]).errorCode == "safety_denied")
        #expect(open("/System/Applications/TextEdit.app", excluded: ["com.apple.TextEdit"]).errorCode == "safety_denied")
        #expect(open("~").detail.contains(FileManager.default.homeDirectoryForCurrentUser.path))
        #expect(open("/no/such/file").errorCode == "open_not_found")
        #expect(open("notes.txt").detail == "Give the full path of 'notes.txt'.")
        #expect(open(file.path, app: "No Such App").errorCode == "open_not_found")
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

    @Test("BrowserInspector matches browser kinds, matches filters in any word order, and flags sensitive webmail")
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

    @Test("BrowserInspector.closeTab refuses tab_index <= 0 instead of closing active tab (#16)")
    func browserCloseTabRefusesNonPositiveIndex() async {
        let zero = await BrowserInspector.closeTab(app: "Safari", tabIndex: 0, titleContains: nil, dryRun: true)
        #expect(!zero.ok)
        #expect(zero.error?.contains(">= 1") == true)

        let neg = await BrowserInspector.closeTab(app: "Safari", tabIndex: -2, titleContains: nil, dryRun: true)
        #expect(!neg.ok)
        #expect(neg.error?.contains(">= 1") == true)

        let active = await BrowserInspector.closeTab(app: "Safari", tabIndex: nil, titleContains: nil, dryRun: true)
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
