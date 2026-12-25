import Carbon.HIToolbox
import CtrlCore

/// Global shortcuts registered with macOS, which reports each one to ctrl alone and keeps it from the app in front.
/// Needs no permission.
@MainActor
final class HotKeys {
    enum Name: UInt32 {
        case commandBar = 1
        case talk
    }

    var onPress: (Name) -> Void = { _ in }
    var onRelease: (Name) -> Void = { _ in }

    private static let signature: OSType = 0x6374_726C // "ctrl"
    private var registered: [Name: (combo: String, ref: EventHotKeyRef)] = [:]
    private var handler: EventHandlerRef?

    /// Registers `combo` in place of what `name` stood for. Returns why that failed, or nil.
    func set(_ name: Name, to combo: String?) -> String? {
        if let combo, registered[name]?.combo == combo { return nil }
        if let old = registered.removeValue(forKey: name) { UnregisterEventHotKey(old.ref) }
        guard let combo else { return nil }
        guard let shortcut = Self.parse(combo) else {
            return "\(combo) cannot be a shortcut. Use Control, Option, Shift or Command with one other key."
        }
        if let problem = installHandler() { return problem }
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: Self.signature, id: name.rawValue)
        let status = RegisterEventHotKey(shortcut.key, shortcut.modifiers, id, GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            return status == OSStatus(eventHotKeyExistsErr)
                ? "\(combo) is already used by another app." : "macOS refused the shortcut \(combo) (error \(status))."
        }
        registered[name] = (combo, ref)
        return nil
    }

    func removeAll() {
        for (_, ref) in registered.values { UnregisterEventHotKey(ref) }
        registered = [:]
        if let handler { RemoveEventHandler(handler) }
        handler = nil
    }

    static func parse(_ combo: String) -> (key: UInt32, modifiers: UInt32)? {
        guard let keys = Keys.parseCombo(combo) else { return nil }
        let carbon = ["cmd": cmdKey, "shift": shiftKey, "option": optionKey, "control": controlKey]
        let modifiers = keys.filter(Keys.isModifier).map { carbon[$0] }
        let others = keys.filter { !Keys.isModifier($0) }
        guard !modifiers.isEmpty, !modifiers.contains(nil), others.count == 1, let key = Keys.codes[others[0]] else { return nil }
        return (UInt32(key), UInt32(modifiers.compactMap { $0 }.reduce(0, |)))
    }

    private func installHandler() -> String? {
        guard handler == nil else { return nil }
        let kinds = [kEventHotKeyPressed, kEventHotKeyReleased].map {
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32($0))
        }
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let status = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                MemoryLayout<EventHotKeyID>.size, nil, &id
            )
            guard status == noErr, id.signature == HotKeys.signature, let name = Name(rawValue: id.id) else {
                return OSStatus(eventNotHandledErr)
            }
            let isPress = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            let me = Unmanaged<HotKeys>.fromOpaque(context).takeUnretainedValue()
            // Carbon delivers these on the main thread.
            MainActor.assumeIsolated { isPress ? me.onPress(name) : me.onRelease(name) }
            return noErr
        }, kinds.count, kinds, Unmanaged.passUnretained(self).toOpaque(), &handler)
        return status == noErr ? nil : "macOS does not report shortcuts to ctrl (error \(status))."
    }
}
