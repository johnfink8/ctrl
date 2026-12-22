import Carbon
import CtrlCore
import Foundation

public struct KeyStroke: Equatable, Sendable {
    public let code: UInt16
    public let flags: UInt64

    public init(code: UInt16, flags: UInt64 = 0) {
        self.code = code
        self.flags = flags
    }
}

/// Maps characters to virtual key codes and required modifier flags for the user's active
/// keyboard layout. Populates and refreshes via Carbon TIS exclusively on the main thread
/// and serves cached reads lock-safely from any thread.
public final class KeyboardLayout: @unchecked Sendable {
    public static let shared = KeyboardLayout()

    private var cache: [String: KeyStroke] = [:]
    private var layoutID = ""
    private var warmed = false
    private let lock = NSLock()
    private var observer: NSObjectProtocol?

    private init() {
        let noteName = Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
        observer = DistributedNotificationCenter.default().addObserver(
            forName: noteName,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshOnMain()
        }
        if Thread.isMainThread {
            refreshOnMain()
        } else {
            DispatchQueue.main.async { [weak self] in self?.refreshOnMain() }
        }
    }

    deinit {
        if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
    }

    public func warmUp() {
        if Thread.isMainThread {
            refreshOnMain()
        } else {
            DispatchQueue.main.sync { self.refreshOnMain() }
        }
    }

    public func stroke(for char: String) -> KeyStroke? {
        if Thread.isMainThread {
            refreshOnMain()
        } else {
            lock.lock()
            let needsWarm = !warmed
            lock.unlock()
            if needsWarm { DispatchQueue.main.sync { self.refreshOnMain() } }
        }
        lock.lock()
        defer { lock.unlock() }
        return cache[char.lowercased()]
    }

    public func keyCode(for char: String) -> UInt16? {
        stroke(for: char)?.code
    }

    public func resolveStroke(_ key: String) -> KeyStroke? {
        if key.count == 1 { return stroke(for: key) }
        return Keys.codes[key].map { KeyStroke(code: $0) }
    }

    public func resolve(_ key: String) -> UInt16? {
        resolveStroke(key)?.code
    }

    private func refreshOnMain() {
        dispatchPrecondition(condition: .onQueue(.main))
        let kbdType = UInt32(LMGetKbdType())
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else {
            lock.lock()
            cache.removeAll()
            layoutID = ""
            warmed = true
            lock.unlock()
            return
        }
        let id = (TISGetInputSourceProperty(source, kTISPropertyInputSourceID)).map {
            Unmanaged<CFString>.fromOpaque($0).takeUnretainedValue() as String
        } ?? ""

        lock.lock()
        let unchanged = warmed && id == layoutID && !cache.isEmpty
        lock.unlock()
        if unchanged { return }

        var next = Self.table(for: source, kbdType: kbdType)
        if let ascii = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue() {
            for (k, v) in Self.table(for: ascii, kbdType: kbdType) where next[k] == nil {
                next[k] = v
            }
        }

        lock.lock()
        layoutID = id
        cache = next
        warmed = true
        lock.unlock()
    }

    static func buildTable(probe: (UInt16, UInt32) -> String?) -> [String: KeyStroke] {
        let shiftMod = UInt32((shiftKey >> 8) & 0xff)
        let optionMod = UInt32((optionKey >> 8) & 0xff)
        let shiftFlag = Keys.modifierFlags["shift"] ?? 0
        let optionFlag = Keys.modifierFlags["option"] ?? 0
        let layers: [(ucMod: UInt32, cgFlags: UInt64)] = [
            (0, 0),
            (shiftMod, shiftFlag),
            (optionMod, optionFlag),
            (shiftMod | optionMod, shiftFlag | optionFlag),
        ]
        let mainCodes: [UInt16] = Array(0...50) + [93, 94]
        let auxCodes: [UInt16] = Array(65..<128)
        var out: [String: KeyStroke] = [:]
        for codes in [mainCodes, auxCodes] {
            for layer in layers {
                for code in codes {
                    guard let s = probe(code, layer.ucMod)?.lowercased(),
                          s.count == 1,
                          let u = s.unicodeScalars.first, u.value >= 0x20,
                          out[s] == nil else { continue }
                    out[s] = KeyStroke(code: code, flags: layer.cgFlags)
                }
            }
        }
        return out
    }

    static func table(for source: TISInputSource, kbdType: UInt32) -> [String: KeyStroke] {
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return [:] }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> [String: KeyStroke] in
            guard let layout = buf.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return [:] }
            return buildTable { code, ucMod in
                var dead: UInt32 = 0
                var chars = [UniChar](repeating: 0, count: 4)
                var len = 0
                let err = UCKeyTranslate(
                    layout, code, UInt16(kUCKeyActionDown), ucMod, kbdType,
                    OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, chars.count, &len, &chars
                )
                guard err == noErr, len == 1 else { return nil }
                return String(utf16CodeUnits: chars, count: len)
            }
        }
    }
}
