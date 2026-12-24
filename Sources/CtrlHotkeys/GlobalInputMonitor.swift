import CoreGraphics
import CtrlCore
import CtrlSystem
import Foundation

/// Reads the current keyboard state directly, independent of the keyboard hook.
struct KeyStateReader: Sendable {
    var flags: @Sendable () -> UInt64
    var isKeyDown: @Sendable (UInt16) -> Bool

    /// Combines both of macOS's records: a remapper's key can appear in only one of them.
    static let system = KeyStateReader(
        flags: {
            CGEventSource.flagsState(.hidSystemState).union(CGEventSource.flagsState(.combinedSessionState)).rawValue
        },
        isKeyDown: {
            CGEventSource.keyState(.hidSystemState, key: $0) || CGEventSource.keyState(.combinedSessionState, key: $0)
        }
    )
}

/// Global input monitor combining:
/// 1. `PushToTalkStateMachine` (bare `⌃ Control` hold with chord-safe abort on `Ctrl+C`/`Ctrl+Click`, or custom hotkey),
/// 2. Command Bar global shortcut (default `option+space`, configurable),
/// 3. `InputArbiter` (`Esc Esc` killswitch + deliberate user takeover while agent is acting).
///
/// Its `CGEventTap` runs on the main run loop and macOS waits for it on every key and mouse event, so nothing may block the
/// main thread for long. It ignores `Ctrl.eventTag` events.
public final class GlobalInputMonitor: @unchecked Sendable {
    public var onPTTBeginPreCapture: (@Sendable () -> Void)?
    public var onPTTCancelPreCapture: (@Sendable () -> Void)?
    public var onPTTStartListening: (@Sendable () -> Void)?
    public var onPTTFinishListening: (@Sendable () -> Void)?
    public var onCommandBarToggle: (@Sendable () -> Void)?
    public var onEscape: (@Sendable () -> Void)?
    public var onKillSwitch: (@Sendable () -> Void)?
    public var onUserTakeover: (@Sendable () -> Void)?
    public var agentBusy: @Sendable () -> Bool = { false }

    public private(set) var error: String?
    public private(set) var isRunning = false

