import AppKit
import CtrlCore

/// What macOS tells any app about the keyboard and mouse, without a permission: what is down right now, and how many
/// presses there were. It never says which keys were pressed, and the count is up to half a second late.
struct KeyboardReader: Sendable {
    var flags: @Sendable () -> UInt64
    var isKeyDown: @Sendable (UInt16) -> Bool
    var isMouseButtonDown: @Sendable () -> Bool
    var presses: @Sendable () -> UInt32

    /// Both of macOS's records, because a remapper's key can appear in only one of them.
    private static let records: [CGEventSourceStateID] = [.hidSystemState, .combinedSessionState]
    private static let pressTypes: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]

    static let system = KeyboardReader(
        flags: { records.reduce(0) { $0 | CGEventSource.flagsState($1).rawValue } },
        isKeyDown: { key in records.contains { CGEventSource.keyState($0, key: key) } },
        isMouseButtonDown: { NSEvent.pressedMouseButtons != 0 },
        presses: {
            records.reduce(0) { total, record in
                pressTypes.reduce(total) { $0 &+ CGEventSource.counterForEventType(record, eventType: $1) }
            }
        }
    )

    private static let control: UInt64 = 0x0004_0000
    private static let option: UInt64 = 0x0008_0000
    private static let fn: UInt64 = 0x0080_0000
    /// Shift, Control, Option, Command and Fn. Caps Lock stays on, so it says nothing about what is held.
    private static let modifiers: UInt64 = 0x0002_0000 | control | option | 0x0010_0000 | fn

    /// Whether the key held to talk is down, and whether another modifier is.
    func modifierState(for trigger: PushToTalkTrigger) -> (isDown: Bool, otherIsDown: Bool) {
        let down = flags() & Self.modifiers
        func side(_ key: String, notWith other: String, flag: UInt64) -> (Bool, Bool) {
            guard down & flag != 0, isKeyDown(Keys.codes[key]!) else { return (false, false) }
            return (true, down & ~flag != 0 || isKeyDown(Keys.codes[other]!))
        }
        switch trigger {
        case .controlKey: return (down & Self.control != 0, down & ~Self.control != 0)
        case .leftControl: return side("control", notWith: "rightcontrol", flag: Self.control)
        case .rightControl: return side("rightcontrol", notWith: "control", flag: Self.control)
        case .rightOption: return side("rightoption", notWith: "option", flag: Self.option)
        case .fnKey: return (down & Self.fn != 0, down & ~Self.fn != 0)
        case .customCombo: return (false, false)
        }
    }
}
