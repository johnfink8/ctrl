import CoreGraphics
import CtrlCore
import Foundation

/// Listen-only global input monitor combining:
/// 1. `PushToTalkStateMachine` (bare `⌃ Control` hold with chord-safe abort on `Ctrl+C`/`Ctrl+Click`, or custom hotkey),
/// 2. Command Bar global shortcut (default `option+space`, configurable),
/// 3. `InputArbiter` (`Esc Esc` killswitch + deliberate user takeover while agent is acting).
///
/// Listen-only `CGEventTap` never blocks or delays normal keyboard/mouse traffic and ignores `Ctrl.eventTag` events.
public final class GlobalInputMonitor: @unchecked Sendable {
    public var onPTTBeginPreCapture: (@Sendable () -> Void)?
    public var onPTTCancelPreCapture: (@Sendable () -> Void)?
    public var onPTTStartListening: (@Sendable () -> Void)?
    public var onPTTFinishListening: (@Sendable () -> Void)?
    public var onCommandBarToggle: (@Sendable () -> Void)?
    public var onEscape: (@Sendable () -> Void)?
    public var onConfirmApprove: (@Sendable () -> Void)?
    public var onKillSwitch: (@Sendable () -> Void)?
    public var onUserTakeover: (@Sendable () -> Void)?
    public var agentBusy: @Sendable () -> Bool = { false }
    public var awaitingConfirmation: @Sendable () -> Bool = { false }

    public private(set) var error: String?
    public private(set) var isRunning = false

    private let lock = NSLock()
    private let clock: SessionClock
    private var ptt: PushToTalkStateMachine
    private var arbiter = InputArbiter()
    private var commandBarCombo: (keyCode: UInt16, requiredFlags: UInt64)?
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var armTimer: DispatchSourceTimer?

    public init(
        clock: SessionClock = SessionClock(),
        trigger: PushToTalkTrigger = .controlKey,
        holdThresholdMs: Int = 180,
        commandBarShortcut: String = "option+space",
        pointerTolerance: PointerTolerance = .standard
    ) {
        self.clock = clock
        self.ptt = PushToTalkStateMachine(trigger: trigger, holdThresholdMs: holdThresholdMs)
        self.arbiter = InputArbiter(tolerance: pointerTolerance)
        self.commandBarCombo = Self.parseShortcut(commandBarShortcut)
    }

    public func updateSettings(
        trigger: PushToTalkTrigger,
        holdThresholdMs: Int,
        commandBarShortcut: String,
        pointerTolerance: PointerTolerance
    ) {
        lock.lock()
        ptt.trigger = trigger
        ptt.holdThresholdSeconds = Double(max(0, holdThresholdMs)) / 1000.0
        ptt.reset()
        commandBarCombo = Self.parseShortcut(commandBarShortcut)
        arbiter.apply(pointerTolerance)
        cancelArmTimerLocked()
        lock.unlock()
    }

