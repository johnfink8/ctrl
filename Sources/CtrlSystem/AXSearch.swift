import AppKit
import ApplicationServices
import CtrlCore

/// Snapshot of an application's numbered AX table, ready for prompt injection and staleness verification.
public struct AXTableSnapshot: Sendable {
    public var appName: String
    public var bundleID: String?
    public var pid: pid_t
    public var entries: [ElementEntry<AXNode>]
    public var truncated: Bool
    public var hash: String
    public var captureMs: Double

    public init(
        appName: String,
        bundleID: String?,
        pid: pid_t,
        entries: [ElementEntry<AXNode>],
        truncated: Bool,
        hash: String,
        captureMs: Double
    ) {
        self.appName = appName
        self.bundleID = bundleID
        self.pid = pid
        self.entries = entries
        self.truncated = truncated
        self.hash = hash
        self.captureMs = captureMs
    }

    public var elements: [AXElementInfo] { entries.map(\.info) }
}

/// Bounded DFS Accessibility walker + numbered element table builder.
/// Excludes `AXSecureTextField` (and everything under it), prioritizes open menus/popovers/sheets/dialogs,
/// and enforces a 0.1s per-app messaging timeout so a hung app never stalls `ctrl`.
public enum AXSearch {
    public static let roles: Set<String> = AXNode.textRoles.union(AXNode.pressRoles).union([
        "AXStaticText", "AXCell", "AXRow", "AXImage", "AXLink", "AXDisclosureTriangle",
    ])

    public static let actionable: Set<String> = AXNode.textRoles.union(AXNode.pressRoles).union(["AXCell", "AXRow"])

    public static func reportedRole(role: String, subrole: String) -> String {
        role == "AXTextField" && subrole == "AXSearchField" ? "AXSearchField" : role
    }

    /// Snapshot one element for pre-action staleness verification (`ElementCheck.changed`).
    public static func snapshot(_ n: AXNode) -> ElementSnapshot? {
        let role = n.role
        guard !role.isEmpty, let f = n.frame else { return nil }
        let name = [n.title, n.label, n.string("AXPlaceholderValue") ?? "", n.identifier].joined(separator: "\u{1F}")
        return ElementSnapshot(
            role: role,
            name: name,
            frame: [Double(f.minX), Double(f.minY), Double(f.width), Double(f.height)],
            enabled: n.enabled,
            pid: n.pid
        )
    }

    /// Capture a numbered AX table for `app` (defaulting to the frontmost non-self app).
    public static func captureTable(
        of app: NSRunningApplication? = nil,
        mapping: Mapping? = nil,
        limit: Int = ElementOrdering.defaultLimit,
        maxNodes: Int = 2500,
        messagingTimeout: Float = 0.1,
        deadlineSeconds: Double = 0.25
    ) -> AXTableSnapshot? {
        let start = DispatchTime.now().uptimeNanoseconds
        let targetApp: NSRunningApplication?
        if let app {
            targetApp = app
        } else {
            let own = ProcessInfo.processInfo.processIdentifier
            targetApp = Apps.frontmost.flatMap { $0.processIdentifier == own ? nil : $0 }
        }
        guard let targetApp else { return nil }

        let activeMapping = mapping ?? defaultMapping(for: targetApp.processIdentifier)
        let (found, hitBudget) = collect(
            pid: targetApp.processIdentifier,
            mapping: activeMapping,
            limit: limit * 3,
            maxNodes: maxNodes,
            messagingTimeout: messagingTimeout,
            deadlineSeconds: deadlineSeconds
        )
        let entries: [ElementEntry<AXNode>] = found.compactMap { node, info in
            guard let snap = snapshot(node) else { return nil }
            return ElementEntry(info: info, actionable: actionable.contains(info.role), snapshot: snap, ref: node)
        }
        let (numbered, cut) = ElementOrdering.numbered(entries, limit: limit)
        let hash = ElementOrdering.tableHash(of: numbered.map(\.info))
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000.0
        return AXTableSnapshot(
            appName: targetApp.localizedName ?? targetApp.bundleIdentifier ?? "pid:\(targetApp.processIdentifier)",
            bundleID: targetApp.bundleIdentifier,
            pid: targetApp.processIdentifier,
            entries: numbered,
            truncated: cut || hitBudget || found.count >= limit * 3,
            hash: hash,
            captureMs: (elapsedMs * 10).rounded() / 10
        )
    }

    /// Collect secure-field frames (bounds only, never values) for redacting screenshots.
    public static func secureFieldFrames(
        pid: pid_t,
        maxNodes: Int = 1500,
        deadlineSeconds: Double = 0.2,
        messagingTimeout: Float = 0.08
    ) -> [CGRect] {
        let root = AXNode.application(pid: pid, timeout: messagingTimeout)
        let end = ProcessInfo.processInfo.systemUptime + deadlineSeconds
        var out: [CGRect] = []
        var stack = root.allWindows
        var seen = 0
        while let n = stack.popLast(), seen < maxNodes, ProcessInfo.processInfo.systemUptime < end {
            seen += 1
            if n.isSecure {
                if let f = n.frame,
                   f.origin.x.isFinite, f.origin.y.isFinite,
                   f.size.width.isFinite, f.size.height.isFinite,
                   f.size.width > 0, f.size.height > 0 {
                    out.append(f)
                }
                continue
            }
            stack.append(contentsOf: n.children)
        }
        return out
    }

