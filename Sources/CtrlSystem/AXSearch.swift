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
    /// The app was too slow to list everything in the time allowed.
    public var outOfTime: Bool
    public var hash: String
    public var captureMs: Double

    public init(
        appName: String,
        bundleID: String?,
        pid: pid_t,
        entries: [ElementEntry<AXNode>],
        truncated: Bool,
        outOfTime: Bool = false,
        hash: String,
        captureMs: Double
    ) {
        self.appName = appName
        self.bundleID = bundleID
        self.pid = pid
        self.entries = entries
        self.truncated = truncated
        self.outOfTime = outOfTime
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
        "AXStaticText", "AXHeading", "AXCell", "AXRow", "AXImage", "AXLink", "AXDisclosureTriangle",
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

    /// Snapshot one element for the check before acting on it (`ElementCheck.refusal`).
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

    /// Pure token matcher for `get_ax_elements(filter: ...)`:
    /// returns `2` when every query token matches (order-independent, so `"changed files"` matches `"Files changed"`),
    /// `1` when a multi-token query matches at least one >=3-char token, and `0` otherwise.
    public static func filterMatchScore(info: AXElementInfo, filter: String) -> Int {
        let tokens = BrowserInspector.filterTokens(filter)
        guard !tokens.isEmpty else { return 2 }
        let haystack = [
            info.title, info.label, info.placeholder, info.value, info.help, info.id, info.role, info.ancestor,
        ].compactMap { $0 }.joined(separator: " ").lowercased()
        if tokens.allSatisfy({ haystack.contains($0) }) { return 2 }
        if tokens.count > 1 {
            let longTokens = tokens.filter { $0.count >= 3 }
            if !longTokens.isEmpty && longTokens.contains(where: { haystack.contains($0) }) {
                return 1
            }
        }
        return 0
    }

    /// Capture a numbered AX table for `app` (defaulting to the frontmost non-self app).
    /// When `filter` is non-empty, walks the full node budget and returns matching elements
    /// (order-independent word matching, e.g. `"changed files"` matches `"Files changed"`).
    public static func captureTable(
        of app: NSRunningApplication? = nil,
        mapping: Mapping? = nil,
        limit: Int = ElementOrdering.defaultLimit,
        filter: String? = nil,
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

        let trimmedFilter = filter?.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeFilter = (trimmedFilter?.isEmpty == false) ? trimmedFilter : nil

        let pid = targetApp.processIdentifier
        let appRoot = AXNode.application(pid: pid, timeout: messagingTimeout)
        let alreadyWoken = isAlreadyWoken(pid: pid)
        let wokeElectron = appRoot.enableElectronAccessibility()

        let activeMapping = mapping ?? defaultMapping(for: pid)
        let effectiveMaxNodes = activeFilter != nil ? max(maxNodes, 7500) : maxNodes
        let effectiveDeadline = activeFilter != nil ? max(deadlineSeconds, 0.70) : deadlineSeconds
        var (found, hitBudget, outOfTime, seenNodes) = collect(
            pid: pid,
            mapping: activeMapping,
            limit: limit * 3,
            filter: activeFilter,
            maxNodes: effectiveMaxNodes,
            messagingTimeout: messagingTimeout,
            deadlineSeconds: effectiveDeadline
        )
        // Cold Electron/Chromium apps (or apps finishing a macOS Space switch) build/expose their AX
        // tree asynchronously (~150-700ms). Poll up to 3 brief steps whenever a PID hasn't materialized
        // real tree nodes yet (never retry just because a keyword filter narrowed results to 1-3 items!).
        if !alreadyWoken && found.count <= 3 && seenNodes <= 25 {
            let beforeCount = found.count
            for delay in [0.15, 0.25, 0.35] {
                Thread.sleep(forTimeInterval: delay)
                _ = appRoot.enableElectronAccessibility()
                (found, hitBudget, outOfTime, seenNodes) = collect(
                    pid: pid,
                    mapping: activeMapping,
                    limit: limit * 3,
                    filter: activeFilter,
                    maxNodes: max(effectiveMaxNodes, 6500),
                    messagingTimeout: max(messagingTimeout, 0.40),
                    deadlineSeconds: max(effectiveDeadline, 0.75)
                )
                if found.count > 3 || seenNodes > 25 { break }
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
        if (found.count > 3 && activeFilter == nil) || seenNodes > 25 {
            markWoken(pid: pid)
        }

        // Web-native budgeting: when an app contains a live AXWebArea (Chrome, Safari, Arc, Brave,
        // Electron), browser chrome (tab strip, 20 tab Close buttons, bookmarks, extensions) MUST NOT
        // crowd out the actual webpage content! Reserve ~80% of slots for AXWebArea elements and keep
        // only concise high-value browser chrome (address/search bar, Back/Forward/Reload, New Tab).
        let hasWebArea = found.contains(where: { $0.inWebArea })
        let allEntries: [(entry: ElementEntry<AXNode>, inWebArea: Bool)] = found.compactMap { item in
            guard let snap = snapshot(item.node) else { return nil }
            let entry = ElementEntry(info: item.info, actionable: actionable.contains(item.info.role), snapshot: snap, ref: item.node)
            return (entry, item.inWebArea)
        }

        let keptForOrdering: [ElementEntry<AXNode>]
        if activeFilter != nil {
            keptForOrdering = allEntries.map(\.entry)
        } else if hasWebArea && allEntries.count > limit {
            let webItems = allEntries.filter(\.inWebArea).map(\.entry)
            let chromeItems = allEntries.filter { !$0.inWebArea }.map(\.entry).filter { e in
                // Keep essential browser chrome (address bar, nav buttons, New Tab, open sheets/menus);
                // drop noisy per-tab Close buttons and long tab strips (handled cleanly by `browser` tool).
                if e.info.layer != nil { return true }
                if AXNode.textRoles.contains(e.info.role) { return true }
                let name = e.info.displayName.lowercased()
                if name == "close" || e.info.role == "AXRadioButton" { return false }
                return ["back", "forward", "reload", "refresh", "new tab", "address and search bar"].contains(where: { name.contains($0) })
            }
            let chromeCap = min(chromeItems.count, max(4, limit / 6))
            let webBudget = max(1, limit - chromeCap)
            let webTexts = webItems.filter { AXNode.textRoles.contains($0.info.role) }
            let webOthers = webItems.filter { !AXNode.textRoles.contains($0.info.role) }
            let selectedWeb: [ElementEntry<AXNode>]
            if webItems.count > webBudget && !webTexts.isEmpty {
                let textCap = min(webTexts.count, max(3, webBudget / 4))
                let (topWebOthers, _) = ElementOrdering.numbered(webOthers, limit: max(0, webBudget - textCap))
                selectedWeb = Array(webTexts.prefix(textCap)) + topWebOthers
            } else {
                let (topWeb, _) = ElementOrdering.numbered(webItems, limit: webBudget)
                selectedWeb = topWeb
            }
            let (topChrome, _) = ElementOrdering.numbered(chromeItems, limit: chromeCap)
            keptForOrdering = topChrome + selectedWeb
        } else if allEntries.count > limit {
            let entries = allEntries.map(\.entry)
            let textEntries = entries.filter { AXNode.textRoles.contains($0.info.role) }
            let otherEntries = entries.filter { !AXNode.textRoles.contains($0.info.role) }
            if !textEntries.isEmpty {
                let otherBudget = max(0, limit - min(textEntries.count, limit / 3))
                let (topOther, _) = ElementOrdering.numbered(otherEntries, limit: otherBudget)
                keptForOrdering = Array(textEntries.prefix(limit / 3)) + topOther
            } else {
                keptForOrdering = entries
            }
        } else {
            keptForOrdering = allEntries.map(\.entry)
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
            outOfTime: outOfTime,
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

    struct CollectedItem {
        let node: AXNode
        let info: AXElementInfo
        let inWebArea: Bool
    }

    static func collect(
        pid: pid_t,
        mapping m: Mapping,
        limit: Int,
        filter: String? = nil,
        maxNodes: Int,
        messagingTimeout: Float,
        deadlineSeconds: Double
    ) -> (elements: [CollectedItem], hitBudget: Bool, outOfTime: Bool, seenNodes: Int) {
        let root = AXNode.application(pid: pid, timeout: messagingTimeout)
        var effectiveMaxNodes = maxNodes
        var deadline = ProcessInfo.processInfo.systemUptime + deadlineSeconds
        var expandedForWebArea = false

        // Separate buckets for web-page content (`AXWebArea`) vs outer browser/app chrome so
        // 40 Chrome tabs/bookmarks/Close buttons NEVER exhaust the budget before the web page is walked!
        var textInputsOut: [CollectedItem] = []
        var webInteractiveOut: [CollectedItem] = []
        var chromeInteractiveOut: [CollectedItem] = []
        var webInfoOut: [CollectedItem] = []
        var chromeInfoOut: [CollectedItem] = []
        var filterExactOut: [CollectedItem] = []
        var filterPartialOut: [CollectedItem] = []
        var recentStaticTexts: [(y: Int, text: String)] = []
        var emittedElements: [AXUIElement] = []

        func alreadyEmitted(_ el: AXUIElement) -> Bool {
            emittedElements.contains { CFEqual($0, el) }
        }

        func tryEmit(_ n: AXNode, role: String, subrole: String, ancestor: String, dialog: String, layer: String?, inWebArea: Bool) {
            guard !alreadyEmitted(n.element) else { return }
            let editableWeb = n.isEditableWebControl
            let isTextInput = AXNode.textRoles.contains(role) || editableWeb
            let isInteractive = isTextInput || interactiveRoles.contains(role)
            guard isInteractive || roles.contains(role) else { return }

            if filter == nil && !isInteractive {
                if inWebArea && webInfoOut.count >= limit { return }
                if !inWebArea && chromeInfoOut.count >= limit { return }
            }

            let frameOpt = n.frame
            let shotOrigin: (x: Int, y: Int)
            let shotEnd: (x: Int, y: Int)
            if let f = frameOpt, f.width > 1, f.height > 1,
               let p0 = m.toShot(f.minX, f.minY),
               let p1 = m.toShot(
                   min(f.maxX, m.display.x + m.display.widthPt - 0.5),
                   min(f.maxY, m.display.y + m.display.heightPt - 0.5)
               ) {
                shotOrigin = p0
                shotEnd = p1
            } else if filter != nil && inWebArea && isInteractive {
                // Allow filtered searches to find scrolled off-screen web controls (which Chromium may
                // report outside the display or with clipped 0x0 bounds) so ax_press can scroll+press!
                shotOrigin = (0, 0)
                shotEnd = (max(1, Int(frameOpt?.width ?? 1)), max(1, Int(frameOpt?.height ?? 1)))
            } else {
                return
            }
            let p0 = shotOrigin
            let p1 = shotEnd

            let title = n.title.trimmingCharacters(in: .whitespacesAndNewlines)
            var label = n.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let id = !n.identifier.isEmpty ? n.identifier : n.domIdentifier
            let placeholder = n.string("AXPlaceholderValue") ?? ""
            let help = String((n.string(kAXHelpAttribute) ?? "").prefix(ElementContext.nameLimit))
            let value = String((n.value ?? "").prefix(120))

            // Deduplicate nested Electron/React/web AXStaticText spans on the same row.
            if role == "AXStaticText" || role == "AXHeading" {
                var text = (value.isEmpty ? (title.isEmpty ? label : title) : value).trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty && role == "AXHeading" {
                    text = n.synthesizedChildLabel()
                    if !text.isEmpty { label = text }
                }
                guard !text.isEmpty else { return }
                let lower = text.lowercased()
                if role == "AXStaticText",
                   recentStaticTexts.suffix(6).contains(where: { abs($0.y - p0.y) <= 28 && ($0.text == lower || $0.text.contains(lower)) }) {
                    return
                }
                recentStaticTexts.append((p0.y, lower))
            }

            // Web & Electron links/buttons/tabs frequently place their visible text inside child spans (`<a><span>Files changed</span></a>`).
            if title.isEmpty && label.isEmpty && (AXNode.pressRoles.contains(role) || role == "AXLink" || role == "AXTab") {
                let synth = n.synthesizedChildLabel()
                if !synth.isEmpty { label = synth }
            }
            // Empty textareas/contenteditable inputs must NEVER be dropped!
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

            if let filter {
                let score = filterMatchScore(info: info, filter: filter)
                guard score > 0 else { return }
                emittedElements.append(n.element)
                let item = CollectedItem(node: n, info: info, inWebArea: inWebArea)
                if score >= 2 {
                    if filterExactOut.count < limit { filterExactOut.append(item) }
                } else {
                    if filterPartialOut.count < limit { filterPartialOut.append(item) }
                }
                return
            }

            emittedElements.append(n.element)
            let item = CollectedItem(node: n, info: info, inWebArea: inWebArea)
            if isTextInput {
                textInputsOut.append(item)
            } else if isInteractive {
                if inWebArea {
                    if webInteractiveOut.count < limit { webInteractiveOut.append(item) }
                } else {
                    if chromeInteractiveOut.count < limit { chromeInteractiveOut.append(item) }
                }
            } else {
                if inWebArea {
                    webInfoOut.append(item)
                } else {
                    chromeInfoOut.append(item)
                }
            }
        }

        // Priority 0: Always capture the currently focused element first
        if let focused = root.focused {
            let fRole = focused.role
            let fSub = focused.subrole
            if !ElementContext.isSecure(role: fRole, subrole: fSub) {
                tryEmit(focused, role: fRole, subrole: fSub, ancestor: "focused", dialog: "", layer: nil, inWebArea: false)
            }
        }

        let windows = root.allWindows
        let transient = transientRoots(root, windows: windows)

        var stack: [(AXNode, String, String, String?, Bool, Bool)] = windows.map { ($0, "", "", nil, false, false) }
        stack += transient.reversed().map { ($0.node, "", ElementContext.inheritedDialogText($0.node), $0.layer, true, false) }

        var seen = 0
        var hitBudget = false
        var outOfTime = false
        while let (n, ancestor, dialog, inherited, isRoot, inWebArea) = stack.popLast() {
            outOfTime = ProcessInfo.processInfo.systemUptime >= deadline
            if seen >= effectiveMaxNodes || outOfTime {
                hitBudget = true
                break
            }
            seen += 1
            if !isRoot, transient.contains(where: { CFEqual($0.node.element, n.element) }) { continue }
            let role = n.role
            let subrole = n.subrole
            if ElementContext.isSecure(role: role, subrole: subrole) { continue }

            let nextInWebArea = inWebArea || role == "AXWebArea"
            // Automatically expand node & time budget when walking a live browser/Electron AXWebArea!
            if role == "AXWebArea" && !expandedForWebArea {
                expandedForWebArea = true
                effectiveMaxNodes = max(effectiveMaxNodes, 7000)
                deadline = max(deadline, ProcessInfo.processInfo.systemUptime + 0.45)
            }

            let layer = ElementContext.layer(role: role, subrole: subrole) ?? inherited
            tryEmit(n, role: role, subrole: subrole, ancestor: ancestor, dialog: dialog, layer: layer, inWebArea: nextInWebArea)

            if !AXNode.textRoles.contains(role) && !n.isEditableWebControl {
                let title = n.title
                let label = n.label
                let own = title.isEmpty ? label : title
                let childAncestor = ElementContext.ancestor(role: role, ownName: own, inherited: ancestor)
                let childDialog = ElementContext.isDialog(role: role, subrole: subrole, title: own)
                    ? ElementContext.dialogText(of: n, title: own)
                    : dialog
                stack.append(contentsOf: n.children.reversed().map { ($0, childAncestor, childDialog, layer, false, nextInWebArea) })
            }
        }
        if filter != nil {
            let matched = !filterExactOut.isEmpty ? filterExactOut : filterPartialOut
            return (matched, hitBudget, outOfTime, seen)
        }
        return (textInputsOut + webInteractiveOut + chromeInteractiveOut + webInfoOut + chromeInfoOut, hitBudget, outOfTime, seen)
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
