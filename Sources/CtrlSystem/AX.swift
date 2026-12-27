import AppKit
import ApplicationServices
import CtrlCore

/// Thin, fail-soft wrapper over macOS `AXUIElement`.
public struct AXNode: CustomStringConvertible, @unchecked Sendable {
    public let element: AXUIElement
    public let timeoutSeconds: Float?

    public init(_ element: AXUIElement, timeout: Float? = nil) {
        self.element = element
        self.timeoutSeconds = timeout
        if let timeout {
            AXUIElementSetMessagingTimeout(element, timeout)
        }
    }

    public static func application(pid: pid_t, timeout: Float = 0.1) -> AXNode {
        AXNode(AXUIElementCreateApplication(pid), timeout: timeout)
    }

    public static var systemWide: AXNode {
        AXNode(AXUIElementCreateSystemWide())
    }

    public func setMessagingTimeout(_ seconds: Float) {
        AXUIElementSetMessagingTimeout(element, seconds)
    }

    public func attr(_ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        return err == .success ? value : nil
    }

    /// Several attributes in one round trip to the app. Those it does not have are nil.
    func attrs(_ names: [String]) -> [CFTypeRef?] {
        var values: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &values) == .success,
              let found = values as? [CFTypeRef], found.count == names.count
        else { return names.map { _ in nil } }
        return found.map { value in
            guard CFGetTypeID(value) == AXValueGetTypeID() else { return value }
            // How a missing attribute is reported.
            return AXValueGetType(value as! AXValue) == .axError ? nil : value
        }
    }

    public func string(_ name: String) -> String? {
        guard let v = attr(name) else { return nil }
        if let s = v as? String { return s }
        if let u = v as? URL { return u.absoluteString }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    public var role: String { string(kAXRoleAttribute) ?? "" }
    public var subrole: String { string(kAXSubroleAttribute) ?? "" }
    public var roleDescription: String { string(kAXRoleDescriptionAttribute) ?? "" }
    public var title: String { string(kAXTitleAttribute) ?? "" }
    public var identifier: String { string(kAXIdentifierAttribute) ?? "" }
    public var domIdentifier: String { string("AXDOMIdentifier") ?? "" }
    public var label: String { string(kAXDescriptionAttribute) ?? "" }
    public var value: String? { string(kAXValueAttribute) }
    public var enabled: Bool { (attr(kAXEnabledAttribute) as? Bool) ?? true }
    public var selectedText: String? { string(kAXSelectedTextAttribute) }
    public var numberOfCharacters: Int? { (attr(kAXNumberOfCharactersAttribute) as? NSNumber)?.intValue }

    /// Current UTF-16 selection/cursor range (`kAXSelectedTextRangeAttribute`), if exposed by the element.
    public var selectedTextRange: CFRange? {
        guard let raw = attr(kAXSelectedTextRangeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        var range = CFRange(location: 0, length: 0)
        guard AXValueGetValue(raw as! AXValue, .cfRange, &range) else { return nil }
        return range
    }

    @discardableResult
    public func setSelectedTextRange(_ range: CFRange) -> Bool {
        var r = range
        guard let axVal = AXValueCreate(.cfRange, &r) else { return false }
        return set(kAXSelectedTextRangeAttribute, axVal)
    }

    @discardableResult
    public func setSelectedText(_ text: String) -> Bool {
        set(kAXSelectedTextAttribute, text as CFString)
    }

    public var rows: [AXNode] {
        guard let arr = attr(kAXRowsAttribute) as? [AXUIElement] else { return [] }
        return arr.map { AXNode($0, timeout: timeoutSeconds) }
    }

    /// Detects Chromium/Electron `<div contenteditable="true" role="textbox">` inputs that
    /// sometimes report `AXGroup` with `AXEditable` / editable `AXRoleDescription` / settable value.
    public var isEditableWebControl: Bool {
        if Self.textRoles.contains(role) { return true }
        guard role == "AXGroup" || role == "AXScrollArea" || role == "AXGenericElement" else { return false }
        if subrole == "AXContentEditable" || subrole == "AXTextInput" { return true }
        if (attr("AXEditable") as? Bool) == true { return true }
        let rd = roleDescription.lowercased()
        if rd.contains("text entry") || rd.contains("text area") || rd.contains("text field") || rd.contains("textbox") {
            return true
        }
        return false
    }

    /// React/Electron buttons (`<button><span>Send</span></button>`) frequently leave `AXTitle` and
    /// `AXDescription` empty on the `AXButton` while placing the visible text in child `AXStaticText`.
    public func synthesizedChildLabel(maxDepth: Int = 2, maxChildren: Int = 8) -> String {
        var parts: [String] = []
        var stack: [(AXNode, Int)] = children.prefix(maxChildren).reversed().map { ($0, 1) }
        var visited = 0
        while let (node, depth) = stack.popLast(), visited < 20 {
            visited += 1
            let candidate = [node.title, node.label, node.role == "AXStaticText" ? (node.value ?? "") : ""]
                .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if let c = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty {
                parts.append(c)
                if parts.joined(separator: " ").count >= 60 { break }
            } else if depth < maxDepth {
                stack.append(contentsOf: node.children.prefix(maxChildren).reversed().map { ($0, depth + 1) })
            }
        }
        return String(parts.joined(separator: " ").prefix(80))
    }

    /// Enables Chromium/Electron/WebKit manual Accessibility tree materialization on an application element.
    /// Returns `true` if either attribute succeeded.
    @discardableResult
    public func enableElectronAccessibility() -> Bool {
        let manual = AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success
        let enhanced = AXUIElementSetAttributeValue(element, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue) == .success
        return manual || enhanced
    }

    public var pid: pid_t {
        var p: pid_t = 0
        AXUIElementGetPid(element, &p)
        return p
    }

    public var children: [AXNode] {
        if let arr = attr(kAXChildrenAttribute) as? [AXUIElement], !arr.isEmpty {
            return arr.map { AXNode($0, timeout: timeoutSeconds) }
        }
        if let arr = attr("AXChildrenInNavigationOrder") as? [AXUIElement], !arr.isEmpty {
            return arr.map { AXNode($0, timeout: timeoutSeconds) }
        }
        if let arr = attr(kAXContentsAttribute) as? [AXUIElement], !arr.isEmpty {
            return arr.map { AXNode($0, timeout: timeoutSeconds) }
        }
        return []
    }

    public var parent: AXNode? {
        guard let v = attr(kAXParentAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return AXNode(v as! AXUIElement, timeout: timeoutSeconds)
    }

    public var focused: AXNode? {
        guard let v = attr(kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return AXNode(v as! AXUIElement, timeout: timeoutSeconds)
    }

    public var windows: [AXNode] {
        guard let arr = attr(kAXWindowsAttribute) as? [AXUIElement] else { return [] }
        return arr.map { AXNode($0, timeout: timeoutSeconds) }
    }

    public func node(_ name: String) -> AXNode? {
        guard let v = attr(name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return AXNode(v as! AXUIElement, timeout: timeoutSeconds)
    }

    /// Every reachable window (handles apps whose `AXWindows` is empty across Spaces).
    public var allWindows: [AXNode] {
        var out = windows
        let extra = [
            node(kAXMainWindowAttribute),
            node(kAXFocusedWindowAttribute),
            focused?.node(kAXWindowAttribute),
            focused.flatMap { $0.role == "AXWindow" ? $0 : nil },
        ]
        for case let w? in extra where !out.contains(where: { CFEqual($0.element, w.element) }) {
            out.append(w)
        }
        for c in children where c.role == "AXWindow" && !out.contains(where: { CFEqual($0.element, c.element) }) {
            out.append(c)
        }
        return out
    }

    /// Frame in Quartz global points (top-left origin).
    public var frame: CGRect? {
        guard let p = attr(kAXPositionAttribute), let s = attr(kAXSizeAttribute) else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        AXValueGetValue(p as! AXValue, .cgPoint, &point)
        AXValueGetValue(s as! AXValue, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }

    public var actions: [String] {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success, let arr = names as? [String] else { return [] }
        return arr
    }

    public func isSettable(_ name: String) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, name as CFString, &settable) == .success && settable.boolValue
    }

    @discardableResult
    public func perform(_ action: String) -> Bool {
        AXUIElementPerformAction(element, action as CFString) == .success
    }

    /// Performs an AX action and returns the exact `AXError` so callers can distinguish
    /// `.actionUnsupported` from `.cannotComplete` (which macOS often returns after a press
    /// legitimately opened a modal sheet/dialog).
    public func performWithError(_ action: String) -> AXError {
        AXUIElementPerformAction(element, action as CFString)
    }

    @discardableResult
    public func set(_ name: String, _ value: CFTypeRef) -> Bool {
        AXUIElementSetAttributeValue(element, name as CFString, value) == .success
    }

    public func element(at point: CGPoint) -> AXNode? {
        var out: AXUIElement?
        guard AXUIElementCopyElementAtPosition(element, Float(point.x), Float(point.y), &out) == .success,
              let e = out else { return nil }
        return AXNode(e, timeout: timeoutSeconds)
    }

    public func elementOrDeepest(at p: CGPoint) -> AXNode? {
        let hit = element(at: p).flatMap { h -> AXNode? in
            guard h.role != "AXApplication" else { return h }
            return (h.frame?.contains(p) ?? false) ? h : nil
        }
        let containers: Set<String> = ["AXApplication", "AXWindow", "AXGroup", "AXScrollArea", "AXSplitGroup", "AXLayoutArea"]
        if let h = hit, !containers.contains(h.role) { return h }
        var best: (AXNode, CGFloat)?
        let roots = hit.map { $0.role == "AXApplication" ? allWindows : [$0] } ?? allWindows
        var stack = roots.filter { $0.frame?.contains(p) ?? false }
        var seen = 0
        while let n = stack.popLast(), seen < 3000 {
            seen += 1
            guard let f = n.frame, f.contains(p) else { continue }
            let area = f.width * f.height
            if best == nil || area <= best!.1 { best = (n, area) }
            stack.append(contentsOf: n.children)
        }
        return best?.0
    }

    public static let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]
    public static let pressRoles: Set<String> = [
        "AXButton", "AXCheckBox", "AXRadioButton", "AXMenuItem", "AXMenuButton", "AXPopUpButton",
        "AXLink", "AXDisclosureTriangle", "AXMenuBarItem", "AXTab",
    ]

    public var isText: Bool { Self.textRoles.contains(role) }
    public var isPressable: Bool { Self.pressRoles.contains(role) || (actions.contains(kAXPressAction) && role != "AXWindow") }
    public var isSecure: Bool { ElementContext.isSecure(role: role, subrole: subrole) }

    public var summary: [String: String] {
        var d = ["role": role]
        if !title.isEmpty { d["title"] = title }
        if !identifier.isEmpty { d["id"] = identifier }
        if !label.isEmpty { d["label"] = label }
        if !isSecure, let v = value, !v.isEmpty { d["value"] = String(v.prefix(200)) }
        return d
    }

    public var description: String {
        let name = [title, label, identifier].first(where: { !$0.isEmpty }) ?? ""
        return "\(role)\(name.isEmpty ? "" : " '\(name)'")\(value.map { " value='\($0.prefix(60))'" } ?? "")"
    }
}

extension AXNode: ContextNode {}

public enum AXPermission {
    public static var trusted: Bool { AXIsProcessTrusted() }

    public static func check(prompt: Bool) -> Bool {
        let key = "AXTrustedCheckOptionPrompt"
        return AXIsProcessTrustedWithOptions([key: prompt] as CFDictionary)
    }
}

/// Finding running apps and on-screen windows.
public enum Apps {
    public static func find(_ nameOrBundle: String) -> NSRunningApplication? {
        let q = nameOrBundle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return nil }
        let apps = NSWorkspace.shared.runningApplications
        return apps.first { $0.bundleIdentifier?.lowercased() == q }
            ?? apps.first { $0.localizedName?.lowercased() == q }
            ?? apps.first { $0.executableURL?.lastPathComponent.lowercased() == q }
            ?? apps.first {
                // Match final/distinct bundle-ID segment (e.g. "codex" -> "com.openai.codex", "vscode" -> "com.microsoft.vscode")
                guard let bid = $0.bundleIdentifier?.lowercased() else { return false }
                let segs = bid.split(separator: ".").map(String.init)
                return segs.last == q || segs.dropFirst(2).contains(q)
            }
    }

    public static var frontmost: NSRunningApplication? {
        NSWorkspace.shared.frontmostApplication
    }

    /// On-screen normal windows (layer 0) for a given PID in front-to-back order, in Quartz global points.
    public static func windowBounds(pid: pid_t) -> [(x: Double, y: Double, w: Double, h: Double)] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        return info.compactMap { w in
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { return nil }
            return (Double(b["X"] ?? 0), Double(b["Y"] ?? 0), Double(b["Width"] ?? 0), Double(b["Height"] ?? 0))
        }
    }

    /// The window in use in an app, and the menus and pop-ups open over it.
    public struct WindowInUse: Sendable {
        public var number: CGWindowID
        public var frame: CGRect
        public var popUps: [(number: CGWindowID, frame: CGRect)]

        public var numbers: Set<CGWindowID> { Set(popUps.map(\.number) + [number]) }
        public var area: CGRect { popUps.reduce(frame) { $0.union($1.frame) } }
    }

    /// The window with the focus. The first one in the window list won't do: Safari's suggestions under a field, for one, are a normal
    /// window as far as macOS is concerned.
    public static func windowInUse(pid: pid_t) -> WindowInUse? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let theirs = info.compactMap { w -> (number: CGWindowID, window: AppWindow)? in
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (w[kCGWindowAlpha as String] as? Double) != 0,
                  let number = w[kCGWindowNumber as String] as? CGWindowID,
                  let bounds = w[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return (number, AppWindow(
                frame: frame, layer: w[kCGWindowLayer as String] as? Int ?? 0, title: w[kCGWindowName as String] as? String ?? ""
            ))
        }
        var focus: CGRect?
        if AXPermission.trusted {
            let app = AXNode.application(pid: pid, timeout: 0.04)
            focus = (app.node(kAXFocusedWindowAttribute) ?? app.node(kAXMainWindowAttribute))?.frame
        }
        guard let found = CaptureGeometry.windowInUse(theirs.map(\.window), focus: focus) else { return nil }
        return WindowInUse(
            number: theirs[found.window].number, frame: theirs[found.window].window.frame,
            popUps: found.popUps.map { (theirs[$0].number, theirs[$0].window.frame) }
        )
    }

    /// Bounds and `CGWindowNumber` of the frontmost real normal window for a given PID.
    public static func activeWindowMeta(pid: pid_t) -> (bounds: CGRect, windowNumber: Int)? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var firstAny: (bounds: CGRect, windowNumber: Int)? = nil
        for w in info {
            guard (w[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (w[kCGWindowLayer as String] as? Int) == 0,
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            let rect = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            let num = (w[kCGWindowNumber as String] as? NSNumber)?.intValue ?? 0
            if rect.width >= 64 && rect.height >= 64 { return (rect, num) }
            if firstAny == nil { firstAny = (rect, num) }
        }
        return firstAny
    }

    /// Lightweight, bounded snapshot of visible scrollbar values in the app's active window so
    /// programmatic or user-driven scrolling deterministically invalidates stale pointer coordinates.
    public static func scrollSignature(pid: pid_t, maxScrollBars: Int = 4, maxNodes: Int = 80) -> String? {
        guard AXPermission.trusted else { return nil }
        let root = AXNode.application(pid: pid, timeout: 0.04)
        guard let win = root.node(kAXFocusedWindowAttribute) ?? root.node(kAXMainWindowAttribute) ?? root.windows.first else { return nil }
        var queue: [AXNode] = [win]
        var idx = 0
        var values: [String] = []
        while idx < queue.count && idx < maxNodes && values.count < maxScrollBars {
            let node = queue[idx]
            idx += 1
            if node.role == "AXScrollBar" {
                if let num = node.attr(kAXValueAttribute) as? NSNumber {
                    values.append(String(format: "%.3f", num.doubleValue))
                }
                continue
            }
            for child in node.children {
                if queue.count >= maxNodes { break }
                queue.append(child)
            }
        }
        return values.isEmpty ? nil : values.joined(separator: "|")
    }

    /// Occluding on-screen windows front-to-back as `StackedWindow`s for click-safety checks.
    /// Excludes macOS system overlays (such as the Dock's invisible full-screen layer-20 window,
    /// Menubar, Control Center, and desktop widgets) while retaining normal windows, floating
    /// panels/modals, and app popup menus.
    public static func windowStack(targetPID: pid_t, excludingOwnPID own: pid_t = ProcessInfo.processInfo.processIdentifier) -> [StackedWindow] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var out: [StackedWindow] = []
        for w in info {
            guard let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            if let a = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, a <= 0 { continue }
            let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let ownerName = w[kCGWindowOwnerName as String] as? String
            guard CaptureGeometry.isOccludingLayer(layer: layer, owner: ownerName) else { continue }
            let ownerPID = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
            if ownerPID == own { continue }
            out.append(StackedWindow(
                x: Double(b["X"] ?? 0),
                y: Double(b["Y"] ?? 0),
                w: Double(b["Width"] ?? 0),
                h: Double(b["Height"] ?? 0),
                isTarget: ownerPID == targetPID,
                owner: ownerName
            ))
        }
        return out
    }

    /// Front-to-back owning PID + bounds of occluding windows at capture time (used for full-display occlusion checks).
    public static func occludingWindowsSnapshot(excludingOwnPID own: pid_t = ProcessInfo.processInfo.processIdentifier) -> [(pid: pid_t, owner: String?, rect: CGRect)] {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var out: [(pid: pid_t, owner: String?, rect: CGRect)] = []
        for w in info {
            guard let b = w[kCGWindowBounds as String] as? [String: CGFloat],
                  let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid != own else { continue }
            if let a = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, a <= 0 { continue }
            let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let ownerName = w[kCGWindowOwnerName as String] as? String
            guard CaptureGeometry.isOccludingLayer(layer: layer, owner: ownerName) else { continue }
            let rect = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            out.append((pid, ownerName, rect))
        }
        return out
    }

    public static func pidAt(_ p: CGPoint, excluding: Set<pid_t> = []) -> pid_t? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        for w in info {
            let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let ownerName = w[kCGWindowOwnerName as String] as? String
            guard CaptureGeometry.isOccludingLayer(layer: layer, owner: ownerName),
                  let pid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, !excluding.contains(pid),
                  let b = w[kCGWindowBounds as String] as? [String: CGFloat] else { continue }
            if let a = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue, a <= 0 { continue }
            let r = CGRect(x: b["X"] ?? 0, y: b["Y"] ?? 0, width: b["Width"] ?? 0, height: b["Height"] ?? 0)
            if r.contains(p) { return pid }
        }
        return nil
    }
}