    private static func defaultMapping(for pid: pid_t) -> Mapping {
        let bounds = Apps.windowBounds(pid: pid)
        if let first = bounds.first {
            let center = CGPoint(x: first.x + first.w / 2, y: first.y + first.h / 2)
            if let display = Displays.containing(center) {
                return Displays.mapping(for: display)
            }
        }
        return Displays.mapping(for: Displays.main)
    }

    static func collect(
        pid: pid_t,
        mapping m: Mapping,
        limit: Int,
        maxNodes: Int,
        messagingTimeout: Float,
        deadlineSeconds: Double
    ) -> (elements: [(AXNode, AXElementInfo)], hitBudget: Bool) {
        let root = AXNode.application(pid: pid, timeout: messagingTimeout)
        let deadline = ProcessInfo.processInfo.systemUptime + deadlineSeconds
        var out: [(AXNode, AXElementInfo)] = []
        let windows = root.allWindows
        let transient = transientRoots(root, windows: windows)

        var stack: [(AXNode, String, String, String?, Bool)] = windows.map { ($0, "", "", nil, false) }
        stack += transient.reversed().map { ($0.node, "", ElementContext.inheritedDialogText($0.node), $0.layer, true) }

        var seen = 0
        var hitBudget = false
        while let (n, ancestor, dialog, inherited, isRoot) = stack.popLast() {
            if seen >= maxNodes || out.count >= limit || ProcessInfo.processInfo.systemUptime >= deadline {
                hitBudget = true
                break
            }
            seen += 1
            if !isRoot, transient.contains(where: { CFEqual($0.node.element, n.element) }) { continue }
            let role = n.role
            let subrole = n.subrole
            if ElementContext.isSecure(role: role, subrole: subrole) { continue }
            let layer = ElementContext.layer(role: role, subrole: subrole) ?? inherited
            let title = n.title
            let label = n.label

            if roles.contains(role), let f = n.frame, f.width > 1, f.height > 1,
               let p0 = m.toShot(f.minX, f.minY),
               let p1 = m.toShot(
                   min(f.maxX, m.display.x + m.display.widthPt - 0.5),
                   min(f.maxY, m.display.y + m.display.heightPt - 0.5)
               ) {
                let id = n.identifier
                let placeholder = n.string("AXPlaceholderValue") ?? ""
                let help = String((n.string(kAXHelpAttribute) ?? "").prefix(ElementContext.nameLimit))
                let value = String((n.value ?? "").prefix(120))
                let named = !(title.isEmpty && label.isEmpty && id.isEmpty && placeholder.isEmpty && value.isEmpty)
                if named || ElementContext.listsUnnamed(pressable: AXNode.pressRoles.contains(role), help: help, ancestor: ancestor) {
                    let unnamed = title.isEmpty && label.isEmpty && placeholder.isEmpty && help.isEmpty && id.isEmpty
                    out.append((
                        n,
                        AXElementInfo(
                            role: reportedRole(role: role, subrole: subrole),
                            title: title.isEmpty ? nil : title,
                            label: label.isEmpty ? nil : label,
                            placeholder: placeholder.isEmpty ? nil : placeholder,
                            id: id.isEmpty ? nil : id,
                            value: value.isEmpty ? nil : value,
                            x: p0.x,
                            y: p0.y,
                            w: max(1, p1.x - p0.x),
                            h: max(1, p1.y - p0.y),
                            help: help.isEmpty ? nil : help,
                            ancestor: unnamed && !ancestor.isEmpty ? ancestor : nil,
                            dialog: dialog.isEmpty ? nil : dialog,
                            layer: layer
                        )
                    ))
                }
            }

            if !AXNode.textRoles.contains(role) {
                let own = title.isEmpty ? label : title
                let childAncestor = ElementContext.ancestor(role: role, ownName: own, inherited: ancestor)
                let childDialog = ElementContext.isDialog(role: role, subrole: subrole, title: own)
                    ? ElementContext.dialogText(of: n, title: own)
                    : dialog
                stack.append(contentsOf: n.children.reversed().map { ($0, childAncestor, childDialog, layer, false) })
            }
        }
        return (out, hitBudget)
    }

    static func transientRoots(_ root: AXNode, windows: [AXNode]) -> [(node: AXNode, layer: String)] {
        var out: [(node: AXNode, layer: String)] = []
        func add(_ n: AXNode) {
            guard let layer = ElementContext.layer(role: n.role, subrole: n.subrole) else { return }
            guard let f = n.frame, f.width > 1, f.height > 1 else { return }
            if out.contains(where: { CFEqual($0.node.element, n.element) }) { return }
            out.append((n, layer))
        }
        root.children.forEach(add)
        for w in windows {
            add(w)
            w.children.forEach(add)
        }
        if let bar = root.node(kAXMenuBarAttribute) {
            for item in bar.children where (item.attr(kAXSelectedAttribute) as? Bool) == true {
                item.children.forEach(add)
            }
        }
        var p = root.focused
        for _ in 0..<16 {
            guard let n = p else { break }
            let role = n.role
            if ElementContext.layer(role: role, subrole: n.subrole) != nil {
                add(n)
                break
            }
            if role == "AXApplication" || role == "AXWindow" { break }
            p = n.parent
        }
        return out
    }
}
