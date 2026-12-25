import Foundation

/// Pure, clock-injected Push-to-Talk state machine.
///
/// Designed specifically so bare `⌃ Control` works effortlessly as the default Push-to-Talk key
/// WITHOUT ever misfiring on normal shortcuts (`Ctrl+C`, `Ctrl+R`, `Ctrl+A`, `Ctrl+Tab`, `Ctrl+Click`):
/// 1. When bare `⌃ Control` goes down alone: enters `.arming` and emits `.beginPreCapture` so mic
///    pre-roll + AX table capture overlap speech immediately.
/// 2. If ANY other key, mouse click, or second modifier fires while `.arming`: immediately aborts to
///    `.abortedChord` and emits `.cancelPreCapture` — listening pill never shows!
/// 3. Once held cleanly past `holdThresholdSeconds` (default 180 ms): enters `.listening` and emits
///    `.startListening`.
/// 4. On release while `.listening`: returns to `.idle` and emits `.finishListening` (exact hardware EOS).
/// 5. On quick tap release while `.arming` (< threshold): returns to `.idle` and emits `.cancelPreCapture`.
public struct PushToTalkStateMachine: Sendable {
    public enum State: Equatable, Sendable {
        case idle
        case arming(since: Double)
        case listening(since: Double)
        /// User pressed a chord (`Ctrl+C`, `Ctrl+Click`, etc.); ignore until trigger modifier is released.
        case abortedChord
    }

    public enum Effect: Equatable, Sendable {
        case none
        /// Modifier pressed alone: silently warm mic pre-roll + AX capture without showing listening UI.
        case beginPreCapture
        /// Chord detected or quick tap released: discard pre-capture quietly.
        case cancelPreCapture
        /// Hold threshold passed cleanly: show listening pill and stream audio to STT.
        case startListening
        /// Trigger released after listening: finalize transcript and dispatch turn.
        case finishListening
    }

    public enum InputEvent: Equatable, Sendable {
        /// Modifier state change (`flags` = device-independent modifier bitmask; `keyCode` = physical modifier keycode).
        case flagsChanged(flags: UInt64, keyCode: UInt16?, time: Double)
        case keyDown(keyCode: UInt16, flags: UInt64, time: Double)
        case keyUp(keyCode: UInt16, flags: UInt64, time: Double)
        case mouseDown(time: Double)
        /// Periodic or scheduled timer tick to promote `.arming` -> `.listening` once hold threshold elapses.
        case tick(time: Double)
    }

    public var trigger: PushToTalkTrigger
    public var holdThresholdSeconds: Double
    public private(set) var state: State = .idle

    // macOS hardware virtual keycodes for left/right modifier keys
    public static let leftControlCode: UInt16 = 59
    public static let rightControlCode: UInt16 = 62
    public static let rightOptionCode: UInt16 = 61
    public static let fnCode: UInt16 = 63

    private static let controlFlag: UInt64 = 0x0004_0000
    private static let optionFlag: UInt64 = 0x0008_0000
    private static let shiftFlag: UInt64 = 0x0002_0000
    private static let cmdFlag: UInt64 = 0x0010_0000
    private static let fnFlag: UInt64 = 0x0080_0000
    private static let allModifiersMask: UInt64 = controlFlag | optionFlag | shiftFlag | cmdFlag | fnFlag

    public init(trigger: PushToTalkTrigger = .controlKey, holdThresholdMs: Int = 180) {
        self.trigger = trigger
        self.holdThresholdSeconds = Double(max(0, holdThresholdMs)) / 1000.0
    }

    public mutating func reset() {
        state = .idle
    }

    /// What an input event leads to, and whether the event tap should keep it from other apps: the keys of a custom combo,
    /// including auto-repeats, must not type into them.
    public struct HandlingOutcome: Equatable, Sendable {
        public var effect: Effect
        public var swallow: Bool

        public init(effect: Effect, swallow: Bool = false) {
            self.effect = effect
            self.swallow = swallow
        }
    }

    public mutating func handleWithHints(_ event: InputEvent) -> HandlingOutcome {
        let wasListening = if case .listening = state { true } else { false }
        let effect = handle(event)
        guard case .customCombo(let combo) = trigger, let keys = Keys.parseCombo(combo),
              let mainCode = keys.first(where: { !Keys.isModifier($0) }).flatMap({ Keys.codes[$0] }) else {
            return HandlingOutcome(effect: effect)
        }
        let swallow = switch event {
        case .keyDown(let code, _, _): code == mainCode && (effect == .startListening || wasListening)
        case .keyUp(let code, _, _): code == mainCode && (effect == .finishListening || wasListening)
        case .flagsChanged, .mouseDown, .tick: false
        }
        return HandlingOutcome(effect: effect, swallow: swallow)
    }

    public mutating func handle(_ event: InputEvent) -> Effect {
        switch trigger {
        case .controlKey, .leftControl, .rightControl, .rightOption, .fnKey:
            return handleBareModifier(event)
        case .customCombo(let combo):
            return handleCustomCombo(event, combo: combo)
        }
    }