    @discardableResult
    public func start() -> Bool {
        lock.lock()
        if isRunning {
            lock.unlock()
            return true
        }
        lock.unlock()

        let ref = Unmanaged.passUnretained(self).toOpaque()
        let cb: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<GlobalInputMonitor>.fromOpaque(refcon).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let t = me.tap { CGEvent.tapEnable(tap: t, enable: true) }
                return Unmanaged.passUnretained(event)
            }
            let swallow = me.handleCGEvent(type, event)
            return swallow ? nil : Unmanaged.passUnretained(event)
        }

        // H3: Prefer an active tap (`.defaultTap`) so Command Bar (`⌥Space`), custom PTT combos,
        // and confirmation `Return`/`Esc` are swallowed instead of typing into the focused app.
        // Fall back to `.listenOnly` if only Input Monitoring is granted.
        let createdTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: UserInputTap.mask,
            callback: cb,
            userInfo: ref
        ) ?? CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: UserInputTap.mask,
            callback: cb,
            userInfo: ref
        )

        guard let t = createdTap else {
            lock.lock()
            error = "Cannot start global hotkey monitor (grant Accessibility or Input Monitoring in System Settings)."
            lock.unlock()
            return false
        }

        let src = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)

        lock.lock()
        tap = t
        runLoopSource = src
        isRunning = true
        error = nil
        lock.unlock()
        return true
    }

    public func stop() {
        lock.lock()
        let t = tap
        let s = runLoopSource
        tap = nil
        runLoopSource = nil
        isRunning = false
        cancelArmTimerLocked()
        ptt.reset()
        lock.unlock()

        if let t { CGEvent.tapEnable(tap: t, enable: false) }
        if let s { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
    }

    /// Processes one CGEvent. Returns `true` when the active tap should swallow the event
    /// (e.g. `⌥Space` Command Bar shortcut, custom PTT combo, or Return/Esc while confirming).
    private func handleCGEvent(_ type: CGEventType, _ event: CGEvent) -> Bool {
        let userData = event.getIntegerValueField(.eventSourceUserData)
        if userData == Ctrl.eventTag { return false }
        let now = clock.now()
        let rawFlags = event.flags.rawValue & UserInputTap.modifierMask
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))

        // B1: Keyboard approve (`Return`) / deny (`Esc`) while a confirmation bar is open.
        // Only physical non-synthetic events reach here (`userData != Ctrl.eventTag`).
        let isConfirming = awaitingConfirmation()
        if isConfirming && type == .keyDown {
            let noMods = (rawFlags & ~CGEventFlags.maskAlphaShift.rawValue) == 0
            if keyCode == Keys.codes["return"] && noMods {
                onConfirmApprove?()
                return true
            }
            if keyCode == Keys.escapeKeyCode {
                onEscape?()
                return true
            }
        }

        // 1. Feed UserInputTap / InputArbiter (Esc Esc killswitch + user takeover).
        // B1: Takeover is suspended while awaiting confirmation so moving/clicking Allow never cancels!
        if let observed = UserInputTap.observe(type, event, time: now) {
            if observed.kind == .keyDown, observed.keyCode == Keys.escapeKeyCode {
                onEscape?()
            }
            let busy = !isConfirming && agentBusy()
            lock.lock()
            let decision = arbiter.observe(observed, agentBusy: busy)
            lock.unlock()
            switch decision {
            case .killAll:
                onKillSwitch?()
            case .interrupt:
                onUserTakeover?()
            case .ignore:
                break
            }
        }

        // 2. Check Command Bar shortcut (`keyDown` matching configured combo) — swallow so ⌥Space never types NBSP!
        if type == .keyDown {
            lock.lock()
            let combo = commandBarCombo
            lock.unlock()
            if let combo, keyCode == combo.keyCode, (rawFlags & combo.requiredFlags) == combo.requiredFlags {
                let extraMods = rawFlags & ~combo.requiredFlags & ~CGEventFlags.maskAlphaShift.rawValue
                if extraMods == 0 {
                    onCommandBarToggle?()
                    return true
                }
            }
        }

        // 3. Feed PushToTalkStateMachine
        let pttEvent: PushToTalkStateMachine.InputEvent?
        switch type {
        case .flagsChanged:
            pttEvent = .flagsChanged(flags: rawFlags, keyCode: keyCode, time: now)
        case .keyDown:
            pttEvent = .keyDown(keyCode: keyCode, flags: rawFlags, time: now)
        case .keyUp:
            pttEvent = .keyUp(keyCode: keyCode, flags: rawFlags, time: now)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown:
            pttEvent = .mouseDown(time: now)
        default:
            pttEvent = nil
        }

        guard let pttEvent else { return false }
        lock.lock()
        let isCustomCombo: Bool
        if case .customCombo = ptt.trigger { isCustomCombo = true } else { isCustomCombo = false }
        let effect = ptt.handle(pttEvent)
        if effect == .beginPreCapture {
            scheduleArmTimerLocked(delaySeconds: ptt.holdThresholdSeconds)
        } else if effect == .cancelPreCapture || effect == .finishListening {
            cancelArmTimerLocked()
        }
        lock.unlock()

        dispatchEffect(effect)
        // H3: Swallow custom PTT combo keyDown/keyUp so it doesn't type into focused apps; never swallow bare modifiers.
        if isCustomCombo && (effect == .startListening || effect == .finishListening) && (type == .keyDown || type == .keyUp) {
            return true
        }
        return false
    }

    private func scheduleArmTimerLocked(delaySeconds: Double) {
        cancelArmTimerLocked()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        let delayMs = max(10, Int((delaySeconds * 1000).rounded()))
        timer.schedule(deadline: .now() + .milliseconds(delayMs))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let now = self.clock.now()
            self.lock.lock()
            let eff = self.ptt.handle(.tick(time: now))
            self.armTimer = nil
            self.lock.unlock()
            self.dispatchEffect(eff)
        }
        armTimer = timer
        timer.resume()
    }

    private func cancelArmTimerLocked() {
        armTimer?.cancel()
        armTimer = nil
    }

    private func dispatchEffect(_ effect: PushToTalkStateMachine.Effect) {
        switch effect {
        case .none: break
        case .beginPreCapture: onPTTBeginPreCapture?()
        case .cancelPreCapture: onPTTCancelPreCapture?()
        case .startListening: onPTTStartListening?()
        case .finishListening: onPTTFinishListening?()
        }
    }

    private static func parseShortcut(_ combo: String) -> (keyCode: UInt16, requiredFlags: UInt64)? {
        guard let keys = Keys.parseCombo(combo) else { return nil }
        let mods = keys.filter(Keys.isModifier)
        // M3 defense-in-depth: never register a modifier-less single letter as a global hotkey.
        guard !mods.isEmpty else { return nil }
        guard let main = keys.first(where: { !Keys.isModifier($0) }),
              let code = Keys.codes[main] else { return nil }
        return (code, Keys.flags(for: mods))
    }
}
