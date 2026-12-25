import CoreGraphics
import CtrlCore
import Foundation
import os

/// Listen-only `CGEventTap`: notices `Esc Esc` (hard killswitch) and when the user last did something. Never blocks or
/// mutates events; ignores events tagged with `Ctrl.eventTag`.
public final class UserInputTap: @unchecked Sendable {
    /// Called on the main thread.
    public var onKillSwitch: (() -> Void)?
    public private(set) var error: String?

    private let clock: SessionClock
    private let watcher = OSAllocatedUnfairLock(initialState: InputWatcher())
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    public init(clock: SessionClock = SessionClock()) {
        self.clock = clock
    }

    public static let mask: CGEventMask = {
        let types: [CGEventType] = [
            .keyDown, .keyUp, .flagsChanged,
            .leftMouseDown, .rightMouseDown, .otherMouseDown,
            .leftMouseUp, .mouseMoved,
            .leftMouseDragged, .rightMouseDragged, .scrollWheel,
        ]
        return types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
    }()

    public static let modifierMask: UInt64 = (
        CGEventFlags.maskAlphaShift.rawValue | CGEventFlags.maskShift.rawValue
            | CGEventFlags.maskControl.rawValue | CGEventFlags.maskAlternate.rawValue
            | CGEventFlags.maskCommand.rawValue | CGEventFlags.maskSecondaryFn.rawValue
    )

    public static func observe(_ type: CGEventType, _ event: CGEvent, time: Double) -> ObservedInput? {
        let kind: ObservedInput.Kind
        switch type {
        case .keyDown: kind = .keyDown
        case .keyUp: kind = .keyUp
        case .flagsChanged: kind = .flagsChanged
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: kind = .mouseDown
        case .leftMouseUp, .rightMouseUp, .otherMouseUp: kind = .mouseUp
        case .mouseMoved: kind = .mouseMove
        case .leftMouseDragged, .rightMouseDragged, .otherMouseDragged: kind = .mouseDrag
        case .scrollWheel: kind = .scroll
        default: return nil
        }
        let code = (kind == .keyDown || kind == .keyUp) ? UInt16(event.getIntegerValueField(.keyboardEventKeycode)) : nil
        return ObservedInput(kind: kind, keyCode: code, userData: event.getIntegerValueField(.eventSourceUserData), time: time)
    }

    /// How long ago the user last typed, clicked, dragged or scrolled.
    public var idleSeconds: Double {
        let now = clock.now()
        return watcher.withLock { $0.idleSeconds(now: now) }
    }

    @discardableResult
    public func start() -> Bool {
        let ref = Unmanaged.passUnretained(self).toOpaque()
        let cb: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let me = Unmanaged<UserInputTap>.fromOpaque(refcon).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                if let t = me.tap { CGEvent.tapEnable(tap: t, enable: true) }
            } else if let o = UserInputTap.observe(type, event, time: me.clock.now()) {
                if me.watcher.withLock({ $0.observe(o) }) { me.onKillSwitch?() }
            }
            return Unmanaged.passUnretained(event)
        }
        guard let t = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: Self.mask,
            callback: cb,
            userInfo: ref
        ) else {
            error = "cannot create input tap (grant Accessibility or Input Monitoring)"
            return false
        }
        tap = t
        source = CFMachPortCreateRunLoopSource(nil, t, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        return true
    }

    public func stop() {
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false) }
        if let s = source { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        tap = nil
        source = nil
    }
}