    /// Ends the press in progress as its release would, for when that release was never reported.
    public mutating func releaseUnseen() -> Effect {
        defer { state = .idle }
        switch state {
        case .idle, .abortedChord: return .none
        case .arming: return .cancelPreCapture
        case .listening: return .finishListening
        }
    }

    /// Whether the trigger is down, by the same rules that decide when a press ends.
    public func isTriggerHeld(flags: UInt64, isKeyDown: (UInt16) -> Bool) -> Bool {
        guard case .customCombo(let combo) = trigger else { return flags & targetModifierFlag != 0 }
        guard let keys = Keys.parseCombo(combo),
              let main = keys.first(where: { !Keys.isModifier($0) }).flatMap({ Keys.codes[$0] }) else { return false }
        let requiredMods = Keys.flags(for: keys.filter(Keys.isModifier))
        return flags & requiredMods == requiredMods && isKeyDown(main)
    }

    // MARK: - Bare Modifier Hold (Default: ⌃ Control)

    private var targetModifierFlag: UInt64 {
        switch trigger {
        case .controlKey, .leftControl, .rightControl: return Self.controlFlag
        case .rightOption: return Self.optionFlag
        case .fnKey: return Self.fnFlag
        case .customCombo: return 0
        }
    }

    private func matchesPhysicalKeyCode(_ code: UInt16?) -> Bool {
        switch trigger {
        case .controlKey:
            guard let code else { return true }
            return code == Self.leftControlCode || code == Self.rightControlCode
        case .leftControl:
            return code == Self.leftControlCode
        case .rightControl:
            return code == Self.rightControlCode
        case .rightOption:
            return code == Self.rightOptionCode
        case .fnKey:
            return code == Self.fnCode
        case .customCombo:
            return false
        }
    }

    /// Another key or a click soon after the trigger makes a shortcut, such as a slow `Ctrl+C` or `Ctrl+Click`.
    /// Later on, the user is talking and doing something else besides.
    private func isSlowChord(since: Double, now: Double) -> Bool { now - since < Self.slowChordSeconds }

    private static let slowChordSeconds = 0.5

    private mutating func handleBareModifier(_ event: InputEvent) -> Effect {
        let targetFlag = targetModifierFlag
        switch event {
        case .flagsChanged(let rawFlags, let keyCode, let t):
            let mods = rawFlags & Self.allModifiersMask
            let targetDown = (mods & targetFlag) != 0
            let otherModsDown = (mods & ~targetFlag) != 0

            switch state {
            case .idle:
                if targetDown && !otherModsDown && matchesPhysicalKeyCode(keyCode) {
                    if holdThresholdSeconds <= 0 {
                        state = .listening(since: t)
                        return .startListening
                    }
                    state = .arming(since: t)
                    return .beginPreCapture
                }
                return .none

            case .arming:
                if !targetDown {
                    // Quick tap released before threshold -> cancel pre-capture cleanly
                    state = .idle
                    return .cancelPreCapture
                }
                if otherModsDown {
                    // User added Shift/Cmd/Option (e.g. Ctrl+Cmd+...) -> abort chord!
                    state = .abortedChord
                    return .cancelPreCapture
                }
                return .none

            case .listening(let since):
                if !targetDown {
                    state = .idle
                    return .finishListening
                }
                if otherModsDown, isSlowChord(since: since, now: t) {
                    state = .abortedChord
                    return .cancelPreCapture
                }
                return .none

            case .abortedChord:
                if !targetDown {
                    state = .idle
                }
                return .none
            }

        case .keyDown(_, _, let t), .mouseDown(let t):
            switch state {
            case .arming:
                state = .abortedChord
                return .cancelPreCapture
            case .listening(let since) where isSlowChord(since: since, now: t):
                state = .abortedChord
                return .cancelPreCapture
            default:
                return .none
            }

        case .keyUp(_, _, _):
            return .none

        case .tick(let t):
            if case .arming(let since) = state, (t - since) >= holdThresholdSeconds {
                state = .listening(since: t)
                return .startListening
            }
            return .none
        }
    }

    // MARK: - Custom Hotkey Combo (e.g. "option+space")

    private mutating func handleCustomCombo(_ event: InputEvent, combo: String) -> Effect {
        guard let keys = Keys.parseCombo(combo) else { return .none }
        let requiredMods = Keys.flags(for: keys.filter(Keys.isModifier))
        let mainKeyName = keys.first { !Keys.isModifier($0) }
        guard let mainCode = mainKeyName.flatMap({ Keys.codes[$0] }) else { return .none }

        switch event {
        case .keyDown(let code, let rawFlags, let t):
            let mods = rawFlags & Self.allModifiersMask
            if state == .idle && code == mainCode && (mods & requiredMods) == requiredMods {
                state = .listening(since: t)
                return .startListening
            }
            return .none

        case .keyUp(let code, _, _):
            if case .listening = state, code == mainCode {
                state = .idle
                return .finishListening
            }
            return .none

        case .flagsChanged(let rawFlags, _, _):
            let mods = rawFlags & Self.allModifiersMask
            if case .listening = state, requiredMods != 0, (mods & requiredMods) != requiredMods {
                state = .idle
                return .finishListening
            }
            return .none

        case .mouseDown, .tick:
            return .none
        }
    }
}
