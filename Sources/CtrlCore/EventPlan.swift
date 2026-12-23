import Foundation

/// One planned OS input event. Pure value so dry-run, tests, and live CGEvent posting share one plan.
public struct OSEvent: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case mouseMove = "mouse_move"
        case mouseDown = "mouse_down"
        case mouseUp = "mouse_up"
        case mouseDrag = "mouse_drag"
        case keyDown = "key_down"
        case keyUp = "key_up"
        case scroll
        case unicode
        case sleep
    }

    public var kind: Kind
    public var x: Double?
    public var y: Double?
    public var button: MouseButton
    public var clickState: Int
    public var keyCode: UInt16?
    public var key: String?
    public var flags: UInt64
    public var text: String?
    public var dx: Int
    public var dy: Int
    public var ms: Int

    public init(
        _ kind: Kind,
        x: Double? = nil,
        y: Double? = nil,
        button: MouseButton = .left,
        clickState: Int = 1,
        key: String? = nil,
        flags: UInt64 = 0,
        text: String? = nil,
        dx: Int = 0,
        dy: Int = 0,
        ms: Int = 0
    ) {
        self.kind = kind
        self.x = x
        self.y = y
        self.button = button
        self.clickState = clickState
        self.key = key
        self.keyCode = key.flatMap { Keys.codes[$0] }
        self.flags = flags
        self.text = text
        self.dx = dx
        self.dy = dy
        self.ms = ms
    }

    public var describe: String {
        let fl = flags != 0 ? " flags=0x\(String(flags, radix: 16))" : ""
        switch kind {
        case .mouseMove, .mouseDown, .mouseUp, .mouseDrag:
            let at = (x != nil && y != nil) ? String(format: "%.1f,%.1f", x!, y!) : "cursor"
            let btn = kind == .mouseMove ? "" : " \(button.rawValue)"
            let n = (kind == .mouseDown || kind == .mouseUp) && clickState > 1 ? " n=\(clickState)" : ""
            return "\(kind.rawValue)(\(at))\(btn)\(n)\(fl)"
        case .keyDown, .keyUp:
            return "\(kind.rawValue)(\(key ?? "?")=0x\(String(format: "%02x", keyCode ?? 0)))\(fl)"
        case .scroll:
            return String(format: "scroll(%.1f,%.1f dx=%d dy=%d)", x ?? 0, y ?? 0, dx, dy)
        case .unicode:
            let t = text ?? ""
            return "unicode(\"\(t.prefix(40))\(t.count > 40 ? "..." : "")\")"
        case .sleep:
            return "sleep(\(ms)ms)"
        }
    }
}

/// Keys and mouse button currently held by the executor, in press order.
public struct HeldState: Equatable, Sendable {
    public var keys: [String] = []
    public var button: MouseButton?

    public init() {}

    public var modifiers: [String] { keys.filter(Keys.isModifier) }
    public var flags: UInt64 { Keys.flags(for: modifiers) }
    public var isEmpty: Bool { keys.isEmpty && button == nil }
    public var names: [String] { keys + (button.map { ["mouse_\($0.rawValue)"] } ?? []) }
}

/// Direct, typed OS-event planner (no line-DSL).
public enum EventPlanner {
    public static let scrollPxPerLine = 40
    /// `CGEventKeyboardSetUnicodeString` takes at most 20 UTF-16 code units per call.
    public static let typeChunkUTF16 = 20

    public static func clickGlobal(
        x gx: Double,
        y gy: Double,
        button: MouseButton = .left,
        count: Int = 1,
        held: HeldState = HeldState()
    ) -> [OSEvent] {
        let f = held.flags
        let clicks = max(1, count)
        var evs = [OSEvent(.mouseMove, x: gx, y: gy, flags: f)]
        for n in 1...clicks {
            evs.append(OSEvent(.mouseDown, x: gx, y: gy, button: button, clickState: n, flags: f))
            evs.append(OSEvent(.mouseUp, x: gx, y: gy, button: button, clickState: n, flags: f))
        }
        return evs
    }

