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
/// Speaks Electron/Chromium natively (`AXManualAccessibility` + `AXEnhancedUserInterface`, focused-node
/// priority, two-bucket interactive/text separation, contenteditable detection, and child-text button
/// label synthesis). Excludes `AXSecureTextField`, prioritizes open menus/popovers/sheets/dialogs,
/// and enforces a 0.1s per-app messaging timeout so a hung app never stalls `ctrl`.
public enum AXSearch {
    private final class LockedPIDSet: @unchecked Sendable {
        private let lock = NSLock()
        private var pids: Set<pid_t> = []
        func contains(_ pid: pid_t) -> Bool {
            lock.withLock { pids.contains(pid) }
        }
        func markWoken(_ pid: pid_t) {
            lock.withLock { _ = pids.insert(pid) }
        }
    }

    /// Tracks PIDs whose Electron/Chromium accessibility tree has ACTUALLY materialized (> 3 elements),
    /// so cold Electron apps poll briefly on first touch and never get stuck in a 1-element state.
    private static let wokenPIDs = LockedPIDSet()

    public static let roles: Set<String> = AXNode.textRoles.union(AXNode.pressRoles).union([
        "AXStaticText", "AXCell", "AXRow", "AXImage", "AXLink", "AXDisclosureTriangle",
    ])

    public static let interactiveRoles: Set<String> = AXNode.textRoles.union(AXNode.pressRoles).union([
        "AXLink", "AXDisclosureTriangle",
    ])

    public static let actionable: Set<String> = AXNode.textRoles.union(AXNode.pressRoles).union(["AXCell", "AXRow", "AXLink"])

    public static func reportedRole(role: String, subrole: String, isEditableWeb: Bool = false) -> String {
        if role == "AXTextField" && subrole == "AXSearchField" { return "AXSearchField" }
        if isEditableWeb && !AXNode.textRoles.contains(role) { return "AXTextArea" }
        return role
    }

    private static func isAlreadyWoken(pid: pid_t) -> Bool {
        wokenPIDs.contains(pid)
    }

