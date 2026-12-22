import ApplicationServices
import CoreGraphics
import CtrlCore
import Foundation

public enum PostTarget: Hashable, Sendable {
    /// HID event stream (moves real pointer / sends to frontmost app).
    case system
    /// Direct per-PID posting (does not move real pointer).
    case process(pid_t)
}

public protocol EventPoster: AnyObject, Sendable {
    func post(_ e: OSEvent, to target: PostTarget) throws
}

public enum PostError: Error, CustomStringConvertible, Equatable, Sendable {
    case createFailed(String)
    case noPostAccess

    public var description: String {
        switch self {
        case .createFailed(let k): return "could not create \(k) event"
        case .noPostAccess: return "no permission to post events (Accessibility)"
        }
    }
}

/// Records planned events instead of posting to macOS (used by dry-run and tests).
public final class RecordingPoster: EventPoster, @unchecked Sendable {
    private let lock = NSLock()
    private var _log: [(OSEvent, PostTarget)] = []

    public init() {}

    public var log: [(OSEvent, PostTarget)] {
        lock.lock()
        defer { lock.unlock() }
        return _log
    }

    public func post(_ e: OSEvent, to target: PostTarget) throws {
        lock.lock()
        _log.append((e, target))
        lock.unlock()
    }

    public func clear() {
        lock.lock()
        _log.removeAll()
        lock.unlock()
    }
}

/// Builds CGEvents tagged with `Ctrl.eventTag` and posts them to HID or a specific PID.
public final class CGEventPoster: EventPoster, @unchecked Sendable {
    private let lock = NSLock()
    private let source: CGEventSource?
    private var lastPoint: [PostTarget: CGPoint] = [:]
    private var downStrokes: [String: KeyStroke] = [:]

    public init() {
        source = CGEventSource(stateID: .privateState)
        source?.userData = Ctrl.eventTag
        source?.localEventsSuppressionInterval = 0
    }

    public static var canPost: Bool { CGPreflightPostEventAccess() }

    /// `kCGMouseEventWindowUnderMousePointer(ThatCanHandleThisEvent)` needed for `postToPid`.
    static let windowUnderPointer = CGEventField(rawValue: 91)!
    static let windowThatCanHandle = CGEventField(rawValue: 92)!

    public static func windowID(pid: pid_t, at p: CGPoint) -> CGWindowID? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var fallback: CGWindowID?
        for w in info {
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let id = w[kCGWindowNumber as String] as? CGWindowID,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if r.contains(p) { return id }
            if fallback == nil { fallback = id }
        }
        return fallback
    }

    private func tag(_ ev: CGEvent, flags: UInt64) {
        ev.setIntegerValueField(.eventSourceUserData, value: Ctrl.eventTag)
        ev.flags = CGEventFlags(rawValue: flags)
    }

    private func deliver(_ ev: CGEvent, _ target: PostTarget) {
        switch target {
        case .system: ev.post(tap: .cghidEventTap)
        case .process(let pid): ev.postToPid(pid)
        }
    }

    private func mouseTypes(_ b: MouseButton) -> (down: CGEventType, up: CGEventType, drag: CGEventType, cg: CGMouseButton) {
        switch b {
        case .left: return (.leftMouseDown, .leftMouseUp, .leftMouseDragged, .left)
        case .right: return (.rightMouseDown, .rightMouseUp, .rightMouseDragged, .right)
        case .middle: return (.otherMouseDown, .otherMouseUp, .otherMouseDragged, .center)
        }
    }

    private func currentPoint(_ target: PostTarget) -> CGPoint {
        if let p = lastPoint[target] { return p }
        return CGEvent(source: nil)?.location ?? .zero
    }

    public func post(_ e: OSEvent, to target: PostTarget) throws {
        lock.lock()
        defer { lock.unlock() }

        let point = (e.x != nil && e.y != nil) ? CGPoint(x: e.x!, y: e.y!) : currentPoint(target)
        switch e.kind {
        case .sleep:
            if e.ms > 0 { usleep(useconds_t(e.ms) * 1000) }

        case .mouseMove, .mouseDown, .mouseUp, .mouseDrag:
            let t = mouseTypes(e.button)
            let type: CGEventType
            switch e.kind {
            case .mouseMove: type = .mouseMoved
            case .mouseDown: type = t.down
            case .mouseUp: type = t.up
            default: type = t.drag
            }
            guard let ev = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: t.cg) else {
                throw PostError.createFailed(e.kind.rawValue)
            }
            if e.kind == .mouseDown || e.kind == .mouseUp {
                ev.setIntegerValueField(.mouseEventClickState, value: Int64(e.clickState))
            }
            if case .process(let pid) = target, let wid = Self.windowID(pid: pid, at: point) {
                ev.setIntegerValueField(Self.windowUnderPointer, value: Int64(wid))
                ev.setIntegerValueField(Self.windowThatCanHandle, value: Int64(wid))
            }
            tag(ev, flags: e.flags)
            deliver(ev, target)
            lastPoint[target] = point

        case .keyDown, .keyUp:
            guard let key = e.key,
                  let stroke = downStrokes[key] ?? KeyboardLayout.shared.resolveStroke(key),
                  let ev = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(stroke.code), keyDown: e.kind == .keyDown) else {
                throw PostError.createFailed(e.kind.rawValue)
            }
            tag(ev, flags: e.flags | stroke.flags)
            deliver(ev, target)
            downStrokes[key] = e.kind == .keyDown ? stroke : nil

        case .unicode:
            let units = Array((e.text ?? "").utf16)
            for down in [true, false] {
                guard let ev = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else {
                    throw PostError.createFailed("unicode")
                }
                units.withUnsafeBufferPointer {
                    ev.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress)
                }
                tag(ev, flags: e.flags)
                deliver(ev, target)
            }

        case .scroll:
            guard let ev = CGEvent(
                scrollWheelEvent2Source: source,
                units: .line,
                wheelCount: 2,
                wheel1: Int32(e.dy),
                wheel2: Int32(e.dx),
                wheel3: 0
            ) else {
                throw PostError.createFailed("scroll")
            }
            ev.location = point
            tag(ev, flags: e.flags)
            deliver(ev, target)
        }
    }
}