    public static func dragGlobal(
        from a: (x: Double, y: Double),
        to b: (x: Double, y: Double),
        steps: Int = 8,
        held: HeldState = HeldState()
    ) -> [OSEvent] {
        let f = held.flags
        var evs = [
            OSEvent(.mouseMove, x: a.x, y: a.y, flags: f),
            OSEvent(.mouseDown, x: a.x, y: a.y, flags: f),
            OSEvent(.sleep, ms: 50),
        ]
        let n = max(1, steps)
        for i in 1...n {
            let t = Double(i) / Double(n)
            evs.append(OSEvent(.mouseDrag, x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t, flags: f))
            evs.append(OSEvent(.sleep, ms: 12))
        }
        evs.append(OSEvent(.mouseUp, x: b.x, y: b.y, flags: f))
        return evs
    }

    public static func scrollGlobal(
        x gx: Double,
        y gy: Double,
        dxPx: Int,
        dyPx: Int,
        held: HeldState = HeldState()
    ) -> [OSEvent] {
        let f = held.flags
        func lines(_ d: Int) -> Int {
            guard d != 0 else { return 0 }
            let l = -Int((Double(d) / Double(scrollPxPerLine)).rounded())
            return l != 0 ? l : (d > 0 ? -1 : 1)
        }
        return [
            OSEvent(.mouseMove, x: gx, y: gy, flags: f),
            OSEvent(.scroll, x: gx, y: gy, flags: f, dx: lines(dxPx), dy: lines(dyPx)),
        ]
    }

    public static func typeUnicode(_ text: String, held: HeldState = HeldState()) -> [OSEvent] {
        let f = held.flags
        var evs: [OSEvent] = []
        var chunk = ""
        var units = 0

        func flushChunk() {
            guard !chunk.isEmpty else { return }
            evs.append(OSEvent(.unicode, flags: f, text: chunk))
            chunk = ""
            units = 0
        }

        // Never embed CR/LF inside a CGEventKeyboardSetUnicodeString chunk: macOS/Chromium drops
        // the entire 20-char event when it contains a newline! Emit explicit Return presses instead.
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        for ch in normalized {
            if ch == "\n" {
                flushChunk()
                evs.append(OSEvent(.keyDown, key: "return", flags: f))
                evs.append(OSEvent(.keyUp, key: "return", flags: f))
                continue
            }
            let u = ch.utf16.count
            if units + u > typeChunkUTF16 {
                flushChunk()
            }
            chunk.append(ch)
            units += u
        }
        flushChunk()
        return evs
    }

    public static func pressKeys(_ keys: [String], held: HeldState = HeldState()) -> [OSEvent] {
        let f = held.flags
        let mods = keys.filter(Keys.isModifier)
        let mains = keys.filter { !Keys.isModifier($0) }
        let all = f | Keys.flags(for: mods)
        var evs: [OSEvent] = []
        var acc = f
        for m in mods {
            acc |= Keys.flags(for: [m])
            evs.append(OSEvent(.keyDown, key: m, flags: acc))
        }
        if !mods.isEmpty && !mains.isEmpty {
            // Brief modifier settle so Electron/WebKit/Notes observe modifier flags before navigation keys arrive.
            evs.append(OSEvent(.sleep, ms: 8))
        }
        for k in mains {
            let keyFlags = all | Keys.implicitNavigationFlags(for: k)
            evs.append(OSEvent(.keyDown, key: k, flags: keyFlags))
            evs.append(OSEvent(.keyUp, key: k, flags: keyFlags))
        }
        for m in mods.reversed() {
            acc &= ~Keys.flags(for: [m]) | f
            evs.append(OSEvent(.keyUp, key: m, flags: acc))
        }
        return evs
    }

    /// Release everything held: mouse button first (at `at` if known), then keys in reverse order.
    public static func releaseAll(_ held: inout HeldState, at: (x: Double, y: Double)? = nil) -> [OSEvent] {
        var evs: [OSEvent] = []
        if let b = held.button {
            if let p = at {
                evs.append(OSEvent(.mouseDrag, x: p.x, y: p.y, button: b, flags: held.flags))
                evs.append(OSEvent(.mouseUp, x: p.x, y: p.y, button: b, flags: held.flags))
            } else {
                evs.append(OSEvent(.mouseUp, button: b))
            }
            held.button = nil
        }
        while let k = held.keys.popLast() {
            evs.append(OSEvent(.keyUp, key: k, flags: held.flags))
        }
        return evs
    }
}
