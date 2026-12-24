import CoreGraphics
import CtrlCore
import Foundation
import Testing

@testable import CtrlHotkeys

private final class Recorder<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var _values: [Value] = []

    var values: [Value] {
        lock.lock()
        defer { lock.unlock() }
        return _values
    }

    func add(_ value: Value) {
        lock.lock()
        _values.append(value)
        lock.unlock()
    }
}

@MainActor
private func eventually(_ what: String, _ condition: () -> Bool) async {
    for _ in 0..<400 {
        if condition() { return }
        try? await Task.sleep(nanoseconds: 5_000_000)
    }
    Issue.record("Timed out waiting: \(what)")
}

// MARK: - Missed releases

/// A keyboard whose physical state the test sets, separately from the events the hook reports.
private final class FakeKeyboard: @unchecked Sendable {
    private let lock = NSLock()
    private var _controlDown = false

    var controlDown: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _controlDown
        }
        set {
            lock.lock()
            _controlDown = newValue
            lock.unlock()
        }
    }

    var reader: KeyStateReader {
        KeyStateReader(flags: { [self] in controlDown ? CGEventFlags.maskControl.rawValue : 0 }, isKeyDown: { _ in false })
    }
}

@Suite("Push-to-Talk releases the keyboard hook never reports")
@MainActor
struct MissedReleaseTests {
    private let keyboard = FakeKeyboard()
    private let effects = Recorder<String>()
    private let monitor: GlobalInputMonitor

    init() {
        monitor = GlobalInputMonitor(holdThresholdMs: 0, keyState: keyboard.reader)
        monitor.onPTTStartListening = { [effects] in effects.add("start") }
        monitor.onPTTFinishListening = { [effects] in effects.add("finish") }
        monitor.onPTTCancelPreCapture = { [effects] in effects.add("cancel") }
    }

    private func report(control down: Bool, tag: Int64 = 0) throws {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 59, keyDown: down))
        event.type = .flagsChanged
        event.flags = down ? .maskControl : []
        event.setIntegerValueField(.eventSourceUserData, value: tag)
        _ = monitor.handleCGEvent(.flagsChanged, event)
    }

    private func press() throws {
        keyboard.controlDown = true
        try report(control: true)
        #expect(effects.values == ["start"])
    }

    @Test("A reported release ends the press once")
    func reportedRelease() throws {
        try press()
        monitor.checkHeldKey()
        keyboard.controlDown = false
        try report(control: false)
        monitor.checkHeldKey()
        monitor.checkHeldKey()
        #expect(effects.values == ["start", "finish"])
    }

    @Test("An unreported release ends the press by itself, and a late report changes nothing")
    func unreportedRelease() async throws {
        try press()
        keyboard.controlDown = false
        await eventually("the regular check to end the press") { effects.values.count == 2 }
        try report(control: false)
        #expect(effects.values == ["start", "finish"])
    }

    @Test("A release while the hook was off ends the press as soon as the hook is back")
    func releaseWhileHookOff() throws {
        for reason in [CGEventType.tapDisabledByTimeout, .tapDisabledByUserInput] {
            let before = effects.values.count
            keyboard.controlDown = true
            try report(control: true)
            keyboard.controlDown = false
            monitor.hookWasDisabled(reason)
            #expect(effects.values.suffix(from: before) == ["start", "finish"])
        }
    }

    @Test("A press survives the hook being switched off while the key is still down")
    func hookOffWhileHeld() throws {
        try press()
        monitor.hookWasDisabled(.tapDisabledByTimeout)
        for _ in 0..<10 { monitor.checkHeldKey() }
        #expect(effects.values == ["start"])
        try report(control: false)
        #expect(effects.values == ["start", "finish"])
    }

    @Test("ctrl typing during a press does not end it")
    func ownTypingDuringPress() throws {
        try press()
        keyboard.controlDown = false // what macOS can report after ctrl types, although the key is still held
        try report(control: false, tag: Ctrl.eventTag)
        for _ in 0..<10 { monitor.checkHeldKey() }
        #expect(effects.values == ["start"])
        try report(control: false)
        #expect(effects.values == ["start", "finish"])
    }

    @Test("Changing another setting during a press keeps its release")
    func settingsDuringPress() throws {
        try press()
        monitor.updateSettings(
            trigger: .controlKey, holdThresholdMs: 200, commandBarShortcut: "option+space"
        )
        try report(control: false)
        #expect(effects.values == ["start", "finish"])
    }

    @Test("Changing the Push-to-Talk key during a press cancels it")
    func triggerChangeDuringPress() throws {
        try press()
        monitor.updateSettings(
            trigger: .rightOption, holdThresholdMs: 0, commandBarShortcut: "option+space"
        )
        #expect(effects.values == ["start", "cancel"])
        try report(control: false)
        #expect(effects.values == ["start", "cancel"])
    }
}

// MARK: - Taking over

@Suite("What counts as the user taking over")
@MainActor
struct TakeoverTests {
    private let effects = Recorder<String>()
    private let monitor = GlobalInputMonitor()

    init() {
        monitor.agentBusy = { true }
        monitor.onUserTakeover = { [effects] in effects.add("takeover") }
        monitor.onKillSwitch = { [effects] in effects.add("kill") }
    }

    private func move(times: Int) throws {
        for step in 0..<times {
            let event = try #require(CGEvent(
                mouseEventSource: nil, mouseType: .mouseMoved,
                mouseCursorPosition: CGPoint(x: step * 80, y: step * 40), mouseButton: .left
            ))
            #expect(!monitor.handleCGEvent(.mouseMoved, event))
        }
    }

    private func press(_ keyCode: CGKeyCode) throws {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true))
        _ = monitor.handleCGEvent(.keyDown, event)
    }

    @Test("Moving the mouse never stops a running task")
    func movement() throws {
        try move(times: 40)
        #expect(effects.values.isEmpty)
    }

    @Test("Clicking, scrolling and typing still do")
    func deliberateInput() throws {
        let click = try #require(CGEvent(
            mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: .zero, mouseButton: .left
        ))
        _ = monitor.handleCGEvent(.leftMouseDown, click)
        #expect(effects.values.count == 1)
        let scroll = try #require(CGEvent(
            scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 3, wheel2: 0, wheel3: 0
        ))
        _ = monitor.handleCGEvent(.scrollWheel, scroll)
        #expect(effects.values.count == 2)
        try press(0)
        #expect(effects.values == ["takeover", "takeover", "takeover"])
    }

    @Test("Esc twice stops everything, also with the mouse moving in between")
    func killSwitch() throws {
        try press(53)
        try move(times: 5)
        try press(53)
        #expect(effects.values == ["takeover", "kill"])
    }
}
