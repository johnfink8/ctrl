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

    /// Result of processing one input event alongside event-tap handling hints:
    /// - `swallow`: true when a custom PTT combo's keyDown (including auto-repeats) or keyUp should be consumed.
    /// - `exemptFromUserTakeover`: true when the event is purely engaging/holding/releasing the configured PTT trigger
    ///   (so pressing `⌃` to add a follow-up doesn't cancel a running turn; real chords/clicks still trigger takeover).
    public struct HandlingOutcome: Equatable, Sendable {
        public var effect: Effect
        public var swallow: Bool
        public var exemptFromUserTakeover: Bool

        public init(effect: Effect, swallow: Bool = false, exemptFromUserTakeover: Bool = false) {
            self.effect = effect
            self.swallow = swallow
            self.exemptFromUserTakeover = exemptFromUserTakeover
        }
    }

    public mutating func handleWithHints(_ event: InputEvent) -> HandlingOutcome {
        let wasListening: Bool
        if case .listening = state { wasListening = true } else { wasListening = false }
        let wasArming: Bool
        if case .arming = state { wasArming = true } else { wasArming = false }

        let effect = handle(event)

        switch trigger {
        case .controlKey, .leftControl, .rightControl, .rightOption, .fnKey:
            // Exempt pure bare-modifier PTT press/hold/release from user takeover,
            // while real chords (`Ctrl+C`, `Ctrl+Cmd`, `Ctrl+Click`) still count as user takeover!
            var exempt = false
            if case .flagsChanged(let rawFlags, let keyCode, _) = event {
                let mods = rawFlags & Self.allModifiersMask
                let otherModsDown = (mods & ~targetModifierFlag) != 0
                if !otherModsDown && matchesPhysicalKeyCode(keyCode) {
                    if effect == .beginPreCapture || effect == .startListening || effect == .finishListening ||
                        (effect == .cancelPreCapture && (wasArming || wasListening)) ||
                        ((wasArming || wasListening) && effect == .none) {
                        exempt = true
                    }
                }
            }
            return HandlingOutcome(effect: effect, swallow: false, exemptFromUserTakeover: exempt)

        case .customCombo(let combo):
            var swallow = false
            var exempt = false
            if let keys = Keys.parseCombo(combo) {
                let requiredMods = Keys.flags(for: keys.filter(Keys.isModifier))
                let mainCode = keys.first(where: { !Keys.isModifier($0) }).flatMap { Keys.codes[$0] }
                switch event {
                case .keyDown(let code, _, _):
                    if let mainCode, code == mainCode, (effect == .startListening || wasListening) {
                        swallow = true
                        exempt = true
                    }
                case .keyUp(let code, _, _):
                    if let mainCode, code == mainCode, (effect == .finishListening || wasListening) {
                        swallow = true
                        exempt = true
                    }
                case .flagsChanged(let rawFlags, _, _):
                    let mods = rawFlags & Self.allModifiersMask
                    let extraMods = mods & ~requiredMods
                    // Pressing/releasing ONLY the required modifier(s) of the custom PTT combo shouldn't cancel a running turn.
                    if extraMods == 0 && (mods != 0 || wasListening || effect == .finishListening) {
                        exempt = true
                    }
                case .mouseDown, .tick:
                    break
                }
            }
            return HandlingOutcome(effect: effect, swallow: swallow, exemptFromUserTakeover: exempt)
        }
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

            case .listening:
                if !targetDown {
                    state = .idle
                    return .finishListening
                }
                if otherModsDown {
                    // H7: Slow modifier chord (e.g. hold Control > 180ms then add Cmd/Shift) -> cancel voice!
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

        case .keyDown(_, _, _), .mouseDown(_):
            switch state {
            case .arming, .listening:
                // H7: Classic or slow chord (`Ctrl+C`, `Ctrl+R`, `Ctrl+Click`) -> abort without dispatching voice!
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
