import AppKit
import CtrlCore

/// The keys that work in every app, without a hook into the keyboard and so without a permission:
/// 1. Holding a modifier to talk, from looking at the keyboard every few milliseconds (`HoldToTalk`),
/// 2. the Command Bar shortcut, or a key combination held to talk, which macOS reports (`HotKeys`),
/// 3. Esc and Esc Esc, looked for only while `isBusy`, when there is something to stop.
@MainActor
public final class GlobalInputMonitor {
    public var onTalk: (HoldToTalk.Effect) -> Void = { _ in }
    public var onCommandBarToggle: () -> Void = {}
    public var onEscape: () -> Void = {}
    public var onKillSwitch: () -> Void = {}
    /// Whether Esc would stop something.
    public var isBusy: () -> Bool = { false }
    /// Why a shortcut does not work, or nil.
    public private(set) var error: String?

    private static let restInterval = 0.03
    /// The shortest tap of Esc seen in tests was 20 ms.
    private static let activeInterval = 0.01

    private let clock: SessionClock
    private let keyboard: KeyboardReader
    private let hotKeys = HotKeys()
    private var trigger: PushToTalkTrigger
    private var commandBarShortcut: String
    private var hold: HoldToTalk
    private var escape: EscapeWatch?
    private var comboIsHeld = false
    private var isRunning = false
    private var timer: Timer?
    private var activity: (any NSObjectProtocol)?
    private var observers: [any NSObjectProtocol] = []
    /// Reasons not to look: the display sleeps, or another user is at this Mac.
    private var pauses: Set<Notification.Name> = []

    public convenience init(
        clock: SessionClock = SessionClock(), trigger: PushToTalkTrigger, holdThresholdMs: Int, commandBarShortcut: String
    ) {
        self.init(
            clock: clock, trigger: trigger, holdThresholdMs: holdThresholdMs, commandBarShortcut: commandBarShortcut,
            keyboard: .system
        )
    }

    init(
        clock: SessionClock, trigger: PushToTalkTrigger, holdThresholdMs: Int, commandBarShortcut: String,
        keyboard: KeyboardReader
    ) {
        self.clock = clock
        self.trigger = trigger
        self.commandBarShortcut = commandBarShortcut
        self.keyboard = keyboard
        hold = HoldToTalk(thresholdMs: holdThresholdMs)
        hotKeys.onPress = { [weak self] in self?.pressed($0) }
        hotKeys.onRelease = { [weak self] in self?.released($0) }
    }

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        // macOS slows down the timers of an app without windows otherwise.
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Noticing the key held to talk"
        )
        pauseWhile(NSWorkspace.screensDidSleepNotification, until: NSWorkspace.screensDidWakeNotification)
        pauseWhile(NSWorkspace.sessionDidResignActiveNotification, until: NSWorkspace.sessionDidBecomeActiveNotification)
        registerHotKeys()
        look()
    }

    public func stop() {
        isRunning = false
        timer?.invalidate()
        timer = nil
        hotKeys.removeAll()
        observers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        observers = []
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        _ = hold.abandon()
        comboIsHeld = false
    }

    public func updateSettings(trigger next: PushToTalkTrigger, holdThresholdMs: Int, commandBarShortcut: String) {
        // Any other setting can change mid-press, and forgetting the press would lose its release.
        if next != trigger { abandonPress() }
        trigger = next
        hold.thresholdSeconds = HoldToTalk(thresholdMs: holdThresholdMs).thresholdSeconds
        self.commandBarShortcut = commandBarShortcut
        if isRunning { registerHotKeys() }
    }

    /// Dictation has heard words during the press in progress.
    public func wordsHeard() { hold.wordsHeard() }

    // MARK: - Looking at the Keyboard

    private func pauseWhile(_ begins: Notification.Name, until ends: Notification.Name) {
        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: begins, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pauses.insert(begins)
                self?.abandonPress()
                self?.look()
            }
        })
        observers.append(center.addObserver(forName: ends, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.pauses.remove(begins)
                self?.look()
            }
        })
    }

    /// Looks once, and sees to it that the next look comes in time.
    private func look() {
        guard isRunning, pauses.isEmpty else {
            timer?.invalidate()
            timer = nil
            return
        }
        look(at: clock.now())
        let interval = hold.isActive || escape != nil ? Self.activeInterval : Self.restInterval
        guard timer?.timeInterval != interval else { return }
        timer?.invalidate()
        let next = Timer(timeInterval: interval, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.look() } }
        next.tolerance = interval / 5
        // Also while a menu is open or a window is being dragged.
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }

    func look(at now: Double) {
        lookForHold(at: now)
        lookForEscape(at: now)
    }

    private func lookForHold(at now: Double) {
        let modifiers = keyboard.modifierState(for: trigger)
        guard modifiers.isDown || hold.isActive else { return }
        let reading = HoldToTalk.Reading(
            isDown: modifiers.isDown,
            otherIsDown: modifiers.otherIsDown || keyboard.isMouseButtonDown(),
            presses: keyboard.presses()
        )
        hold.read(reading, at: now).forEach(onTalk)
    }

    private func lookForEscape(at now: Double) {
        guard isBusy() || escape?.awaitsSecond(at: now) == true else {
            escape = nil
            return
        }
        var watch = escape ?? EscapeWatch()
        let press = watch.read(isDown: keyboard.isKeyDown(Keys.escapeKeyCode), at: now)
        escape = watch
        switch press {
        case nil: break
        case .once: onEscape()
        case .twice:
            onEscape()
            onKillSwitch()
        }
    }

    // MARK: - Shortcuts

    private func registerHotKeys() {
        let talkCombo: String? = if case .customCombo(let combo) = trigger { combo } else { nil }
        let problems = [hotKeys.set(.commandBar, to: commandBarShortcut), hotKeys.set(.talk, to: talkCombo)].compactMap { $0 }
        error = problems.isEmpty ? nil : problems.joined(separator: " ")
        for problem in problems { CtrlLogger.shared.error("input", problem) }
    }

    private func pressed(_ name: HotKeys.Name) {
        switch name {
        case .commandBar: onCommandBarToggle()
        case .talk where !comboIsHeld:
            comboIsHeld = true
            onTalk(.start)
            onTalk(.announce)
        case .talk: break
        }
    }

    private func released(_ name: HotKeys.Name) {
        guard name == .talk, comboIsHeld else { return }
        comboIsHeld = false
        onTalk(.finish(isSure: true))
    }

    private func abandonPress() {
        var effects = hold.abandon()
        if comboIsHeld { effects.append(.cancel) }
        comboIsHeld = false
        effects.forEach(onTalk)
    }
}