    /// Finding #3: Seconds elapsed since the last observed user keyboard/mouse/scroll input.
    /// Combines `InputArbiter.idleFor(now:)` with macOS `CGEventSource.secondsSinceLastEventType`
    /// so we never treat an actively typing/mousing user as idle even right after launch.
    public var idleForSeconds: Double {
        lock.lock()
        let arbiterIdle = arbiter.idleFor(now: clock.now())
        lock.unlock()
        let anyEvent = CGEventType(rawValue: ~0) ?? .keyDown
        let cgIdle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyEvent)
        return min(arbiterIdle, cgIdle)
    }

    private let lock = NSLock()
    private let clock: SessionClock
    private var ptt: PushToTalkStateMachine
    private var arbiter = InputArbiter()
    private var commandBarCombo: (keyCode: UInt16, requiredFlags: UInt64)?
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var armTimer: DispatchSourceTimer?
    private var heldKey = HeldKeyCheck()
    private var heldKeyTimer: DispatchSourceTimer?
    private let keyState: KeyStateReader
    private static let heldKeyInterval = DispatchTimeInterval.milliseconds(250)

    public convenience init(
        clock: SessionClock = SessionClock(),
        trigger: PushToTalkTrigger = .controlKey,
        holdThresholdMs: Int = 180,
        commandBarShortcut: String = "option+space",
        pointerTolerance: PointerTolerance = .standard
    ) {
        self.init(
            clock: clock,
            trigger: trigger,
            holdThresholdMs: holdThresholdMs,
            commandBarShortcut: commandBarShortcut,
            pointerTolerance: pointerTolerance,
            keyState: .system
        )
    }

    init(
        clock: SessionClock = SessionClock(),
        trigger: PushToTalkTrigger = .controlKey,
        holdThresholdMs: Int = 180,
        commandBarShortcut: String = "option+space",
        pointerTolerance: PointerTolerance = .standard,
        keyState: KeyStateReader
    ) {
        self.clock = clock
        self.keyState = keyState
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
        // Any other setting can change mid-press, and forgetting the press would lose its release.
        let triggerChanged = ptt.trigger != trigger
        let abandonsPress = triggerChanged && ptt.state != .idle
        if triggerChanged {
            ptt.trigger = trigger
            ptt.reset()
            cancelArmTimerLocked()
            cancelHeldKeyTimerLocked()
        }
        ptt.holdThresholdSeconds = Double(max(0, holdThresholdMs)) / 1000.0
        commandBarCombo = Self.parseShortcut(commandBarShortcut)
        arbiter.apply(pointerTolerance)
        lock.unlock()
        if abandonsPress { dispatchEffect(.cancelPreCapture) }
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
                me.hookWasDisabled(type)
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
        cancelHeldKeyTimerLocked()
        ptt.reset()
        lock.unlock()

        if let t { CGEvent.tapEnable(tap: t, enable: false) }
        if let s { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
    }

    /// Processes one CGEvent. Returns `true` when the active tap should swallow the event
    /// (e.g. `⌥Space` Command Bar shortcut or custom PTT combo).
    func handleCGEvent(_ type: CGEventType, _ event: CGEvent) -> Bool {
        let userData = event.getIntegerValueField(.eventSourceUserData)
        if userData == Ctrl.eventTag {
            if type == .keyDown || type == .keyUp || type == .flagsChanged {
                lock.lock()
                heldKey.distrustReadings(at: clock.now())
                lock.unlock()
            }
            return false
        }
        let now = clock.now()
        let rawFlags = event.flags.rawValue & UserInputTap.modifierMask
        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))

        // 1. Check Command Bar shortcut (`keyDown` matching configured combo) — swallow so ⌥Space never types NBSP!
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

        // 2. Feed PushToTalkStateMachine BEFORE InputArbiter so pressing the configured PTT trigger
        // (e.g. holding ⌃ to queue a follow-up) doesn't cancel a running turn as user takeover,
        // while real chords (`Ctrl+C`, `Ctrl+Click`) still interrupt cleanly.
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

        var pttOutcome = PushToTalkStateMachine.HandlingOutcome(effect: .none)
        if let pttEvent {
            lock.lock()
            let wasIdle = ptt.state == .idle
            pttOutcome = ptt.handleWithHints(pttEvent)
            if ptt.state == .idle {
                cancelHeldKeyTimerLocked()
            } else if wasIdle {
                startHeldKeyTimerLocked(now: now)
            }
            if pttOutcome.effect == .beginPreCapture {
                scheduleArmTimerLocked(delaySeconds: ptt.holdThresholdSeconds)
            } else if pttOutcome.effect == .cancelPreCapture || pttOutcome.effect == .finishListening {
                cancelArmTimerLocked()
            }
            lock.unlock()
        }

        // 3. Feed UserInputTap / InputArbiter (Esc Esc killswitch + deliberate user takeover).
        if let observed = UserInputTap.observe(type, event, time: now) {
            if observed.kind == .keyDown, observed.keyCode == Keys.escapeKeyCode {
                onEscape?()
            }
            if !pttOutcome.exemptFromUserTakeover {
                let busy = agentBusy()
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
        }

        dispatchEffect(pttOutcome.effect)
        return pttOutcome.swallow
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

    /// macOS switches the hook off when it responds too slowly, and events are lost until it is back on.
    func hookWasDisabled(_ type: CGEventType) {
        let reason = type == .tapDisabledByTimeout ? "it was too slow to respond" : "of user input"
        CtrlLogger.shared.warn("input", "macOS switched the keyboard hook off because \(reason); switching it back on")
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: true)
            if !CGEvent.tapIsEnabled(tap: tap) {
                CtrlLogger.shared.error("input", "The keyboard hook could not be switched back on; hotkeys will not work")
            }
        }
        lock.lock()
        let missedRelease = ptt.state != .idle && heldKey.keyIsReadable && !triggerIsDownLocked()
        lock.unlock()
        if missedRelease { endPress(because: "it happened while the keyboard hook was off") }
    }

    /// Runs regularly during a press to notice a release that the hook never reported.
    func checkHeldKey() {
        lock.lock()
        guard ptt.state != .idle else {
            cancelHeldKeyTimerLocked()
            lock.unlock()
            return
        }
        let verdict = heldKey.read(isDown: triggerIsDownLocked(), at: clock.now())
        lock.unlock()
        switch verdict {
        case .held:
            break
        case .released:
            endPress(because: "the key is up")
        case .unreadableLimitReached:
            endPress(because: "the key's state cannot be read and \(Int(HeldKeyCheck.unreadableLimitSeconds))s passed without a release")
        }
    }

    private func endPress(because reason: String) {
        lock.lock()
        cancelArmTimerLocked()
        cancelHeldKeyTimerLocked()
        let effect = ptt.releaseUnseen()
        lock.unlock()
        CtrlLogger.shared.warn("input", "Ending a Push-to-Talk press whose release was not reported: \(reason)")
        dispatchEffect(effect)
    }

    private func triggerIsDownLocked() -> Bool {
        ptt.isTriggerHeld(flags: keyState.flags(), isKeyDown: keyState.isKeyDown)
    }

    private func startHeldKeyTimerLocked(now: Double) {
        cancelHeldKeyTimerLocked()
        heldKey.pressBegan(at: now)
        _ = heldKey.read(isDown: triggerIsDownLocked(), at: now)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + Self.heldKeyInterval, repeating: Self.heldKeyInterval)
        timer.setEventHandler { [weak self] in self?.checkHeldKey() }
        heldKeyTimer = timer
        timer.resume()
    }

    private func cancelHeldKeyTimerLocked() {
        heldKeyTimer?.cancel()
        heldKeyTimer = nil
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