    private static func markWoken(pid: pid_t) {
        wokenPIDs.markWoken(pid)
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
        messagingTimeout: Float = 0.25,
        deadlineSeconds: Double = 0.45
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

        let pid = targetApp.processIdentifier
        let appRoot = AXNode.application(pid: pid, timeout: messagingTimeout)
        let alreadyWoken = isAlreadyWoken(pid: pid)
        let wokeElectron = appRoot.enableElectronAccessibility()

        let activeMapping = mapping ?? defaultMapping(for: pid)
        var (found, hitBudget) = collect(
            pid: pid,
            mapping: activeMapping,
            limit: limit * 3,
            maxNodes: maxNodes,
            messagingTimeout: messagingTimeout,
            deadlineSeconds: deadlineSeconds
        )
        // Cold Electron/Chromium apps (or apps finishing a macOS Space switch) build/expose their AX
        // tree asynchronously (~150-700ms). Poll up to 3 brief steps whenever a PID hasn't materialized
        // > 3 elements yet, re-sending AXManualAccessibility each step until real controls appear!
        if !alreadyWoken && found.count <= 3 {
            let beforeCount = found.count
            for delay in [0.15, 0.25, 0.35] {
                Thread.sleep(forTimeInterval: delay)
                _ = appRoot.enableElectronAccessibility()
                (found, hitBudget) = collect(
                    pid: pid,
                    mapping: activeMapping,
                    limit: limit * 3,
                    maxNodes: max(maxNodes, 6500),
                    messagingTimeout: max(messagingTimeout, 0.40),
                    deadlineSeconds: max(deadlineSeconds, 0.75)
                )
                if found.count > 3 { break }
            }
            if wokeElectron || found.count > beforeCount {
                var diag = ""
                if found.count <= 3 {
                    let winRoles = appRoot.allWindows.flatMap { $0.children.map(\.role) }.prefix(12)
                    diag = " winChildRoles=[\(winRoles.joined(separator: ","))]"
                }
                CtrlLogger.shared.info(
                    "ax",
                    "Woke Electron/Chromium AX for \(targetApp.localizedName ?? "pid:\(pid)"): \(beforeCount) -> \(found.count) elements\(diag)"
                )
            }
        }
        if found.count > 3 {
            markWoken(pid: pid)
        }
        let entries: [ElementEntry<AXNode>] = found.compactMap { node, info in
            guard let snap = snapshot(node) else { return nil }
            return ElementEntry(info: info, actionable: actionable.contains(info.role), snapshot: snap, ref: node)
        }
        // Guarantee text inputs (chat boxes / search fields) at the bottom of deep Electron DOMs
        // are never truncated away by 40+ top-toolbar buttons when capping to `limit`.
        let textEntries = entries.filter { AXNode.textRoles.contains($0.info.role) }
        let otherEntries = entries.filter { !AXNode.textRoles.contains($0.info.role) }
        let keptForOrdering: [ElementEntry<AXNode>]
        if entries.count > limit && !textEntries.isEmpty {
            let otherBudget = max(0, limit - min(textEntries.count, limit / 3))
            let (topOther, _) = ElementOrdering.numbered(otherEntries, limit: otherBudget)
            keptForOrdering = textEntries.prefix(limit / 3) + topOther
        } else {
            keptForOrdering = entries
        }
        let (numbered, cut) = ElementOrdering.numbered(keptForOrdering, limit: limit)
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
        var effectiveMaxNodes = maxNodes
        var deadline = ProcessInfo.processInfo.systemUptime + deadlineSeconds
        var expandedForWebArea = false

        // Three-bucket collection so:
        // 1. Text inputs at the bottom of deep Electron DOMs are NEVER starved by 100+ buttons/text nodes,
        // 2. Interactive controls (buttons, tabs, links) are NEVER starved by chat transcript AXStaticText,
        // 3. Redundant nested React/Electron AXStaticText spans on the same row are deduplicated.
        var textInputsOut: [(AXNode, AXElementInfo)] = []
        var interactiveOut: [(AXNode, AXElementInfo)] = []
        var informationalOut: [(AXNode, AXElementInfo)] = []
        var recentStaticTexts: [(y: Int, text: String)] = []
        var emittedElements: [AXUIElement] = []

        func alreadyEmitted(_ el: AXUIElement) -> Bool {
            emittedElements.contains { CFEqual($0, el) }
        }

        func tryEmit(_ n: AXNode, role: String, subrole: String, ancestor: String, dialog: String, layer: String?) {
            guard !alreadyEmitted(n.element) else { return }
            let editableWeb = n.isEditableWebControl
            let isTextInput = AXNode.textRoles.contains(role) || editableWeb
            let isInteractive = isTextInput || interactiveRoles.contains(role)
            guard isInteractive || roles.contains(role) else { return }
            if !isInteractive && informationalOut.count >= limit { return }

            guard let f = n.frame, f.width > 1, f.height > 1,
                  let p0 = m.toShot(f.minX, f.minY),
                  let p1 = m.toShot(
                      min(f.maxX, m.display.x + m.display.widthPt - 0.5),
                      min(f.maxY, m.display.y + m.display.heightPt - 0.5)
                  ) else { return }

            let title = n.title
            var label = n.label
            let id = !n.identifier.isEmpty ? n.identifier : n.domIdentifier
            let placeholder = n.string("AXPlaceholderValue") ?? ""
            let help = String((n.string(kAXHelpAttribute) ?? "").prefix(ElementContext.nameLimit))
            let value = String((n.value ?? "").prefix(120))

            // Deduplicate nested Electron/React AXStaticText spans on the same row (e.g. a card's
            // combined summary text immediately followed by its child title/subtitle spans).
            if role == "AXStaticText" {
                let text = (value.isEmpty ? (title.isEmpty ? label : title) : value).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                let lower = text.lowercased()
                if recentStaticTexts.suffix(6).contains(where: { abs($0.y - p0.y) <= 28 && ($0.text == lower || $0.text.contains(lower)) }) {
                    return
                }
                recentStaticTexts.append((p0.y, lower))
            }

            // Electron/React buttons often put text inside child AXStaticText instead of AXTitle/AXDescription.
            if title.isEmpty && label.isEmpty && AXNode.pressRoles.contains(role) {
                let synth = n.synthesizedChildLabel()
                if !synth.isEmpty { label = synth }
            }
            // Empty Electron textareas/contenteditable inputs must NEVER be dropped!
            if isTextInput && title.isEmpty && label.isEmpty && placeholder.isEmpty && id.isEmpty && value.isEmpty {
                let rd = n.roleDescription.trimmingCharacters(in: .whitespacesAndNewlines)
                label = rd.isEmpty ? "Text Input" : rd
            }

            let named = !(title.isEmpty && label.isEmpty && id.isEmpty && placeholder.isEmpty && value.isEmpty)
            guard named || isTextInput || ElementContext.listsUnnamed(pressable: AXNode.pressRoles.contains(role), help: help, ancestor: ancestor) else {
                return
            }
            let unnamed = title.isEmpty && label.isEmpty && placeholder.isEmpty && help.isEmpty && id.isEmpty
            let info = AXElementInfo(
                role: reportedRole(role: role, subrole: subrole, isEditableWeb: editableWeb),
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
            emittedElements.append(n.element)
            if isTextInput {
                textInputsOut.append((n, info))
            } else if isInteractive {
                if interactiveOut.count < limit {
                    interactiveOut.append((n, info))
                }
            } else {
                informationalOut.append((n, info))
            }
        }

        // Priority 0: Always capture the currently focused element first (often the active chat box/editor in Electron!)
        if let focused = root.focused {
            let fRole = focused.role
            let fSub = focused.subrole
            if !ElementContext.isSecure(role: fRole, subrole: fSub) {
                tryEmit(focused, role: fRole, subrole: fSub, ancestor: "focused", dialog: "", layer: nil)
            }
        }

        let windows = root.allWindows
        let transient = transientRoots(root, windows: windows)

        var stack: [(AXNode, String, String, String?, Bool)] = windows.map { ($0, "", "", nil, false) }
        stack += transient.reversed().map { ($0.node, "", ElementContext.inheritedDialogText($0.node), $0.layer, true) }

        var seen = 0
        var hitBudget = false
        while let (n, ancestor, dialog, inherited, isRoot) = stack.popLast() {
            if seen >= effectiveMaxNodes || ProcessInfo.processInfo.systemUptime >= deadline {
                hitBudget = true
                break
            }
            seen += 1
            if !isRoot, transient.contains(where: { CFEqual($0.node.element, n.element) }) { continue }
            let role = n.role
            let subrole = n.subrole
            if ElementContext.isSecure(role: role, subrole: subrole) { continue }

            // Automatically expand node & time budget when walking an Electron/Chromium AXWebArea!
            if role == "AXWebArea" && !expandedForWebArea {
                expandedForWebArea = true
                effectiveMaxNodes = max(effectiveMaxNodes, 6500)
                deadline = max(deadline, ProcessInfo.processInfo.systemUptime + 0.40)
            }

            let layer = ElementContext.layer(role: role, subrole: subrole) ?? inherited
            tryEmit(n, role: role, subrole: subrole, ancestor: ancestor, dialog: dialog, layer: layer)

            if !AXNode.textRoles.contains(role) && !n.isEditableWebControl {
                let title = n.title
                let label = n.label
                let own = title.isEmpty ? label : title
                let childAncestor = ElementContext.ancestor(role: role, ownName: own, inherited: ancestor)
                let childDialog = ElementContext.isDialog(role: role, subrole: subrole, title: own)
                    ? ElementContext.dialogText(of: n, title: own)
                    : dialog
                stack.append(contentsOf: n.children.reversed().map { ($0, childAncestor, childDialog, layer, false) })
            }
        }
        return (textInputsOut + interactiveOut + informationalOut, hitBudget)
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
