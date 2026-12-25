import Carbon.HIToolbox
import CtrlCore
import Testing

@testable import CtrlHotkeys

private let control: UInt64 = 0x0004_0000, option: UInt64 = 0x0008_0000, shift: UInt64 = 0x0002_0000
private let fn: UInt64 = 0x0080_0000, capsLock: UInt64 = 0x0001_0000
private let leftControl: UInt16 = 59, rightControl: UInt16 = 62, leftOption: UInt16 = 58, rightOption: UInt16 = 61

/// A keyboard whose state the test sets.
private final class FakeKeyboard: @unchecked Sendable {
    var flags: UInt64 = 0
    var keys: Set<UInt16> = []
    var mouseIsDown = false
    var presses: UInt32 = 0

    var reader: KeyboardReader {
        KeyboardReader(
            flags: { self.flags }, isKeyDown: { self.keys.contains($0) }, isMouseButtonDown: { self.mouseIsDown },
            presses: { self.presses }
        )
    }
}

@Suite("Keys that work in every app")
@MainActor
final class GlobalInputMonitorTests {
    private let keyboard = FakeKeyboard()
    private var effects: [String] = []
    private var now = 0.0
    private var busy = false
    private let monitor: GlobalInputMonitor

    init() {
        monitor = GlobalInputMonitor(
            clock: SessionClock(), trigger: .controlKey, holdThresholdMs: 180, commandBarShortcut: "option+space",
            keyboard: keyboard.reader
        )
        monitor.onTalk = { [unowned self] in effects.append("\($0)") }
        monitor.onEscape = { [unowned self] in effects.append("esc") }
        monitor.onKillSwitch = { [unowned self] in effects.append("kill") }
        monitor.isBusy = { [unowned self] in busy }
    }

    private func wait(_ seconds: Double) {
        for _ in 0..<Int((seconds * 100).rounded()) {
            now += 0.01
            monitor.look(at: now)
        }
    }

    private func tapEscape() {
        keyboard.keys = [Keys.escapeKeyCode]
        wait(0.05)
        keyboard.keys = []
        wait(0.05)
    }

    @Test("Holding Control starts and ends listening")
    func hold() {
        keyboard.flags = control
        wait(1)
        monitor.wordsHeard()
        keyboard.flags = 0
        wait(1)
        #expect(effects == ["start", "announce", "finish(isSure: true)"])
    }

    @Test("A mouse click makes Control a shortcut")
    func controlClick() {
        keyboard.flags = control
        wait(0.3)
        keyboard.mouseIsDown = true
        wait(0.1)
        keyboard.mouseIsDown = false
        wait(2)
        #expect(effects == ["start", "cancel"])
    }

    @Test("Changing another setting during a press keeps it, and changing the key cancels it")
    func settingsDuringPress() {
        keyboard.flags = control
        wait(1)
        monitor.updateSettings(trigger: .controlKey, holdThresholdMs: 200, commandBarShortcut: "option+space")
        #expect(effects == ["start", "announce"])
        monitor.updateSettings(trigger: .rightOption, holdThresholdMs: 200, commandBarShortcut: "option+space")
        keyboard.flags = 0
        wait(1)
        #expect(effects == ["start", "announce", "cancel"])
    }

    @Test("Esc counts only while there is something to stop")
    func escape() {
        tapEscape()
        tapEscape()
        #expect(effects.isEmpty)
        busy = true
        wait(0.1)
        tapEscape()
        #expect(effects == ["esc"])
        // The first Esc stopped the speech, so nothing is left to stop when the second one comes.
        busy = false
        tapEscape()
        #expect(effects == ["esc", "esc", "kill"])
        tapEscape()
        #expect(effects.count == 3)
    }

    @Test("Each key that can be held to talk is told from the other modifiers")
    func triggers() {
        func state(_ trigger: PushToTalkTrigger, _ flags: UInt64, _ keys: Set<UInt16> = []) -> [Bool] {
            keyboard.flags = flags
            keyboard.keys = keys
            let state = keyboard.reader.modifierState(for: trigger)
            return [state.isDown, state.otherIsDown]
        }
        #expect(state(.controlKey, control) == [true, false])
        #expect(state(.controlKey, control | capsLock) == [true, false])
        #expect(state(.controlKey, control | shift) == [true, true])
        #expect(state(.controlKey, 0) == [false, false])
        #expect(state(.leftControl, control, [leftControl]) == [true, false])
        #expect(state(.leftControl, control, [rightControl]) == [false, false])
        #expect(state(.leftControl, control, [leftControl, rightControl]) == [true, true])
        #expect(state(.rightControl, control, [rightControl]) == [true, false])
        #expect(state(.rightOption, option, [rightOption]) == [true, false])
        #expect(state(.rightOption, option, [leftOption]) == [false, false])
        #expect(state(.rightOption, option | control, [rightOption]) == [true, true])
        #expect(state(.fnKey, fn) == [true, false])
        #expect(state(.fnKey, fn | shift) == [true, true])
        #expect(state(.customCombo("option+space"), option, [49]) == [false, false])
    }

    @Test("Shortcuts need Control, Option, Shift or Command, and one other key")
    func shortcuts() throws {
        let space = try #require(HotKeys.parse("option+space"))
        #expect(space == (UInt32(kVK_Space), UInt32(optionKey)))
        let long = try #require(HotKeys.parse("ctrl+shift+cmd+t"))
        #expect(long == (UInt32(kVK_ANSI_T), UInt32(controlKey | shiftKey | cmdKey)))
        for combo in ["space", "option", "option+shift", "option+a+b", "fn+a", "option+nonsense", ""] {
            #expect(HotKeys.parse(combo) == nil, "\(combo)")
        }
    }
}
