import AppKit
import CtrlCore
import CtrlInference
import CtrlSystem
import Foundation

// MARK: - Testable Backend Protocols

public protocol InferenceBackend: Sendable {
    func streamChat(
        messages: [ChatMessage],
        tools: [ToolDefinition],
        options: ChatRequestOptions
    ) -> AsyncThrowingStream<ChatStreamEvent, Error>
}

extension SfnxClient: InferenceBackend {}

public struct FrontmostAppInfo: Equatable, Sendable {
    public var name: String?
    public var bundleID: String?
    public var pid: pid_t

    public init(name: String?, bundleID: String?, pid: pid_t) {
        self.name = name
        self.bundleID = bundleID
        self.pid = pid
    }
}

public struct CapturedAXContext: Sendable {
    public var appName: String
    public var bundleID: String?
    public var pid: pid_t
    public var tableID: String
    public var elements: [AXElementInfo]
    public var truncated: Bool

    public init(appName: String, bundleID: String?, pid: pid_t, tableID: String, elements: [AXElementInfo], truncated: Bool) {
        self.appName = appName
        self.bundleID = bundleID
        self.pid = pid
        self.tableID = tableID
        self.elements = elements
        self.truncated = truncated
    }
}

public struct CapturedScreenContext: Sendable {
    public var shotID: String
    public var jpeg: Data
    public var width: Int
    public var height: Int
    public var frameHash: String
    public var appName: String?
    public var bundleID: String?
    public var pid: pid_t?
    public var cropped: Bool
    public var redactedFieldCount: Int
    public var captureMs: Double

    public init(
        shotID: String,
        jpeg: Data,
        width: Int,
        height: Int,
        frameHash: String,
        appName: String? = nil,
        bundleID: String? = nil,
        pid: pid_t? = nil,
        cropped: Bool = true,
        redactedFieldCount: Int = 0,
        captureMs: Double = 0
    ) {
        self.shotID = shotID
        self.jpeg = jpeg
        self.width = width
        self.height = height
        self.frameHash = frameHash
        self.appName = appName
        self.bundleID = bundleID
        self.pid = pid
        self.cropped = cropped
        self.redactedFieldCount = redactedFieldCount
        self.captureMs = captureMs
    }
}

public struct PointInspection: Sendable {
    public var appName: String?
    public var bundleID: String?
    public var element: AXElementInfo?

    public init(appName: String? = nil, bundleID: String? = nil, element: AXElementInfo? = nil) {
        self.appName = appName
        self.bundleID = bundleID
        self.element = element
    }
}

public enum ScreenCaptureOutcome: Sendable {
    case captured(CapturedScreenContext)
    case failed(String)
}

public protocol DesktopEnvironment: Sendable {
    var isDryRun: Bool { get async }
    var hasScreenCapturePermission: Bool { get async }
    /// Always queries the REAL current OS frontmost application — never a stale or model-named app.
    func frontmostApp() async -> FrontmostAppInfo?
    func captureFrontmostAX(limit: Int) async -> CapturedAXContext?
    func captureAppAX(appName: String?, limit: Int) async -> CapturedAXContext?
    func captureAppAX(appName: String?, limit: Int, filter: String?) async -> CapturedAXContext?
    func captureScreen(
        scope: String,
        appName: String?,
        maxEdge: Int,
        jpegQuality: Double,
        excludedBundleIDs: [String]
    ) async -> ScreenCaptureOutcome
    func inspectPoint(
        shotID: String?,
        x: Double,
        y: Double,
        coordinateSpace: CoordinateSpace
    ) async -> PointInspection?
    func pointerAction(
        action: String,
        shotID: String?,
        x: Double,
        y: Double,
        toX: Double?,
        toY: Double?,
        coordinateSpace: CoordinateSpace,
        excludedBundleIDs: [String]
    ) async -> ToolExecutionResult
    func lookupElement(tableID: String, elementID: Int) async -> AXElementInfo?
    func axPress(tableID: String, elementID: Int) async -> ToolExecutionResult
    func axSetValue(tableID: String, elementID: Int, text: String, submit: Bool, mode: String) async -> ToolExecutionResult
    func keyChord(_ combo: String, repeatCount: Int) async -> ToolExecutionResult
    func typeText(_ text: String) async -> ToolExecutionResult
    func openApp(_ name: String) async -> ToolExecutionResult
    func openURL(_ url: String) async -> ToolExecutionResult
    func queryApp(_ app: String) async -> AppQueryResult
    func readClipboard() async -> ToolExecutionResult
    func setClipboard(_ text: String) async -> ToolExecutionResult
    func scrollAtPointer(dyPx: Int) async -> ToolExecutionResult
    func scrollPage(direction: Int, fraction: Double, pages: Int) async -> ToolExecutionResult
    func listMenuItems(appName: String?, filter: String?, limit: Int) async -> (appName: String, items: [MenuItemInfo], truncated: Bool)?
    func clickMenuItem(appName: String?, path: String) async -> ToolExecutionResult
    func listWindows(appName: String?, excludedBundleIDs: [String]) async -> [WindowInfo]
    func focusWindow(appName: String, titleContains: String) async -> ToolExecutionResult
    func browserAction(action: String, app: String?, tabIndex: Int?, titleContains: String?, filter: String?) async -> BrowserActionResult
    func runningAppNames(excluding excludedBundleIDs: [String]) async -> [String]
    func touchShot(id: String) async -> Bool
    func resetCancellation() async
    func releaseHeldInput() async
    func resolveBundleID(for appName: String) async -> String?
}

public extension DesktopEnvironment {
    var hasScreenCapturePermission: Bool { false }
    func resolveBundleID(for appName: String) async -> String? { nil }
    func touchShot(id: String) async -> Bool { true }
    func resetCancellation() async {}
    func captureAppAX(appName: String?, limit: Int, filter: String?) async -> CapturedAXContext? {
        await captureAppAX(appName: appName, limit: limit)
    }
    func captureScreen(
        scope: String,
        appName: String?,
        maxEdge: Int,
        jpegQuality: Double,
        excludedBundleIDs: [String]
    ) async -> ScreenCaptureOutcome {
        .failed("Screen capture unavailable in this environment.")
    }
    func inspectPoint(
        shotID: String?,
        x: Double,
        y: Double,
        coordinateSpace: CoordinateSpace
    ) async -> PointInspection? { nil }
    func pointerAction(
        action: String,
        shotID: String?,
        x: Double,
        y: Double,
        toX: Double?,
        toY: Double?,
        coordinateSpace: CoordinateSpace,
        excludedBundleIDs: [String]
    ) async -> ToolExecutionResult {
        ToolExecutionResult(ok: false, errorCode: "pointer_unavailable", detail: "Pointer actions unavailable in this environment.", via: "none")
    }
    func browserAction(action: String, app: String?, tabIndex: Int?, titleContains: String?, filter: String?) async -> BrowserActionResult {
        BrowserActionResult(ok: false, app: app ?? "frontmost", output: "", error: "Browser tool unavailable in this environment.")
    }
    func runningAppNames(excluding excludedBundleIDs: [String]) async -> [String] { [] }
    func scrollPage(direction: Int, fraction: Double, pages: Int) async -> ToolExecutionResult {
        var last = ToolExecutionResult(ok: true, detail: "Scrolled", via: "stub")
        for _ in 0..<max(1, pages) {
            last = await scrollAtPointer(dyPx: direction * Int((800.0 * fraction).rounded()))
        }
        return last
    }
    func listMenuItems(appName: String?, filter: String?, limit: Int) async -> (appName: String, items: [MenuItemInfo], truncated: Bool)? { nil }
    func clickMenuItem(appName: String?, path: String) async -> ToolExecutionResult {
        ToolExecutionResult(ok: false, errorCode: "menu_unavailable", detail: "Menu bar access unavailable in this environment.", via: "none")
    }
    func listWindows(appName: String?, excludedBundleIDs: [String]) async -> [WindowInfo] { [] }
    func focusWindow(appName: String, titleContains: String) async -> ToolExecutionResult {
        ToolExecutionResult(ok: false, errorCode: "window_unavailable", detail: "Window focus unavailable in this environment.", via: "none")
    }
}

/// Live macOS desktop environment backed by `AXSearch`, `ScreenCapturer`, `DesktopExecutor`, `Apps`, and `AppQuery`.
public actor LiveDesktopEnvironment: DesktopEnvironment {
    private struct StoredShot {
        let id: String
        let mapping: Mapping
        let targetPID: pid_t?
        let cropped: Bool
        let frameHash: String
        let appName: String?
        let bundleID: String?
        /// Finding #4: Active window bounds at capture time so moved/resized windows fail as `stale_screenshot`.
        let windowBoundsAtCapture: CGRect?
        /// Finding #1: Front-to-back occluding windows at capture time for full-display occlusion verification.
        let windowsAtCapture: [(pid: pid_t, owner: String?, rect: CGRect)]
    }

    private let executor: DesktopExecutor
    private let capturer = ScreenCapturer()
    private var tables = ElementTableStore<AXNode>(capacity: 8)
    private var shots: [StoredShot] = []
    private var shotCounter = 0

    public init(dryRun: Bool = false) {
        self.executor = DesktopExecutor(dryRun: dryRun)
    }

    public var isDryRun: Bool { executor.dryRun }
    public var hasScreenCapturePermission: Bool { ScreenCapturer.hasPermission }

    public func frontmostApp() -> FrontmostAppInfo? {
        guard let app = Apps.frontmost else { return nil }
        return FrontmostAppInfo(
            name: app.localizedName,
            bundleID: app.bundleIdentifier,
            pid: app.processIdentifier
        )
    }

    public func resolveBundleID(for appName: String) -> String? {
        if let running = Apps.find(appName), let bid = running.bundleIdentifier {
            return bid
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: appName),
           let bundle = Bundle(url: url), let bid = bundle.bundleIdentifier {
            return bid
        }
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        for dir in ["/Applications", "/System/Applications", NSHomeDirectory() + "/Applications"] {
            let candidate = "\(dir)/\(trimmed.hasSuffix(".app") ? trimmed : "\(trimmed).app")"
            if let bundle = Bundle(path: candidate), let bid = bundle.bundleIdentifier {
                return bid
            }
        }
        return nil
    }

    public func captureFrontmostAX(limit: Int) -> CapturedAXContext? {
        captureAppAX(appName: nil, limit: limit, filter: nil)
    }

    public func captureAppAX(appName: String?, limit: Int) -> CapturedAXContext? {
        captureAppAX(appName: appName, limit: limit, filter: nil)
    }

    public func captureAppAX(appName: String?, limit: Int, filter: String?) -> CapturedAXContext? {
        guard AXPermission.trusted else { return nil }
        let app: NSRunningApplication?
        if let appName, !appName.isEmpty {
            app = BrowserInspector.findRunningBrowserApp(appName) ?? Apps.find(appName)
            guard app != nil else { return nil }
        } else {
            app = nil
        }
        guard let snap = AXSearch.captureTable(of: app, limit: min(max(1, limit), 150), filter: filter) else { return nil }
        let (id, _) = tables.add(snap.entries)
        return CapturedAXContext(
            appName: snap.appName,
            bundleID: snap.bundleID,
            pid: snap.pid,
            tableID: id,
            elements: snap.elements,
            truncated: snap.truncated
        )
    }

    public func captureScreen(
        scope rawScope: String,
        appName: String?,
        maxEdge: Int,
        jpegQuality: Double,
        excludedBundleIDs: [String]
    ) async -> ScreenCaptureOutcome {
        guard ScreenCapturer.hasPermission else {
            return .failed("Screen Recording permission is not granted. Open ctrl Settings → Safety & Permissions to enable Screen Recording.")
        }
        let own = ProcessInfo.processInfo.processIdentifier
        let scope: CaptureScope
        var targetApp: NSRunningApplication? = nil

        if let appName, !appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let found = BrowserInspector.findRunningBrowserApp(appName) ?? Apps.find(appName) else {
                return .failed("Running app '\(appName)' not found.")
            }
            if SafetyGate.isExcluded(bundleID: found.bundleIdentifier, appName: found.localizedName, excludedBundleIDs: excludedBundleIDs) {
                return .failed("App '\(found.localizedName ?? appName)' is in Excluded Apps (never captured).")
            }
            targetApp = found
            scope = .appWindow(pid: found.processIdentifier)
        } else if rawScope.lowercased() == "display" {
            scope = .display(nil)
        } else {
            if let front = Apps.frontmost, front.processIdentifier != own {
                if SafetyGate.isExcluded(bundleID: front.bundleIdentifier, appName: front.localizedName, excludedBundleIDs: excludedBundleIDs) {
                    return .failed("Frontmost app '\(front.localizedName ?? front.bundleIdentifier ?? "excluded")' is in Excluded Apps (never captured).")
                }
                targetApp = front
            }
            scope = .frontmostWindow
        }

        do {
            let res = try await capturer.capture(
                scope: scope,
                maxEdge: max(512, min(maxEdge, 2560)),
                jpegQuality: max(0.3, min(jpegQuality, 0.95)),
                redactSecureFields: true,
                excludedBundleIDs: excludedBundleIDs
            )
            shotCounter += 1
            let shotID = "s\(shotCounter)"
            let capturedWinRect: CGRect? = targetApp.flatMap { app in
                Apps.activeWindowBounds(pid: app.processIdentifier).map { CGRect(x: $0.x, y: $0.y, width: $0.w, height: $0.h) }
            }
            let capturedStack = res.cropped ? [] : Apps.occludingWindowsSnapshot(excludingOwnPID: own)
            let stored = StoredShot(
                id: shotID,
                mapping: res.mapping,
                targetPID: targetApp?.processIdentifier,
                cropped: res.cropped,
                frameHash: res.frameHash,
                appName: targetApp?.localizedName,
                bundleID: targetApp?.bundleIdentifier,
                windowBoundsAtCapture: capturedWinRect,
                windowsAtCapture: capturedStack
            )
            shots.append(stored)
            if shots.count > 6 {
                shots.removeFirst(shots.count - 6)
            }
            return .captured(CapturedScreenContext(
                shotID: shotID,
                jpeg: res.jpeg,
                width: res.width,
                height: res.height,
                frameHash: res.frameHash,
                appName: targetApp?.localizedName,
                bundleID: targetApp?.bundleIdentifier,
                pid: targetApp?.processIdentifier,
                cropped: res.cropped,
                redactedFieldCount: res.redactedFieldCount,
                captureMs: res.captureMs
            ))
        } catch {
            return .failed("\(error)")
        }
    }

    public func inspectPoint(
        shotID: String?,
        x: Double,
        y: Double,
        coordinateSpace: CoordinateSpace
    ) -> PointInspection? {
        let shot = resolveShot(shotID)
        let mapping = shot?.mapping ?? Displays.mapping(for: Displays.main)
        let pt = coordinateSpace == .pixels ? mapping.toGlobal(x, y) : mapping.norm1000ToGlobal(x, y)
        let cgPt = CGPoint(x: pt.x, y: pt.y)

        let own = ProcessInfo.processInfo.processIdentifier
        var ownerName: String? = shot?.appName
        var ownerBundleID: String? = shot?.bundleID
        if let pid = Apps.pidAt(cgPt, excluding: [own]),
           let app = NSRunningApplication(processIdentifier: pid) {
            ownerName = app.localizedName
            ownerBundleID = app.bundleIdentifier
        }

        var elementInfo: AXElementInfo? = nil
        if AXPermission.trusted, let rawNode = AXNode.systemWide.element(at: cgPt) {
            // Blocker #2: Walk up from passive leaf nodes (AXStaticText/AXGroup) to nearest pressable
            // control, and gather enclosing dialog/sheet text + ancestor context just like AXSearch.
            let targetNode = nearestActionableNode(from: rawNode)
            let role = targetNode.role
            let title = targetNode.title.trimmingCharacters(in: .whitespacesAndNewlines)
            var label = targetNode.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if title.isEmpty && label.isEmpty && (AXNode.pressRoles.contains(role) || role == "AXLink" || role == "AXTab") {
                label = targetNode.synthesizedChildLabel()
            }
            let rawValue = (targetNode.isSecure ? nil : targetNode.value)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let leafValue = (rawNode.isSecure ? nil : rawNode.value)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveValue = (rawValue?.isEmpty == false) ? rawValue : ((leafValue?.isEmpty == false) ? leafValue : nil)
            let help = targetNode.string(kAXHelpAttribute)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let (ancestorName, dialogText, layerName) = enclosingContext(for: targetNode)
            let f = targetNode.frame ?? rawNode.frame ?? .zero
            elementInfo = AXElementInfo(
                role: role,
                title: title.isEmpty ? nil : title,
                label: label.isEmpty ? nil : label,
                value: effectiveValue.map { String($0.prefix(120)) },
                x: Int(f.minX),
                y: Int(f.minY),
                w: max(1, Int(f.width)),
                h: max(1, Int(f.height)),
                help: (help?.isEmpty == false) ? help : nil,
                ancestor: ancestorName.isEmpty ? nil : ancestorName,
                dialog: dialogText.isEmpty ? nil : dialogText,
                layer: layerName
            )
        }
        return PointInspection(appName: ownerName, bundleID: ownerBundleID, element: elementInfo)
    }

    private func nearestActionableNode(from leaf: AXNode) -> AXNode {
        let leafRole = leaf.role
        if AXNode.pressRoles.contains(leafRole) || AXNode.textRoles.contains(leafRole) || leafRole == "AXLink" || leafRole == "AXTab" {
            return leaf
        }
        var cur: AXNode? = leaf.parent
        for _ in 0..<6 {
            guard let node = cur else { break }
            let r = node.role
            if r == "AXWindow" || r == "AXApplication" || r == "AXWebArea" { break }
            if AXNode.pressRoles.contains(r) || AXNode.textRoles.contains(r) || r == "AXLink" || r == "AXTab" {
                return node
            }
            cur = node.parent
        }
        return leaf
    }

    private func enclosingContext(for node: AXNode) -> (ancestor: String, dialog: String, layer: String?) {
        var ancestor = ""
        var dialog = ""
        var layer: String? = ElementContext.layer(role: node.role, subrole: node.subrole)
        var cur: AXNode? = node.parent
        for _ in 0..<16 {
            guard let p = cur else { break }
            let role = p.role
            let subrole = p.subrole
            if layer == nil, let l = ElementContext.layer(role: role, subrole: subrole) {
                layer = l
            }
            let own = p.title.isEmpty ? p.label : p.title
            if ancestor.isEmpty {
                let candidate = ElementContext.ancestor(role: role, ownName: own, inherited: "")
                if !candidate.isEmpty { ancestor = candidate }
            }
            if dialog.isEmpty && ElementContext.isDialog(role: role, subrole: subrole, title: own) {
                dialog = ElementContext.dialogText(of: p, title: own)
            }
            if role == "AXApplication" { break }
            cur = p.parent
        }
        return (ancestor, dialog, layer)
    }

    public func pointerAction(
        action: String,
        shotID: String?,
        x: Double,
        y: Double,
        toX: Double?,
        toY: Double?,
        coordinateSpace: CoordinateSpace,
        excludedBundleIDs: [String]
    ) -> ToolExecutionResult {
        guard let shot = resolveShot(shotID) else {
            return ToolExecutionResult(
                ok: false,
                errorCode: "no_screenshot",
                detail: shotID.map { "Unknown shot_id '\($0)'. Call look_at_screen first." } ?? "No screenshot available yet. Call look_at_screen before using pointer coordinates.",
                via: "none"
            )
        }

        // Finding #5: Strictly validate finite, in-bounds coordinates (never silently clamp out-of-range inputs!).
        if let err = validateCoordBounds(x: x, y: y, shot: shot, coordinateSpace: coordinateSpace) {
            return ToolExecutionResult(ok: false, errorCode: "invalid_coordinates", detail: err, via: "none")
        }
        if action.lowercased() == "drag" {
            guard let tx = toX, let ty = toY else {
                return ToolExecutionResult(ok: false, errorCode: "invalid_arguments", detail: "pointer(action=\"drag\") requires to_x and to_y.", via: "none")
            }
            if let err = validateCoordBounds(x: tx, y: ty, shot: shot, coordinateSpace: coordinateSpace) {
                return ToolExecutionResult(ok: false, errorCode: "invalid_coordinates", detail: "Destination \(err)", via: "none")
            }
        }

        // Finding #4: Reject cropped-window pointer actions if the target window moved or resized since capture.
        if !executor.dryRun, shot.cropped, let pid = shot.targetPID, let orig = shot.windowBoundsAtCapture {
            guard let cur = Apps.activeWindowBounds(pid: pid) else {
                return ToolExecutionResult(
                    ok: false,
                    errorCode: "stale_screenshot",
                    detail: "Target window for shot '\(shot.id)' is no longer on screen; call look_at_screen again.",
                    via: "none"
                )
            }
            let drift = max(
                abs(cur.x - Double(orig.origin.x)),
                max(abs(cur.y - Double(orig.origin.y)),
                    max(abs(cur.w - Double(orig.size.width)), abs(cur.h - Double(orig.size.height))))
            )
            if drift > 4.0 {
                return ToolExecutionResult(
                    ok: false,
                    errorCode: "stale_screenshot",
                    detail: "Window moved or resized (\(Int(drift))pt) since shot '\(shot.id)'; call look_at_screen again before clicking.",
                    via: "none"
                )
            }
        }

        let startPt = coordinateSpace == .pixels ? shot.mapping.toGlobal(x, y) : shot.mapping.norm1000ToGlobal(x, y)
        let own = ProcessInfo.processInfo.processIdentifier

        // Finding #1 (full-display occlusion): verify the window currently at startPt still matches the one at capture time.
        if !executor.dryRun, !shot.cropped, !shot.windowsAtCapture.isEmpty {
            let startCG = CGPoint(x: startPt.x, y: startPt.y)
            let capturedPID = shot.windowsAtCapture.first(where: { $0.rect.contains(startCG) })?.pid
            let currentPID = Apps.pidAt(startCG, excluding: [own])
            if currentPID != capturedPID {
                let blocker = currentPID.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName } ?? "another window"
                return ToolExecutionResult(
                    ok: false,
                    errorCode: "click_occluded",
                    detail: "Refused \(action) at (\(Int(startPt.x)),\(Int(startPt.y))): display region changed/covered by \(blocker) since shot '\(shot.id)'. Call look_at_screen again.",
                    via: "window-stack-guard"
                )
            }
        }

        if !executor.dryRun,
           let pid = Apps.pidAt(CGPoint(x: startPt.x, y: startPt.y), excluding: [own]),
           let app = NSRunningApplication(processIdentifier: pid),
           SafetyGate.isExcluded(bundleID: app.bundleIdentifier, appName: app.localizedName, excludedBundleIDs: excludedBundleIDs) {
            return ToolExecutionResult(
                ok: false,
                errorCode: "safety_denied",
                detail: "Refused pointer action: window at target point belongs to Excluded App '\(app.localizedName ?? app.bundleIdentifier ?? "excluded")'.",
                via: "none"
            )
        }

        let guardPID: pid_t? = shot.cropped ? shot.targetPID : nil
        switch action.lowercased() {
        case "click":
            return coordinateSpace == .pixels
                ? executor.clickPixel(px: x, py: y, button: .left, count: 1, mapping: shot.mapping, targetPID: guardPID)
                : executor.clickNorm1000(nx: x, ny: y, button: .left, count: 1, mapping: shot.mapping, targetPID: guardPID)
        case "double_click":
            return coordinateSpace == .pixels
                ? executor.clickPixel(px: x, py: y, button: .left, count: 2, mapping: shot.mapping, targetPID: guardPID)
                : executor.clickNorm1000(nx: x, ny: y, button: .left, count: 2, mapping: shot.mapping, targetPID: guardPID)
        case "right_click":
            return coordinateSpace == .pixels
                ? executor.clickPixel(px: x, py: y, button: .right, count: 1, mapping: shot.mapping, targetPID: guardPID)
                : executor.clickNorm1000(nx: x, ny: y, button: .right, count: 1, mapping: shot.mapping, targetPID: guardPID)
        case "drag":
            guard let tx = toX, let ty = toY else {
                return ToolExecutionResult(ok: false, errorCode: "invalid_arguments", detail: "pointer(action=\"drag\") requires to_x and to_y.", via: "none")
            }
            let endPt = coordinateSpace == .pixels ? shot.mapping.toGlobal(tx, ty) : shot.mapping.norm1000ToGlobal(tx, ty)
            if !executor.dryRun, !shot.cropped, !shot.windowsAtCapture.isEmpty {
                let endCG = CGPoint(x: endPt.x, y: endPt.y)
                let capturedPID = shot.windowsAtCapture.first(where: { $0.rect.contains(endCG) })?.pid
                let currentPID = Apps.pidAt(endCG, excluding: [own])
                if currentPID != capturedPID {
                    let blocker = currentPID.flatMap { NSRunningApplication(processIdentifier: $0)?.localizedName } ?? "another window"
                    return ToolExecutionResult(
                        ok: false,
                        errorCode: "click_occluded",
                        detail: "Refused drag destination (\(Int(endPt.x)),\(Int(endPt.y))): covered by \(blocker) since shot '\(shot.id)'.",
                        via: "window-stack-guard"
                    )
                }
            }
            if !executor.dryRun,
               let pid = Apps.pidAt(CGPoint(x: endPt.x, y: endPt.y), excluding: [own]),
               let app = NSRunningApplication(processIdentifier: pid),
               SafetyGate.isExcluded(bundleID: app.bundleIdentifier, appName: app.localizedName, excludedBundleIDs: excludedBundleIDs) {
                return ToolExecutionResult(
                    ok: false,
                    errorCode: "safety_denied",
                    detail: "Refused drag: destination belongs to Excluded App '\(app.localizedName ?? app.bundleIdentifier ?? "excluded")'.",
                    via: "none"
                )
            }
            return coordinateSpace == .pixels
                ? executor.dragPixel(from: (x, y), to: (tx, ty), mapping: shot.mapping, targetPID: guardPID)
                : executor.dragNorm1000(from: (x, y), to: (tx, ty), mapping: shot.mapping, targetPID: guardPID)
        default:
            return ToolExecutionResult(ok: false, errorCode: "invalid_arguments", detail: "Unknown pointer action '\(action)'; expected click, double_click, right_click, or drag.", via: "none")
        }
    }

    private func validateCoordBounds(x: Double, y: Double, shot: StoredShot, coordinateSpace: CoordinateSpace) -> String? {
        guard x.isFinite, y.isFinite else {
            return "coordinates must be finite numbers."
        }
        switch coordinateSpace {
        case .norm1000:
            guard (0.0...1000.0).contains(x), (0.0...1000.0).contains(y) else {
                return "norm1000 coordinates (\(x), \(y)) are out of range 0...1000."
            }
        case .pixels:
            let maxX = Double(shot.mapping.shotW)
            let maxY = Double(shot.mapping.shotH)
            guard (0.0...maxX).contains(x), (0.0...maxY).contains(y) else {
                return "pixel coordinates (\(x), \(y)) are out of range 0...\(shot.mapping.shotW) x 0...\(shot.mapping.shotH)."
            }
        }
        return nil
    }

    private func resolveShot(_ shotID: String?) -> StoredShot? {
        if let id = shotID?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            return shots.last(where: { $0.id == id })
        }
        return shots.last
    }

    public func lookupElement(tableID: String, elementID: Int) -> AXElementInfo? {
        tables.lookup(table: tableID, n: elementID)?.info
    }

    public func axPress(tableID: String, elementID: Int) -> ToolExecutionResult {
        guard let entry = tables.lookup(table: tableID, n: elementID) else {
            return ToolExecutionResult(
                ok: false,
                errorCode: "stale_target",
                detail: "Unknown table_id '\(tableID)' or element #\(elementID)",
                via: "none"
            )
        }
        return executor.axPress(entry: entry)
    }

    public func axSetValue(tableID: String, elementID: Int, text: String, submit: Bool, mode: String = "replace") -> ToolExecutionResult {
        guard let entry = tables.lookup(table: tableID, n: elementID) else {
            return ToolExecutionResult(
                ok: false,
                errorCode: "stale_target",
                detail: "Unknown table_id '\(tableID)' or element #\(elementID)",
                via: "none"
            )
        }
        return executor.axSetValue(entry: entry, text: text, submit: submit, mode: mode)
    }

    public func keyChord(_ combo: String, repeatCount: Int = 1) -> ToolExecutionResult {
        executor.keyChord(combo, repeatCount: repeatCount)
    }
    public func typeText(_ text: String) -> ToolExecutionResult { executor.typeText(text) }
    public func openApp(_ name: String) -> ToolExecutionResult { executor.openApp(name) }
    public func openURL(_ url: String) -> ToolExecutionResult { executor.openURL(url) }
    public func queryApp(_ app: String) -> AppQueryResult { AppQuery.query(app: app) }
    public func readClipboard() -> ToolExecutionResult { executor.readClipboard() }
    public func setClipboard(_ text: String) -> ToolExecutionResult { executor.setClipboard(text) }

    public func scrollAtPointer(dyPx: Int) -> ToolExecutionResult {
        let p = Displays.pointer
        let display = Displays.containing(p) ?? Displays.main
        let mapping = Displays.mapping(for: display)
        let norm = mapping.globalToNorm1000(Double(p.x), Double(p.y)) ?? (500, 500)
        return executor.scrollNorm1000(nx: Double(norm.x), ny: Double(norm.y), dxPx: 0, dyPx: dyPx, mapping: mapping)
    }

    /// Responsively measures the active scrollable viewport height (`AXScrollArea`/`AXWebArea` under pointer,
    /// else frontmost window height, else active display height) and scrolls `fraction` (default 85%) of it.
    /// If the pointer is parked outside the frontmost app's windows, scrolls at the center of the frontmost window.
    public func scrollPage(direction: Int, fraction: Double, pages: Int) -> ToolExecutionResult {
        let pointer = Displays.pointer
        var targetPoint = pointer
        var viewportHeight: Double?

        // 1. Check if pointer sits over a scrollable AX container; walk up to AXScrollArea/AXWebArea/AXWindow.
        if AXPermission.trusted, let hit = AXNode.systemWide.element(at: pointer) {
            var cur: AXNode? = hit
            for _ in 0..<16 {
                guard let node = cur else { break }
                let role = node.role
                if (role == "AXScrollArea" || role == "AXWebArea" || role == "AXOutline" || role == "AXTable"),
                   let f = node.frame, f.height >= 120 {
                    viewportHeight = Double(f.height)
                    break
                }
                if role == "AXWindow", let f = node.frame, f.height >= 120 {
                    viewportHeight = Double(f.height)
                    break
                }
                if role == "AXApplication" { break }
                cur = node.parent
            }
        }

        // 2. If pointer wasn't over a frontmost window (or no AX hit), measure the frontmost app's main window.
        if let front = Apps.frontmost {
            let bounds = Apps.windowBounds(pid: front.processIdentifier)
            let pointerInFront = bounds.first {
                Double(pointer.x) >= $0.x && Double(pointer.x) <= $0.x + $0.w &&
                Double(pointer.y) >= $0.y && Double(pointer.y) <= $0.y + $0.h
            }
            if let win = pointerInFront {
                if viewportHeight == nil && win.h >= 120 {
                    viewportHeight = win.h
                }
            } else if let primary = bounds.first, primary.h >= 120 {
                // Pointer parked elsewhere (e.g. second monitor or desktop): target center of frontmost window!
                targetPoint = CGPoint(x: primary.x + primary.w / 2, y: primary.y + primary.h / 2)
                viewportHeight = primary.h
            }
        }

        let display = Displays.containing(targetPoint) ?? Displays.main
        let effectiveHeight = viewportHeight ?? display.heightPt
        let clampedFraction = min(max(fraction, 0.25), 1.0)
        let magnitude = min(max(Int((effectiveHeight * clampedFraction).rounded()), 160), 2400)
        let dyPx = (direction >= 0 ? 1 : -1) * magnitude
        let mapping = Displays.mapping(for: display)
        let norm = mapping.globalToNorm1000(Double(targetPoint.x), Double(targetPoint.y)) ?? (500, 500)

        let repeatCount = min(max(1, pages), 20)
        var last = ToolExecutionResult(ok: true, detail: "Scrolled", via: "hid-events")
        for i in 0..<repeatCount {
            last = executor.scrollNorm1000(nx: Double(norm.x), ny: Double(norm.y), dxPx: 0, dyPx: dyPx, mapping: mapping)
            if !last.ok { return last }
            if i + 1 < repeatCount { usleep(25_000) }
        }
        return last
    }

    public func listMenuItems(appName: String?, filter: String?, limit: Int) -> (appName: String, items: [MenuItemInfo], truncated: Bool)? {
        let app: NSRunningApplication?
        if let appName, !appName.isEmpty {
            app = Apps.find(appName)
            guard app != nil else { return nil }
        } else {
            app = nil
        }
        guard let res = MenuBarInspector.listItems(of: app, filter: filter, limit: limit) else { return nil }
        return (res.appName, res.items, res.truncated)
    }

    public func clickMenuItem(appName: String?, path: String) -> ToolExecutionResult {
        let app: NSRunningApplication?
        if let appName, !appName.isEmpty {
            app = Apps.find(appName)
            guard app != nil else {
                return ToolExecutionResult(ok: false, errorCode: "app_not_found", detail: "Running app '\(appName)' not found.", via: "none")
            }
        } else {
            app = nil
        }
        return MenuBarInspector.clickItem(of: app, path: path, dryRun: executor.dryRun)
    }

    public func listWindows(appName: String?, excludedBundleIDs: [String]) -> [WindowInfo] {
        WindowInspector.listWindows(appName: appName, excludedBundleIDs: excludedBundleIDs)
    }

    public func focusWindow(appName: String, titleContains: String) -> ToolExecutionResult {
        WindowInspector.focusWindow(appName: appName, titleContains: titleContains, dryRun: executor.dryRun)
    }

    public func browserAction(action: String, app: String?, tabIndex: Int?, titleContains: String?, filter: String?) -> BrowserActionResult {
        switch action.lowercased() {
        case "tabs":
            return BrowserInspector.listTabs(app: app)
        case "switch_tab":
            return BrowserInspector.switchTab(app: app, tabIndex: tabIndex, titleContains: titleContains, dryRun: executor.dryRun)
        case "close_tab":
            return BrowserInspector.closeTab(app: app, tabIndex: tabIndex, titleContains: titleContains, dryRun: executor.dryRun)
        case "read_page":
            return BrowserInspector.readPage(app: app, filter: filter)
        default:
            return BrowserActionResult(ok: false, app: app ?? "frontmost", output: "", error: "Unknown browser action '\(action)'; expected tabs, switch_tab, close_tab, or read_page.")
        }
    }

    public func runningAppNames(excluding excludedBundleIDs: [String]) -> [String] {
        let own = ProcessInfo.processInfo.processIdentifier
        var seen = Set<String>()
        var names: [String] = []
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular && app.processIdentifier != own {
            guard let name = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { continue }
            if SafetyGate.isExcluded(bundleID: app.bundleIdentifier, appName: name, excludedBundleIDs: excludedBundleIDs) {
                continue
            }
            if seen.insert(name.lowercased()).inserted {
                names.append(name)
            }
        }
        return names.sorted()
    }

    /// Refreshes LRU recency of a reused `shotID` so it is never evicted while still referenced by Zone 2.
    /// Returns `false` if the shot was already evicted and a fresh capture must be attached instead.
    public func touchShot(id: String) -> Bool {
        guard let idx = shots.lastIndex(where: { $0.id == id }) else { return false }
        let entry = shots.remove(at: idx)
        shots.append(entry)
        return true
    }

    public func resetCancellation() {
        executor.resetCancellation()
    }

    public func releaseHeldInput() {
        executor.cancelActiveActions()
        executor.releaseAll()
    }
}

// MARK: - Turn Lifecycle Types

public enum TurnEvent: Sendable {
    case status(String)
    /// Emitted when a step runs with `enable_thinking: true` (e.g. stuck recovery, escalation, or Always On).
    case reasoning(status: String)
    case textDelta(String)
    case toolStarted(name: String, args: String)
    case toolFinished(name: String, ok: Bool, detail: String)
}

public struct RecordedToolInvocation: Codable, Equatable, Sendable {
    public var name: String
    public var rawArguments: String
    public var ok: Bool
    public var detail: String
    public var gatedBySafety: Bool

    public init(name: String, rawArguments: String, ok: Bool, detail: String, gatedBySafety: Bool = false) {
        self.name = name
        self.rawArguments = rawArguments
        self.ok = ok
        self.detail = detail
        self.gatedBySafety = gatedBySafety
    }
}

public enum TurnStatus: String, Codable, Equatable, Sendable {
    case completed
    /// `live-mic` utterance classified as background audio / not addressed to `ctrl` (zero tools, zero output, rolled back from Zone 2).
    case ignored
    case tier0Executed = "tier0"
    case cancelled
    case stuckAborted = "stuck"
    case limitReached = "limit_reached"
    case failed
}

public struct TurnResult: Sendable {
    public var traceID: String
    public var status: TurnStatus
    public var answerText: String
    public var speakText: String
    public var printText: String
    public var toolInvocations: [RecordedToolInvocation]
    public var steps: Int
    public var promptTokens: Int
    public var cachedTokens: Int
    public var completionTokens: Int
    public var firstTTFTMs: Double?
    public var totalMs: Double
    public var error: String?
    public var hadPreToolNarration: Bool

    public init(
        traceID: String,
        status: TurnStatus,
        answerText: String,
        speakText: String = "",
        printText: String = "",
        toolInvocations: [RecordedToolInvocation],
        steps: Int,
        promptTokens: Int,
        cachedTokens: Int,
        completionTokens: Int,
        firstTTFTMs: Double?,
        totalMs: Double,
        error: String?,
        hadPreToolNarration: Bool
    ) {
        self.traceID = traceID
        self.status = status
        self.answerText = answerText
        self.speakText = speakText
        self.printText = printText
        self.toolInvocations = toolInvocations
        self.steps = steps
        self.promptTokens = promptTokens
        self.cachedTokens = cachedTokens
        self.completionTokens = completionTokens
        self.firstTTFTMs = firstTTFTMs
        self.totalMs = totalMs
        self.error = error
        self.hadPreToolNarration = hadPreToolNarration
    }
}

public enum CompactionError: Error, CustomStringConvertible, Sendable {
    case invalidJSON(String)

    public var description: String {
        switch self {
        case .invalidJSON(let detail): return "Compaction reflection returned invalid JSON: \(detail)"
        }
    }
}

public struct CompactionResult: Equatable, Sendable {
    public var oldThreadID: String
    public var newThreadID: String
    public var threadSummary: String
    public var episodicEntriesInserted: Int
    public var hotwordsLearned: Int
    public var skillsUpdated: Int
}

public struct AgentLimits: Sendable {
    public var maxSteps: Int
    public var maxToolCalls: Int
    public var wallClockTimeoutSeconds: TimeInterval
    public var maxRepeatedIdenticalCalls: Int
    /// Hard prompt-token ceiling triggering automatic in-turn compaction before exceeding the model's context window.
    public var maxContextPromptTokens: Int

    public init(
        maxSteps: Int = 40,
        maxToolCalls: Int = 80,
        wallClockTimeoutSeconds: TimeInterval = 180,
        maxRepeatedIdenticalCalls: Int = 3,
        maxContextPromptTokens: Int = 96_000
    ) {
        self.maxSteps = maxSteps
        self.maxToolCalls = maxToolCalls
        self.wallClockTimeoutSeconds = wallClockTimeoutSeconds
        self.maxRepeatedIdenticalCalls = maxRepeatedIdenticalCalls
        self.maxContextPromptTokens = maxContextPromptTokens
    }
}

// MARK: - Serialized TurnCoordinator Actor

/// Strictly serialized coordinator owning the active append-only `ThreadSession`, Tier 0 matcher,
/// bounded Tier 1 tool loop, real-frontmost-app `SafetyGate`, focus-drift guard, active wall-clock
/// cancellation, `Esc Esc` killswitch hook, and SQLite trace recording.
public actor TurnCoordinator {
    public let inference: InferenceBackend
    public let environment: DesktopEnvironment
    public let store: CtrlStore
    public let skillStore: SkillStore
    public let tools: [ToolDefinition]
    public let limits: AgentLimits

    public private(set) var config: CtrlConfig
    public private(set) var thread: ThreadSession
    private let systemPrompt: String
    private let compactionPrompt: String?
    private let inventory: SystemInventory?
    private var skillsIndexSnapshot: [SkillMetadata] = []
    private var loadedSkillsInThread: Set<String> = []

    // Explicit FIFO turn serialization (Swift actors are reentrant across `await`!).
    private var turnInProgress = false
    private var turnWaiters: [CheckedContinuation<Bool, Never>] = []
    private var activeWorkTask: Task<TurnResult, Never>?
    private var cancelReason: String?
    /// Maps active (uncompacted) Zone 2 screenshot luma frame hashes -> `shotID` so unchanged
    /// frames reuse the already-cached image in Zone 2 (~240 ms TTFT) instead of re-uploading JPEG bytes.
    private var activeShotsByHash: [String: String] = [:]
    private var userTurnsInThread: Int = 0
    private var lastPromptTokens: Int = 0

    public var needsIdleCompaction: Bool {
        userTurnsInThread >= 6 || lastPromptTokens >= 16_000 || thread.screenshotCount >= 3
    }

    public init(
        inference: InferenceBackend,
        environment: DesktopEnvironment,
        store: CtrlStore,
        skillStore: SkillStore = SkillStore(),
        config: CtrlConfig = CtrlConfig(),
        systemPrompt: String,
        compactionPrompt: String? = nil,
        inventory: SystemInventory? = nil,
        tools: [ToolDefinition] = ToolRegistry.tier1Tools,
        limits: AgentLimits = AgentLimits()
    ) throws {
        self.inference = inference
        self.environment = environment
        self.store = store
        self.skillStore = skillStore
        self.config = config
        self.systemPrompt = systemPrompt
        self.compactionPrompt = compactionPrompt
        self.inventory = inventory
        self.tools = tools.sorted { $0.name < $1.name }
        self.limits = limits

        // Fail loudly on database read errors instead of silently treating a broken DB as "no rules".
        let profile = try store.loadProfile()
        let globalRules = try store.listAppRules(globalOnly: true).map(\.ruleText)
        let scan = skillStore.listIndex()
        for diag in scan.diagnostics {
            CtrlLogger.shared.warn("skills", diag)
        }
        self.skillsIndexSnapshot = scan.skills
        let session = ThreadSession(
            systemPrompt: systemPrompt,
            profileText: profile,
            inventory: inventory,
            skillsIndex: scan.skills,
            globalRules: globalRules,
            ttsEnabled: config.ttsEnabled
        )
        self.thread = session
        self.activeShotsByHash.removeAll()
        try store.ensureThread(id: session.id)
        // Backfill any prior unindexed threads into history_fts so previous sessions are immediately searchable.
        _ = try store.indexUnindexedThreads(excludingThreadID: session.id)
    }

    public func updateConfig(_ newConfig: CtrlConfig) {
        self.config = newConfig
    }

    /// Cancels the active turn immediately and releases held OS keys/mouse buttons.
    /// Wired to user takeover and Tier 0 `"stop"`.
    public func cancelCurrentTurn(reason: String = "cancelled by user") async {
        cancelReason = reason
        activeWorkTask?.cancel()
        await environment.releaseHeldInput()
    }

    /// B3: Cancels the active turn AND flushes every queued turn waiting for a slot so nothing
    /// runs after `Esc Esc` kill switch or app shutdown.
    public func cancelAllTurns(reason: String = "Esc Esc kill switch") async {
        cancelReason = reason
        let queued = turnWaiters
        turnWaiters.removeAll()
        for waiter in queued {
            waiter.resume(returning: false)
        }
        activeWorkTask?.cancel()
        await environment.releaseHeldInput()
    }

    /// Deterministically indexes the active thread into `history_fts` if it has recorded traces.
    /// Fast, offline-safe hook for app shutdown and thread resets.
    @discardableResult
    public func indexActiveThreadForHistory() throws -> Bool {
        try store.indexThreadIfNeeded(threadID: thread.id)
    }

    /// Starts a fresh append-only thread (indexing the outgoing thread and reloading profile/rules into Zone 1).
    /// Throws `CancellationError` if cancelled while waiting for a turn slot so callers never falsely report a new thread.
    public func resetThread() async throws {
        guard await acquireTurnSlot() else { throw CancellationError() }
        defer { releaseTurnSlot() }
        try resetThreadLocked()
    }

    private func resetThreadLocked() throws {
        let previousThreadID = thread.id
        _ = try store.indexThreadIfNeeded(threadID: previousThreadID)
        let profile = try store.loadProfile()
        let globalRules = try store.listAppRules(globalOnly: true).map(\.ruleText)
        let scan = skillStore.listIndex()
        for diag in scan.diagnostics {
            CtrlLogger.shared.warn("skills", diag)
        }
        self.skillsIndexSnapshot = scan.skills
        self.loadedSkillsInThread.removeAll()
        let session = ThreadSession(
            systemPrompt: systemPrompt,
            profileText: profile,
            inventory: inventory,
            skillsIndex: scan.skills,
            globalRules: globalRules,
            ttsEnabled: config.ttsEnabled
        )
        self.thread = session
        self.activeShotsByHash.removeAll()
        self.userTurnsInThread = 0
        self.lastPromptTokens = 0
        try store.ensureThread(id: session.id)
    }

    private struct CompactionPayload: Decodable {
        struct EpisodicEntry: Decodable {
            let summary: String
            let apps: [String]?
            let tags: [String]?
        }
        struct LearnedHotword: Decodable {
            let term: String
            let heard_as: String?
        }
        struct SkillUpdate: Decodable {
            let name: String
            let description: String?
            let category: String?
            let bundle_ids: [String]?
            let notes: [String]
        }
        let thread_summary: String
        let episodic_entries: [EpisodicEntry]?
        let learned_hotwords: [LearnedHotword]?
        let skill_updates: [SkillUpdate]?
    }

    /// Phase 4 in-thread tail compaction and reflection:
    /// Appends `compact_and_reflect.md` to the currently cached thread without mutating `thread`
    /// until the response completes cleanly, so cancellation mid-flight leaves live KV cache intact.
    @discardableResult
    public func compactAndReflect(
        reflectionPrompt: String? = nil,
        warmNewThread: Bool = true
    ) async throws -> CompactionResult? {
        guard await acquireTurnSlot() else { throw CancellationError() }
        defer { releaseTurnSlot() }
        return try await performCompactionLocked(reflectionPrompt: reflectionPrompt, warmNewThread: warmNewThread)
    }

    private func performCompactionLocked(
        reflectionPrompt: String?,
        warmNewThread: Bool
    ) async throws -> CompactionResult? {
        guard userTurnsInThread > 0 else { return nil }

        let promptText: String
        if let explicit = reflectionPrompt ?? compactionPrompt {
            promptText = explicit
        } else {
            promptText = try PromptLoader.load("compact_and_reflect.md")
        }

        // #18: Keep the exact same `tools` list as normal turns so `sfnx` reuses 95%+ of the cached Zone 0 + Zone 2 prefix!
        // #17: Raise compaction cap to 2048 tokens and explicitly handle `finish_reason == "length"` or stray tool calls with a retry.
        var reflectionMessages = thread.fullMessages + [.userText(promptText)]
        let opts = ChatRequestOptions(
            model: config.modelID,
            enableThinking: false,
            maxTokens: 2048,
            temperature: 0.0,
            timeoutSeconds: config.visionTimeoutSeconds
        )
        var resp = try await collectStream(messages: reflectionMessages, options: opts, onEvent: nil)
        try Task.checkCancellation()

        if resp.finishReason == "length" || !resp.toolCalls.isEmpty {
            let retryPrompt = resp.finishReason == "length"
                ? "Your previous compaction JSON was truncated at max_tokens. Return a tighter, shorter valid JSON object (keep thread_summary under 150 words and at most 3 episodic_entries, no tool calls)."
                : "Do not call any tools during compaction. Return ONLY the single valid JSON reflection object."
            reflectionMessages.append(.assistant(content: resp.toolCalls.isEmpty ? resp.content : nil, toolCalls: resp.toolCalls))
            for tc in resp.toolCalls {
                reflectionMessages.append(.tool(callID: tc.id, name: tc.name, content: "{\"ok\":false,\"error\":\"tools_disabled_during_compaction\"}"))
            }
            reflectionMessages.append(.userText(retryPrompt))
            resp = try await collectStream(messages: reflectionMessages, options: opts, onEvent: nil)
            try Task.checkCancellation()
            if resp.finishReason == "length" {
                throw CompactionError.invalidJSON("reflection truncated at max_tokens (finish_reason=length)")
            }
            if !resp.toolCalls.isEmpty {
                throw CompactionError.invalidJSON("reflection returned tool calls instead of JSON")
            }
        }

        let payload = try Self.decodeCompactionPayload(resp.content)
        let oldThreadID = thread.id
        let now = Date().timeIntervalSince1970

        var entries: [HistoryEntryRecord] = (payload.episodic_entries ?? []).compactMap { item in
            let summary = item.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !summary.isEmpty else { return nil }
            let apps = (item.apps ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: ", ")
            let tags = (item.tags ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: ", ")
            return HistoryEntryRecord(summary: summary, apps: apps, tags: tags, threadID: oldThreadID, createdAt: now)
        }
        let cleanSummary = payload.thread_summary.trimmingCharacters(in: .whitespacesAndNewlines)
        if entries.isEmpty && !cleanSummary.isEmpty {
            entries.append(HistoryEntryRecord(summary: cleanSummary, apps: "", tags: "session", threadID: oldThreadID, createdAt: now))
        }

        let isDryRun = await environment.isDryRun
        let profile = try store.loadProfile()
        let globalRules = try store.listAppRules(globalOnly: true).map(\.ruleText)
        let currentScan = skillStore.listIndex()
        for diag in currentScan.diagnostics {
            CtrlLogger.shared.warn("skills", diag)
        }

        // Pre-validate candidate skill updates and compute the anticipated Zone 1 index before warming,
        // so cancellation mid-flight leaves both disk and SQLite 100% untouched.
        struct PreparedSkillUpdate {
            let name: String
            let description: String
            let category: SkillCategory?
            let bundleIDs: [String]
            let notes: [String]
        }
        var preparedUpdates: [PreparedSkillUpdate] = []
        var previewSkillsByName = Dictionary(uniqueKeysWithValues: currentScan.skills.map { ($0.name, $0) })
        for upd in payload.skill_updates ?? [] {
            let notes = upd.notes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard !notes.isEmpty else { continue }
            let slug: String
            do {
                slug = try SkillStore.validateSlug(upd.name)
            } catch {
                CtrlLogger.shared.warn("compaction", "Skipping invalid skill_update name '\(upd.name)': \(error)")
                continue
            }
            let rawBundles = (upd.bundle_ids ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if let excluded = rawBundles.first(where: { SafetyGate.isExcluded(bundleID: $0, appName: nil, excludedBundleIDs: config.excludedBundleIDs) }) {
                CtrlLogger.shared.warn("compaction", "Skipping skill_update '\(slug)' targeting Excluded App '\(excluded)'.")
                continue
            }
            let parsedCategory = upd.category.flatMap { SkillCategory(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
            let fallbackDesc = previewSkillsByName[slug]?.description
                ?? upd.description?.trimmingCharacters(in: .whitespacesAndNewlines)
                ?? "Learned notes for \(slug)."
            let validDesc: String
            do {
                validDesc = try SkillStore.validateDescription(fallbackDesc)
            } catch {
                CtrlLogger.shared.warn("compaction", "Skipping skill_update '\(slug)' with invalid description: \(error)")
                continue
            }
            preparedUpdates.append(PreparedSkillUpdate(
                name: slug,
                description: validDesc,
                category: parsedCategory,
                bundleIDs: rawBundles,
                notes: notes
            ))
            if let existing = previewSkillsByName[slug] {
                var merged = existing
                let combined = Array(Set(existing.bundleIDs + rawBundles)).sorted()
                merged.bundleIDs = combined
                previewSkillsByName[slug] = merged
            } else {
                previewSkillsByName[slug] = SkillMetadata(
                    name: slug,
                    description: validDesc,
                    category: parsedCategory ?? (!rawBundles.isEmpty ? .app : .preference),
                    bundleIDs: rawBundles
                )
            }
        }

        let previewIndex = previewSkillsByName.values.sorted { $0.name < $1.name }
        var newSession = ThreadSession(
            systemPrompt: systemPrompt,
            profileText: profile,
            inventory: inventory,
            skillsIndex: isDryRun ? currentScan.skills : previewIndex,
            globalRules: globalRules,
            ttsEnabled: config.ttsEnabled
        )

        // Run optional warm-up BEFORE committing to SQLite/skills or swapping `thread`, so cancellation
        // mid-flight leaves disk, SQLite, and the live thread's KV cache 100% untouched.
        if warmNewThread {
            let seedMessages = newSession.fullMessages + [
                .userText(
                    cleanSummary.isEmpty
                        ? newSession.warmupPrompt
                        : "Context compacted. Continuity summary from earlier in this session:\n\(cleanSummary)\n\nReply with \(newSession.silentSeedReply)."
                ),
            ]
            let warmThink = (config.thinkingMode == .on)
            let warmOpts = ChatRequestOptions(
                model: config.modelID,
                enableThinking: warmThink,
                maxTokens: warmThink ? 96 : 32,
                temperature: 0.0,
                timeoutSeconds: config.actionTimeoutSeconds
            )
            let warmResp = try await collectStream(messages: seedMessages, options: warmOpts, onEvent: nil)
            try Task.checkCancellation()
            let seedReply = (try? StructuredReply.parse(warmResp.content, ttsEnabled: config.ttsEnabled)) != nil
                ? warmResp.content.trimmingCharacters(in: .whitespacesAndNewlines)
                : newSession.silentSeedReply
            newSession.appendCompactionSeed(
                summary: cleanSummary,
                replyText: seedReply
            )
        } else if !cleanSummary.isEmpty {
            newSession.appendCompactionSeed(summary: cleanSummary, replyText: newSession.silentSeedReply)
        }

        var learnedHotwords = 0
        var updatedSkills = 0
        if !isDryRun {
            try store.replaceHistoryForThread(
                threadID: oldThreadID,
                entries: entries,
                threadSummary: cleanSummary.isEmpty ? nil : cleanSummary,
                summarySource: "reflected",
                indexedTraceCount: userTurnsInThread
            )
            for hw in payload.learned_hotwords ?? [] {
                let term = hw.term.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !term.isEmpty else { continue }
                try store.upsertHotword(term: term, source: "learned_stt", pinned: false)
                learnedHotwords += 1
            }
            for upd in preparedUpdates {
                do {
                    if try skillStore.mergeCompactionNotes(
                        name: upd.name,
                        description: upd.description,
                        category: upd.category,
                        bundleIDs: upd.bundleIDs,
                        notes: upd.notes,
                        excludedBundleIDs: config.excludedBundleIDs
                    ) != nil {
                        updatedSkills += 1
                    }
                } catch {
                    CtrlLogger.shared.warn("compaction", "Failed to merge skill_update '\(upd.name)': \(error)")
                }
            }
            try store.ensureThread(id: newSession.id)
        }

        let refreshedScan = skillStore.listIndex()
        self.skillsIndexSnapshot = refreshedScan.skills
        self.loadedSkillsInThread.removeAll()
        self.thread = newSession
        self.activeShotsByHash.removeAll()
        self.userTurnsInThread = 0
        self.lastPromptTokens = 0
        return CompactionResult(
            oldThreadID: oldThreadID,
            newThreadID: newSession.id,
            threadSummary: cleanSummary,
            episodicEntriesInserted: entries.count,
            hotwordsLearned: learnedHotwords,
            skillsUpdated: updatedSkills
        )
    }

    private static func decodeCompactionPayload(_ rawContent: String) throws -> CompactionPayload {
        var trimmed = rawContent.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("```") {
            let lines = trimmed.components(separatedBy: .newlines)
            if lines.count >= 2 {
                let inner = lines.dropFirst().drop(while: { _ in false })
                let withoutClosing = inner.last?.trimmingCharacters(in: .whitespacesAndNewlines) == "```"
                    ? Array(inner.dropLast())
                    : Array(inner)
                trimmed = withoutClosing.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        guard let data = trimmed.data(using: .utf8), !data.isEmpty else {
            throw CompactionError.invalidJSON("empty reflection response")
        }
        do {
            return try JSONDecoder().decode(CompactionPayload.self, from: data)
        } catch {
            throw CompactionError.invalidJSON("\(error)")
        }
    }

    /// Real-root prefix pre-warm: sends a tiny seed exchange and keeps it at the root of `thread`
    /// so the first real user turn strictly extends the already-cached prefix on `sfnx`.
    @discardableResult
    public func warmUpThread() async throws -> ChatResponse {
        guard await acquireTurnSlot() else { throw CancellationError() }
        defer { releaseTurnSlot() }
        let seedMessages = thread.fullMessages + [.userText(thread.warmupPrompt)]
        let warmThink = (config.thinkingMode == .on)
        let opts = ChatRequestOptions(
            model: config.modelID,
            enableThinking: warmThink,
            maxTokens: warmThink ? 96 : 32,
            temperature: 0.0,
            timeoutSeconds: config.actionTimeoutSeconds
        )
        let resp = try await collectStream(messages: seedMessages, options: opts, onEvent: nil)
        let seedReply = (try? StructuredReply.parse(resp.content, ttsEnabled: config.ttsEnabled)) != nil
            ? resp.content.trimmingCharacters(in: .whitespacesAndNewlines)
            : thread.silentSeedReply
        thread.appendWarmupExchange(replyText: seedReply)
        return resp
    }

    /// Runs one user request strictly serialized against other turns, with active wall-clock
    /// timeout enforcement across streaming and tool calls.
    public func runTurn(
        userText: String,
        captureAX: Bool = true,
        inputSource: TurnInputSource = .commandBar,
        onEvent: (@Sendable (TurnEvent) -> Void)? = nil
    ) async -> TurnResult {
        // Tier 0 `"stop"` / `"cancel"` preempts any running turn immediately without waiting in the queue!
        if Tier0Matcher.match(userText) == .cancel {
            await cancelCurrentTurn(reason: "Tier 0 stop command")
            let traceID = Self.newTraceID()
            recordTraceSafe(
                traceID: traceID, userText: userText, frontApp: nil,
                promptTokens: 0, cachedTokens: 0, completionTokens: 0,
                ttftMs: 0, totalMs: 0,
                toolInvocations: [RecordedToolInvocation(name: "tier0", rawArguments: userText, ok: true, detail: "Stopped.")],
                status: .cancelled, error: nil
            )
            return TurnResult(
                traceID: traceID, status: .cancelled, answerText: "Stopped.",
                toolInvocations: [RecordedToolInvocation(name: "tier0", rawArguments: userText, ok: true, detail: "Stopped.")],
                steps: 0, promptTokens: 0, cachedTokens: 0,
                completionTokens: 0, firstTTFTMs: 0, totalMs: 0, error: nil, hadPreToolNarration: false
            )
        }

        let acquired = await acquireTurnSlot()
        guard acquired else {
            let traceID = Self.newTraceID()
            let reason = cancelReason ?? "cancelled while queued"
            recordTraceSafe(
                traceID: traceID, userText: userText, frontApp: nil,
                promptTokens: 0, cachedTokens: 0, completionTokens: 0,
                ttftMs: 0, totalMs: 0, toolInvocations: [],
                status: .cancelled, error: reason
            )
            return TurnResult(
                traceID: traceID, status: .cancelled, answerText: "",
                toolInvocations: [], steps: 0,
                promptTokens: 0, cachedTokens: 0, completionTokens: 0,
                firstTTFTMs: 0, totalMs: 0, error: reason, hadPreToolNarration: false
            )
        }
        defer {
            activeWorkTask = nil
            cancelReason = nil
            releaseTurnSlot()
        }

        let workTask = Task<TurnResult, Never> {
            await self.executeTurnBody(
                userText: userText,
                captureAX: captureAX,
                inputSource: inputSource,
                onEvent: onEvent
            )
        }
        activeWorkTask = workTask

        // Active wall-clock watchdog: cancels `workTask` even if blocked mid-stream, in a tool, or on a prompt!
        let timeoutSec = limits.wallClockTimeoutSeconds
        let watchdog = Task { [weak self] in
            let nanos = UInt64(max(0.05, timeoutSec) * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            await self?.markTimedOutAndCancel(workTask, seconds: timeoutSec)
        }

        let result = await workTask.value
        watchdog.cancel()
        return result
    }

    private func markTimedOutAndCancel(_ task: Task<TurnResult, Never>, seconds: TimeInterval) async {
        cancelReason = "wall-clock timeout (\(String(format: "%.1f", seconds))s)"
        task.cancel()
        await environment.releaseHeldInput()
    }

    private func acquireTurnSlot() async -> Bool {
        if !turnInProgress {
            turnInProgress = true
            return true
        }
        return await withCheckedContinuation { cont in
            turnWaiters.append(cont)
        }
    }

    private func releaseTurnSlot() {
        if !turnWaiters.isEmpty {
            let next = turnWaiters.removeFirst()
            next.resume(returning: true)
        } else {
            turnInProgress = false
        }
    }

    // MARK: - Core Turn Execution

    private func executeTurnBody(
        userText: String,
        captureAX: Bool,
        inputSource: TurnInputSource,
        onEvent: (@Sendable (TurnEvent) -> Void)?
    ) async -> TurnResult {
        await environment.resetCancellation()
        let tStart = DispatchTime.now().uptimeNanoseconds
        let traceID = Self.newTraceID()

        // 1. Tier 0 deterministic instant commands (0 ms, zero LLM call)
        if let tier0 = Tier0Matcher.match(userText) {
            let outcome = await executeTier0(tier0)
            let totalMs = elapsedMs(since: tStart)
            let inv = RecordedToolInvocation(name: "tier0", rawArguments: userText, ok: outcome.ok, detail: outcome.detail)
            recordTraceSafe(
                traceID: traceID, userText: userText, frontApp: nil,
                promptTokens: 0, cachedTokens: 0, completionTokens: 0,
                ttftMs: 0, totalMs: totalMs, toolInvocations: [inv],
                status: .tier0Executed, error: outcome.ok ? nil : outcome.detail
            )
            return TurnResult(
                traceID: traceID, status: .tier0Executed, answerText: outcome.detail,
                toolInvocations: [inv], steps: 0,
                promptTokens: 0, cachedTokens: 0, completionTokens: 0,
                firstTTFTMs: 0, totalMs: totalMs, error: outcome.ok ? nil : outcome.detail,
                hadPreToolNarration: false
            )
        }

        // #14: Hard context-window ceiling check — automatically compact BEFORE appending a new turn
        // when prompt tokens pass `limits.maxContextPromptTokens` so long sessions never wedge!
        if lastPromptTokens >= limits.maxContextPromptTokens && userTurnsInThread > 0 {
            onEvent?(.status("Compacting long session…"))
            do {
                if let compacted = try await performCompactionLocked(reflectionPrompt: nil, warmNewThread: false) {
                    CtrlLogger.shared.info("compaction", "Auto-compacted at \(lastPromptTokens) tokens -> \(compacted.newThreadID)")
                }
            } catch {
                CtrlLogger.shared.warn("compaction", "Ceiling compaction failed at \(lastPromptTokens) tokens: \(error)")
                if lastPromptTokens >= 200_000 {
                    // Emergency reset well before 262k window hard limit so the session remains usable.
                    try? resetThreadLocked()
                }
            }
        }

        // 2. Capture frontmost AX observation (compact <=50 rows) — H1: never read AX of an Excluded App!
        let initialFront = await environment.frontmostApp()
        let runningApps = await environment.runningAppNames(excluding: config.excludedBundleIDs)
        let initialFrontExcluded = SafetyGate.isExcluded(
            bundleID: initialFront?.bundleID,
            appName: initialFront?.name,
            excludedBundleIDs: config.excludedBundleIDs
        )
        var axContext: CapturedAXContext? = nil
        let initialMatchingSkills = SkillStore
            .matchingSkills(forBundleID: initialFront?.bundleID, in: skillsIndexSnapshot)
            .map(\.name)
            .filter { !loadedSkillsInThread.contains($0) }
        var observation = DesktopObservation(
            appName: initialFront?.name,
            bundleID: initialFront?.bundleID,
            pid: initialFront?.pid,
            runningApps: runningApps,
            matchingSkills: initialMatchingSkills
        )
        if captureAX && !initialFrontExcluded {
            axContext = await environment.captureFrontmostAX(limit: ElementOrdering.defaultLimit)
            if let ax = axContext {
                let appRules: [String]
                if let bid = ax.bundleID {
                    do {
                        appRules = try store.listAppRules(bundleID: bid).map(\.ruleText)
                    } catch {
                        CtrlLogger.shared.error("agent", "Failed to load app rules for \(bid): \(error)")
                        appRules = []
                    }
                } else {
                    appRules = []
                }
                let matched = SkillStore
                    .matchingSkills(forBundleID: ax.bundleID ?? initialFront?.bundleID, in: skillsIndexSnapshot)
                    .map(\.name)
                    .filter { !loadedSkillsInThread.contains($0) }
                observation = DesktopObservation(
                    appName: ax.appName,
                    bundleID: ax.bundleID,
                    pid: ax.pid,
                    runningApps: runningApps,
                    tableID: ax.tableID,
                    elements: ax.elements,
                    truncated: ax.truncated,
                    appRules: appRules,
                    matchingSkills: matched
                )
            }
        }

        // Finding #7: Keep Zone 2 strictly append-only during normal multi-turn sessions (mutating
        // earlier messages busts sfnx's KV cache!). Only run emergency in-thread vision compaction
        // at a high safety ceiling (>= 8 screenshots); routine compaction runs at idle in Phase 4.
        if thread.screenshotCount >= 8 {
            let compacted = thread.compactOldScreenshots(keepRecent: 2)
            if !compacted.isEmpty {
                let compactedSet = Set(compacted)
                activeShotsByHash = activeShotsByHash.filter { !compactedSet.contains($0.value) }
            }
        }

        // Only mark `recentSensitiveRead` when reading clipboard or messaging/mail screen text
        // (avoids false-positive blocks on ordinary Google searches from Safari/Finder!).
        var recentClipboardText: String? = nil
        var recentSensitiveRead = SafetyGate.isMessagingApp(
            appName: axContext?.appName ?? initialFront?.name,
            bundleID: axContext?.bundleID ?? initialFront?.bundleID
        )
        // #11: Track URLs observed verbatim in AX/browser/mail text during this turn so legitimate links
        // from Slack/Mail (e.g. Google Docs, Notion, GitLab) can be opened directly.
        var recentObservedURLs = Set<String>()
        if let ax = axContext {
            for el in ax.elements {
                for field in [el.value, el.title, el.label, el.help] {
                    if let text = field, text.contains("://") {
                        recentObservedURLs.formUnion(SafetyGate.extractURLs(from: text))
                    }
                }
            }
        }

        // Phase 3 automatic sparse-AX trigger: if AX succeeded on a non-excluded frontmost app yet
        // yielded <= 3 elements (GPU canvas, image viewer, custom renderer) and Screen Recording is
        // granted, attach an active-window screenshot automatically (reusing unchanged frame hash if hot).
        var initialScreenshot: (shotID: String, jpeg: Data, caption: String)? = nil
        var visionStepNext = false
        if captureAX && !initialFrontExcluded,
           let ax = axContext, ax.elements.count <= 3,
           await environment.hasScreenCapturePermission {
            switch await environment.captureScreen(
                scope: "window",
                appName: nil,
                maxEdge: config.maxScreenshotEdge,
                jpegQuality: config.jpegQuality,
                excludedBundleIDs: config.excludedBundleIDs
            ) {
            case .captured(let shot):
                let coordLabel = config.coordinateSpace == .pixels ? "pixels (\(shot.width)x\(shot.height))" : "norm1000 (0..1000)"
                if !shot.frameHash.isEmpty,
                   let existingID = activeShotsByHash[shot.frameHash],
                   await environment.touchShot(id: existingID) {
                    observation.appRules.append("Auto-vision: screen unchanged since shot \(existingID) (sparse AX: \(ax.elements.count) elements).")
                } else {
                    if !shot.frameHash.isEmpty {
                        activeShotsByHash[shot.frameHash] = shot.shotID
                    }
                    let caption = "[Auto-screenshot \(shot.shotID) (\(shot.width)x\(shot.height), coords: \(coordLabel)) attached because AX was sparse (\(ax.elements.count) elements).]"
                    initialScreenshot = (shot.shotID, shot.jpeg, caption)
                    visionStepNext = true
                }
            case .failed(let err):
                // Finding #8: Never silently swallow automatic screenshot failures.
                CtrlLogger.shared.warn("vision", "Auto-screenshot skipped/failed for \(ax.appName): \(err)")
            }
        }

        // Snapshot thread state BEFORE appending the user turn so ignored `live-mic` background utterances
        // roll back cleanly (preserving `sfnx`'s already-cached Zone 2 prefix and keeping history unpolluted).
        let threadBeforeTurn = thread
        let userTurnsBeforeTurn = userTurnsInThread
        let activeShotsBeforeTurn = activeShotsByHash
        let loadedSkillsBeforeTurn = loadedSkillsInThread

        let userMsg = thread.appendUserTurn(
            userText: userText,
            observation: observation,
            screenshot: initialScreenshot,
            inputSource: inputSource
        )
        let extractedUserMsgText = extractUserText(userMsg)
        var userTurnPersisted = false
        func persistUserTurnIfNeeded() {
            if !userTurnPersisted {
                userTurnPersisted = true
                persistTurnSafe(role: "user", content: extractedUserMsgText)
            }
        }
        userTurnsInThread += 1

        var invocations: [RecordedToolInvocation] = []
        var totalPromptTokens = 0
        var totalCachedTokens = 0
        var totalCompletionTokens = 0
        var firstTTFT: Double?
        var finalAnswer = ""
        var hadPreToolNarration = false
        var lastCallSignature: String?
        var repeatedCallCount = 0
        var totalCallCounts: [String: Int] = [:]
        var semanticRepeatCounts: [String: Int] = [:]
        var totalSemanticProgressResets: [String: Int] = [:]
        var lastAXTableHash: String? = axContext.map { ElementOrdering.tableHash(of: $0.elements) }
        var lastRepeatCheckAXHash: String? = lastAXTableHash
        var unchangedAXStreak = 0
        var unchangedVisionStreak = 0
        var stuckRecoveryAttempts = 0
        var invalidOutputAttempts = 0
        let maxInvalidOutputRetries = 2
        var lengthRetryCount = 0
        var forceThinkingNextStep = false
        var lastStepHadFailure = false

        // 3. Bounded Tier 1 loop
        for step in 1...limits.maxSteps {
            if Task.isCancelled {
                return finishTurn(
                    traceID: traceID, status: cancellationStatus(), userText: userText, frontApp: initialFront?.name,
                    answer: finalAnswer, invocations: invocations, steps: step - 1,
                    prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                    ttft: firstTTFT, startNanos: tStart, error: cancelReason ?? "cancelled", hadNarration: hadPreToolNarration
                )
            }

            let isRecoveryStep = forceThinkingNextStep
            forceThinkingNextStep = false
            let shouldThink = isRecoveryStep || config.thinkingMode == .on ||
                (config.thinkingMode == .escalate && (step >= 4 || lastStepHadFailure))
            if shouldThink {
                onEvent?(.reasoning(status: isRecoveryStep ? "Reasoning through another approach…" : "Reasoning…"))
            }
            let isVisionTurn = visionStepNext
            visionStepNext = false
            let opts = ChatRequestOptions(
                model: config.modelID,
                enableThinking: shouldThink,
                maxTokens: shouldThink ? 4096 : 2048,
                temperature: 0.0,
                timeoutSeconds: (shouldThink || isVisionTurn) ? config.visionTimeoutSeconds : config.actionTimeoutSeconds
            )
            lastStepHadFailure = false

            let response: ChatResponse
            do {
                response = try await collectStream(messages: thread.fullMessages, options: opts, onEvent: onEvent)
            } catch is CancellationError {
                return finishTurn(
                    traceID: traceID, status: cancellationStatus(), userText: userText, frontApp: initialFront?.name,
                    answer: finalAnswer, invocations: invocations, steps: step,
                    prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                    ttft: firstTTFT, startNanos: tStart, error: cancelReason ?? "cancelled", hadNarration: hadPreToolNarration
                )
            } catch {
                if Task.isCancelled {
                    return finishTurn(
                        traceID: traceID, status: cancellationStatus(), userText: userText, frontApp: initialFront?.name,
                        answer: finalAnswer, invocations: invocations, steps: step,
                        prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                        ttft: firstTTFT, startNanos: tStart, error: cancelReason ?? "cancelled", hadNarration: hadPreToolNarration
                    )
                }
                return finishTurn(
                    traceID: traceID, status: .failed, userText: userText, frontApp: initialFront?.name,
                    answer: finalAnswer, invocations: invocations, steps: step,
                    prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                    ttft: firstTTFT, startNanos: tStart, error: "\(error)", hadNarration: hadPreToolNarration
                )
            }

            if firstTTFT == nil { firstTTFT = response.ttftMs }
            if response.usage.promptTokens > 0 { lastPromptTokens = response.usage.promptTokens }
            totalPromptTokens += response.usage.promptTokens
            totalCachedTokens += response.usage.cachedTokens
            totalCompletionTokens += response.usage.completionTokens

            if !response.toolCalls.isEmpty && !response.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                hadPreToolNarration = true
            }

            // #2: Detect truncated text replies (`finish_reason == "length"`) — retry once asking for a
            // concise valid JSON reply before failing loudly!
            if response.toolCalls.isEmpty && response.finishReason == "length" {
                thread.appendAssistant(content: response.content, toolCalls: [])
                if lengthRetryCount == 0 && step < limits.maxSteps {
                    lengthRetryCount += 1
                    let schema = config.ttsEnabled ? "{\"speak\": \"...\", \"print\": \"...\"}" : "{\"print\": \"...\"}"
                    thread.appendUserFeedback(
                        "Your previous reply was truncated at max_tokens before finishing valid JSON. Reply again much more concisely as a single raw JSON object: \(schema)."
                    )
                    onEvent?(.status("Shortening reply…"))
                    continue
                }
                persistTurnSafe(role: "assistant", content: response.content)
                return finishTurn(
                    traceID: traceID, status: .failed, userText: userText, frontApp: initialFront?.name,
                    answer: response.content.trimmingCharacters(in: .whitespacesAndNewlines),
                    invocations: invocations, steps: step,
                    prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                    ttft: firstTTFT, startNanos: tStart,
                    error: "response truncated at max_tokens (finish_reason=length)",
                    hadNarration: hadPreToolNarration
                )
            }

            // Append assistant message (automatically strips pre-tool narration before storing in Zone 2)
            thread.appendAssistant(content: response.content, toolCalls: response.toolCalls)

            // #19: Tool calls cut off at `finish_reason == "length"` — tell the model the call was too long
            // so it splits large text into smaller chunks instead of retrying the same oversized call as "Malformed JSON".
            if !response.toolCalls.isEmpty && response.finishReason == "length" {
                persistUserTurnIfNeeded()
            persistTurnSafe(role: "assistant", content: nil)
                for call in response.toolCalls {
                    let msg = "Tool call '\(call.name)' was truncated at max_tokens (finish_reason=length). Break the text or action into smaller chunks and try again."
                    let payload = encodeToolJSON([
                        "ok": .bool(false),
                        "error": .string("tool_call_truncated"),
                        "detail": .string(msg),
                    ])
                    invocations.append(RecordedToolInvocation(name: call.name, rawArguments: call.rawArguments, ok: false, detail: msg))
                    onEvent?(.toolFinished(name: call.name, ok: false, detail: "Truncated at token limit"))
                    appendAndPersistTool(call: call, json: payload, redactDisk: false)
                }
                lastStepHadFailure = true
                continue
            }

            if response.toolCalls.isEmpty {
                do {
                    let parsed = try StructuredReply.parse(response.content, ttsEnabled: config.ttsEnabled)
                    finalAnswer = parsed.combinedDisplayText

                    // Ignored `live-mic` room audio (zero tools, empty speak & print):
                    // roll back Zone 2 to the pre-turn cached prefix and skip SQLite turns persistence.
                    if inputSource == .liveVoice && invocations.isEmpty && parsed.speak.isEmpty && parsed.print.isEmpty {
                        self.thread = threadBeforeTurn
                        self.userTurnsInThread = userTurnsBeforeTurn
                        self.activeShotsByHash = activeShotsBeforeTurn
                        self.loadedSkillsInThread = loadedSkillsBeforeTurn
                        return finishTurn(
                            traceID: traceID, status: .ignored, userText: userText, frontApp: initialFront?.name,
                            answer: "", speakText: "", printText: "",
                            invocations: [], steps: step,
                            prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                            ttft: firstTTFT, startNanos: tStart, error: nil, hadNarration: hadPreToolNarration
                        )
                    }

                    persistUserTurnIfNeeded()
                    persistTurnSafe(role: "assistant", content: finalAnswer.isEmpty ? nil : finalAnswer)
                    return finishTurn(
                        traceID: traceID, status: .completed, userText: userText, frontApp: initialFront?.name,
                        answer: finalAnswer, speakText: parsed.speak, printText: parsed.print,
                        invocations: invocations, steps: step,
                        prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                        ttft: firstTTFT, startNanos: tStart, error: nil, hadNarration: hadPreToolNarration
                    )
                } catch let replyErr as StructuredReplyError {
                    invalidOutputAttempts += 1
                    CtrlLogger.shared.warn(
                        "agent",
                        "Refused invalid final output (attempt \(invalidOutputAttempts)/\(maxInvalidOutputRetries + 1)): \(replyErr)"
                    )
                    if invalidOutputAttempts <= maxInvalidOutputRetries && step < limits.maxSteps {
                        let correction = replyErr.correctionPrompt(ttsEnabled: config.ttsEnabled)
                        thread.appendUserFeedback(correction)
                        lastStepHadFailure = true
                        onEvent?(.status("Refining output format…"))
                        continue
                    }
                    return finishTurn(
                        traceID: traceID, status: .failed, userText: userText, frontApp: initialFront?.name,
                        answer: "", speakText: "", printText: "",
                        invocations: invocations, steps: step,
                        prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                        ttft: firstTTFT, startNanos: tStart,
                        error: "invalid final output after \(maxInvalidOutputRetries) retries: \(replyErr)",
                        hadNarration: hadPreToolNarration
                    )
                } catch {
                    return finishTurn(
                        traceID: traceID, status: .failed, userText: userText, frontApp: initialFront?.name,
                        answer: "", speakText: "", printText: "",
                        invocations: invocations, steps: step,
                        prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                        ttft: firstTTFT, startNanos: tStart,
                        error: "failed to validate final output: \(error)",
                        hadNarration: hadPreToolNarration
                    )
                }
            }

            persistUserTurnIfNeeded()
            persistTurnSafe(role: "assistant", content: nil)

            // Execute each tool call; EVERY early exit balances all remaining tool calls in history!
            var pendingVisionAttachments: [(shotID: String, jpeg: Data, caption: String, frameHash: String)] = []
            for (idx, call) in response.toolCalls.enumerated() {
                let remaining = Array(response.toolCalls.dropFirst(idx))

                if Task.isCancelled {
                    balanceSkippedTools(remaining, reason: cancelReason ?? "cancelled")
                    return finishTurn(
                        traceID: traceID, status: cancellationStatus(), userText: userText, frontApp: initialFront?.name,
                        answer: finalAnswer, invocations: invocations, steps: step,
                        prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                        ttft: firstTTFT, startNanos: tStart, error: cancelReason ?? "cancelled", hadNarration: hadPreToolNarration
                    )
                }

                if invocations.count >= limits.maxToolCalls {
                    balanceSkippedTools(remaining, reason: "max tool calls (\(limits.maxToolCalls)) reached")
                    return finishTurn(
                        traceID: traceID, status: .limitReached, userText: userText, frontApp: initialFront?.name,
                        answer: finalAnswer, invocations: invocations, steps: step,
                        prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                        ttft: firstTTFT, startNanos: tStart, error: "max tool calls (\(limits.maxToolCalls)) reached",
                        hadNarration: hadPreToolNarration
                    )
                }

                // Stuck detection:
                // 1. Adjacent identical repeats (3x in a row) always abort.
                // 2. Multi-step cycle cap applies ONLY to idempotent read/open tools (`open_app`, `query_app`,
                //    `windows`, `search_history`), NEVER to `get_ax_elements` (which legitimately runs after
                //    every UI mutation and is already guarded by `unchangedAXStreak`!).
                let sig = "\(call.name)::\(call.rawArguments)"
                if sig == lastCallSignature {
                    repeatedCallCount += 1
                } else {
                    lastCallSignature = sig
                    repeatedCallCount = 1
                }
                let isCycleCapped = ["open_app", "query_app", "windows", "search_history", "browser"].contains(call.name)
                if isCycleCapped {
                    totalCallCounts[sig, default: 0] += 1
                }
                // Semantic repeat tracking: catches loops where table_id, shot_id, or scroll pages increment
                // (`scroll(top, pages=5/10/15)`, `ax_press` on same label, or repeated `pointer` clicks in same spot).
                // #8: Guard coordinate range before converting to Int so out-of-range values like `1e20` never trap!
                var semanticKey: String? = nil
                if call.name == "scroll", let dir = try? call.arguments.optionalString("direction")?.lowercased() {
                    semanticKey = "scroll::\(dir)"
                } else if call.name == "ax_press",
                          let tid = try? call.arguments.optionalString("table_id"),
                          let eid = try? call.arguments.optionalInt("element_id"),
                          let el = await environment.lookupElement(tableID: tid, elementID: eid) {
                    semanticKey = "ax_press::\(el.role)::\(el.displayName.lowercased())"
                } else if call.name == "pointer",
                          let act = try? call.arguments.optionalString("action")?.lowercased(),
                          let px = try? call.arguments.optionalDouble("x"), px.isFinite, (-1_000_000.0...1_000_000.0).contains(px),
                          let py = try? call.arguments.optionalDouble("y"), py.isFinite, (-1_000_000.0...1_000_000.0).contains(py) {
                    semanticKey = "pointer::\(act)::\(Int(px) / 25)::\(Int(py) / 25)"
                }
                if let sk = semanticKey {
                    semanticRepeatCounts[sk, default: 0] += 1
                }
                let semanticThreshold = call.name == "scroll" ? 4 : max(limits.maxRepeatedIdenticalCalls, 3)
                let semanticHit = semanticKey.map { semanticRepeatCounts[$0, default: 0] >= semanticThreshold } ?? false
                let cycleHit = (isCycleCapped && totalCallCounts[sig, default: 0] >= max(limits.maxRepeatedIdenticalCalls, 3)) || semanticHit
                var isStuckLoop = repeatedCallCount >= limits.maxRepeatedIdenticalCalls || cycleHit

                // #3: Before refusing a repeated UI action (`scroll`, `key_chord`, `ax_press`, `pointer`) as a loop,
                // check whether the live AX table actually changed (e.g. scrolling a long page, clicking Continue in a wizard,
                // or undoing multiple edits). Allow progress up to a generous ceiling of 12 repeats!
                if isStuckLoop && ["scroll", "key_chord", "ax_press", "pointer"].contains(call.name) {
                    let progressKey = semanticKey ?? sig
                    let resetsUsed = totalSemanticProgressResets[progressKey, default: 0]
                    if resetsUsed < 4, let liveAX = await environment.captureFrontmostAX(limit: 30) {
                        let liveHash = ElementOrdering.tableHash(of: liveAX.elements)
                        if let prevHash = lastRepeatCheckAXHash, liveHash != prevHash {
                            lastRepeatCheckAXHash = liveHash
                            totalSemanticProgressResets[progressKey, default: 0] += 1
                            repeatedCallCount = 1
                            if let sk = semanticKey { semanticRepeatCounts[sk] = 1 }
                            isStuckLoop = false
                        } else {
                            lastRepeatCheckAXHash = liveHash
                        }
                    }
                }

                if isStuckLoop {
                    let count = max(
                        repeatedCallCount,
                        max(totalCallCounts[sig, default: 0], semanticKey.map { semanticRepeatCounts[$0, default: 0] } ?? 0)
                    )
                    if stuckRecoveryAttempts == 0 {
                        // First loop signal: send one thinking+planning recovery turn with a system note
                        // instead of aborting immediately so the model can reason its way out!
                        stuckRecoveryAttempts += 1
                        forceThinkingNextStep = true
                        repeatedCallCount = 0
                        lastCallSignature = nil
                        totalCallCounts.removeAll()
                        semanticRepeatCounts.removeAll()
                        let targetDesc = semanticKey ?? call.name
                        let note = "System note: you seem to be repeating '\(targetDesc)' (\(count)x) without making progress. Stop repeating this action — step back, reason about why it didn't work, and either try a genuinely different approach (such as get_ax_elements with filter, browser, menu_bar, windows, or open_app) or explain concisely to the user what you see."
                        let payload = encodeToolJSON([
                            "ok": .bool(false),
                            "error": .string("loop_detected"),
                            "system_note": .string(note),
                        ])
                        invocations.append(RecordedToolInvocation(name: call.name, rawArguments: call.rawArguments, ok: false, detail: "loop_detected: escalating to thinking recovery"))
                        onEvent?(.toolFinished(name: call.name, ok: false, detail: "Rethinking approach…"))
                        appendAndPersistTool(call: call, json: payload, redactDisk: false)
                        balanceSkippedTools(Array(remaining.dropFirst()), reason: "paused batch for thinking recovery after repeated \(call.name)")
                        break
                    }
                    balanceSkippedTools(remaining, reason: "stuck loop: repeated \(call.name) \(count)x")
                    return finishTurn(
                        traceID: traceID, status: .stuckAborted, userText: userText, frontApp: initialFront?.name,
                        answer: finalAnswer, invocations: invocations, steps: step,
                        prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                        ttft: firstTTFT, startNanos: tStart, error: "stuck loop: repeated \(call.name) \(count)x",
                        hadNarration: hadPreToolNarration
                    )
                }

                onEvent?(.toolStarted(name: call.name, args: call.rawArguments))

                // Malformed tool JSON -> structured ToolResult so model self-corrects on next step!
                if let parseErr = call.parseError {
                    let payload = encodeToolJSON([
                        "ok": .bool(false),
                        "error": .string("invalid_json_arguments"),
                        "detail": .string("Malformed JSON arguments for '\(call.name)': \(parseErr). Emit valid JSON object arguments."),
                    ])
                    invocations.append(RecordedToolInvocation(name: call.name, rawArguments: call.rawArguments, ok: false, detail: parseErr))
                    onEvent?(.toolFinished(name: call.name, ok: false, detail: parseErr))
                    appendAndPersistTool(call: call, json: payload, redactDisk: false)
                    continue
                }

                // Finding #5: Strictly validate pointer arguments & norm1000 bounds BEFORE SafetyGate
                // or execution so bad/missing/out-of-range arguments fail loudly and never become real clicks!
                if call.name == "pointer" {
                    if let argErr = validatePointerCallArguments(call.arguments, coordinateSpace: config.coordinateSpace) {
                        let payload = encodeToolJSON([
                            "ok": .bool(false),
                            "error": .string(argErr.code),
                            "detail": .string(argErr.detail),
                        ])
                        lastStepHadFailure = true
                        invocations.append(RecordedToolInvocation(name: call.name, rawArguments: call.rawArguments, ok: false, detail: argErr.detail))
                        onEvent?(.toolFinished(name: call.name, ok: false, detail: argErr.detail))
                        appendAndPersistTool(call: call, json: payload, redactDisk: false)
                        continue
                    }
                }

                // BLOCKER 1 + H1 FIX: Query REAL frontmost app & resolve explicit target app bundle ID before SafetyGate!
                let liveFrontBefore = await environment.frontmostApp()
                var targetEl: AXElementInfo?
                var resolvedTargetBundleID: String?
                var secondaryEl: AXElementInfo?
                var secondaryBundleID: String?
                var secondaryAppName: String?
                if (call.name == "ax_press" || call.name == "ax_set_value"),
                   let tid = try? call.arguments.optionalString("table_id"),
                   let eid = try? call.arguments.optionalInt("element_id") {
                    targetEl = await environment.lookupElement(tableID: tid, elementID: eid)
                } else if call.name == "pointer" || call.name == "click_point",
                          let px = try? call.arguments.optionalDouble("x"),
                          let py = try? call.arguments.optionalDouble("y") {
                    let sid = try? call.arguments.optionalString("shot_id")
                    if let hit = await environment.inspectPoint(shotID: sid, x: px, y: py, coordinateSpace: config.coordinateSpace) {
                        targetEl = hit.element
                        if let bid = hit.bundleID {
                            resolvedTargetBundleID = bid
                        }
                    }
                    if let act = try? call.arguments.optionalString("action")?.lowercased(), act == "drag",
                       let tx = try? call.arguments.optionalDouble("to_x"),
                       let ty = try? call.arguments.optionalDouble("to_y") {
                        if let destHit = await environment.inspectPoint(shotID: sid, x: tx, y: ty, coordinateSpace: config.coordinateSpace) {
                            secondaryEl = destHit.element
                            secondaryBundleID = destHit.bundleID
                            secondaryAppName = destHit.appName
                        }
                    }
                }
                if resolvedTargetBundleID == nil,
                   let explicitApp = try? call.arguments.optionalString("app"), !explicitApp.isEmpty {
                    resolvedTargetBundleID = await environment.resolveBundleID(for: explicitApp)
                }

                let safetyCtx = SafetyContext(
                    toolName: call.name,
                    arguments: call.arguments,
                    frontmostAppName: liveFrontBefore?.name,
                    frontmostBundleID: liveFrontBefore?.bundleID,
                    targetElement: targetEl,
                    recentClipboardText: recentClipboardText,
                    recentSensitiveRead: recentSensitiveRead,
                    recentObservedURLs: recentObservedURLs,
                    excludedBundleIDs: config.excludedBundleIDs,
                    targetBundleID: resolvedTargetBundleID,
                    secondaryTargetElement: secondaryEl,
                    secondaryTargetBundleID: secondaryBundleID,
                    secondaryTargetAppName: secondaryAppName
                )

                switch SafetyGate.evaluate(safetyCtx) {
                case .allow:
                    break
                case .hardDeny(_, let reason):
                    invocations.append(RecordedToolInvocation(name: call.name, rawArguments: call.rawArguments, ok: false, detail: reason, gatedBySafety: true))
                    onEvent?(.toolFinished(name: call.name, ok: false, detail: reason))
                    let payload = encodeToolJSON(["ok": .bool(false), "error": .string("safety_denied"), "detail": .string(reason)])
                    appendAndPersistTool(call: call, json: payload, redactDisk: false)
                    continue
                }

                // Dispatch tool execution — all errors become structured JSON ToolResults!
                let dispatched = await dispatchTool(call)
                if !dispatched.ok { lastStepHadFailure = true }
                if let clip = dispatched.clipboardRead {
                    recentClipboardText = clip
                    recentSensitiveRead = true
                }
                if dispatched.readSensitive {
                    recentSensitiveRead = true
                }
                if !dispatched.observedURLs.isEmpty {
                    recentObservedURLs.formUnion(dispatched.observedURLs)
                }
                if let vision = dispatched.visionAttachment {
                    pendingVisionAttachments.append(vision)
                    visionStepNext = true
                }

                // Zero-progress AX loop guard: if repeated `get_ax_elements` calls keep returning the
                // exact same unchanged AX table, first escalate to ONE thinking+planning recovery turn
                // with a clear system note; only abort if it STILL loops after thinking!
                var toolJSONToPersist = dispatched.json
                var abortUnchangedAX = false
                var breakForThinkingRecovery = false
                if let h = dispatched.axTableHash {
                    if h == lastAXTableHash {
                        unchangedAXStreak += 1
                        if unchangedAXStreak >= 4 {
                            if stuckRecoveryAttempts == 0 {
                                stuckRecoveryAttempts += 1
                                forceThinkingNextStep = true
                                unchangedAXStreak = 0
                                breakForThinkingRecovery = true
                                let note = "System note: the app's Accessibility tree has not changed across 4 consecutive inspections. Stop repeating the same shortcut/inspection cycle — step back, reason about what's happening, and either try a different tool (like browser, get_ax_elements with filter, menu_bar, windows, scroll, or query_app) or tell the user clearly what you found."
                                if let data = dispatched.json.data(using: .utf8),
                                   var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                                    obj["system_note"] = note
                                    if let updated = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
                                       let str = String(data: updated, encoding: .utf8) {
                                        toolJSONToPersist = str
                                    }
                                }
                            } else {
                                abortUnchangedAX = true
                            }
                        }
                    } else {
                        lastAXTableHash = h
                        unchangedAXStreak = 0
                    }
                }

                // Finding #6: Zero-progress vision loop guard (look_at_screen returning unchanged screen 3x in a row).
                var abortUnchangedVision = false
                if call.name == "look_at_screen" && dispatched.ok {
                    if dispatched.reusedScreenshot {
                        unchangedVisionStreak += 1
                        if unchangedVisionStreak >= 3 {
                            if stuckRecoveryAttempts == 0 {
                                stuckRecoveryAttempts += 1
                                forceThinkingNextStep = true
                                unchangedVisionStreak = 0
                                breakForThinkingRecovery = true
                                let note = "System note: the screen has not changed across 3 consecutive look_at_screen calls. Stop repeating look_at_screen/pointer cycles — step back, reason about why the UI didn't change, and either try a different tool or tell the user clearly what you see."
                                if let data = toolJSONToPersist.data(using: .utf8),
                                   var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                                    obj["system_note"] = note
                                    if let updated = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
                                       let str = String(data: updated, encoding: .utf8) {
                                        toolJSONToPersist = str
                                    }
                                }
                            } else {
                                abortUnchangedVision = true
                            }
                        }
                    } else {
                        unchangedVisionStreak = 0
                    }
                }

                invocations.append(RecordedToolInvocation(name: call.name, rawArguments: call.rawArguments, ok: dispatched.ok, detail: dispatched.detail))
                onEvent?(.toolFinished(name: call.name, ok: dispatched.ok, detail: dispatched.detail))
                appendAndPersistTool(call: call, json: toolJSONToPersist, redactDisk: dispatched.redactDiskPersistence)

                if breakForThinkingRecovery {
                    balanceSkippedTools(Array(remaining.dropFirst()), reason: "paused batch for thinking recovery after unchanged screen/AX")
                    break
                }
                if abortUnchangedAX || abortUnchangedVision {
                    let why = abortUnchangedVision
                        ? "stuck loop: screen unchanged across \(unchangedVisionStreak) look_at_screen calls"
                        : "stuck loop: AX tree unchanged across \(unchangedAXStreak) inspections"
                    balanceSkippedTools(Array(remaining.dropFirst()), reason: why)
                    return finishTurn(
                        traceID: traceID, status: .stuckAborted, userText: userText, frontApp: liveFrontBefore?.name ?? initialFront?.name,
                        answer: "Stopped: the app's UI did not change across repeated inspections.",
                        invocations: invocations, steps: step,
                        prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                        ttft: firstTTFT, startNanos: tStart, error: why,
                        hadNarration: hadPreToolNarration
                    )
                }
            }

            // Finding #3: Append screenshots AFTER all tool responses AND only record their reuse hash
            // here once the JPEG is actually committed to Zone 2 (so early exits never leave phantom hashes!).
            for vision in pendingVisionAttachments {
                let msg = thread.appendVisionObservation(shotID: vision.shotID, jpeg: vision.jpeg, caption: vision.caption)
                if !vision.frameHash.isEmpty {
                    activeShotsByHash[vision.frameHash] = vision.shotID
                }
                persistTurnSafe(role: "user", content: extractUserText(msg))
            }
        }

        return finishTurn(
            traceID: traceID, status: .limitReached, userText: userText, frontApp: initialFront?.name,
            answer: finalAnswer, invocations: invocations, steps: limits.maxSteps,
            prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
            ttft: firstTTFT, startNanos: tStart, error: "max steps (\(limits.maxSteps)) reached",
            hadNarration: hadPreToolNarration
        )
    }

    // MARK: - Tool Dispatch

    private struct DispatchOutcome {
        var ok: Bool
        var detail: String
        var json: String
        var readSensitive: Bool = false
        var observedURLs: Set<String> = []
        var clipboardRead: String? = nil
        var redactDiskPersistence: Bool = false
        var axTableHash: String? = nil
        var reusedScreenshot: Bool = false
        var visionAttachment: (shotID: String, jpeg: Data, caption: String, frameHash: String)? = nil
    }

    private func validatePointerCallArguments(
        _ args: ToolArguments,
        coordinateSpace: CoordinateSpace
    ) -> (code: String, detail: String)? {
        let action: String
        do {
            action = try args.requireString("action").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        } catch {
            return ("invalid_arguments", "\(error)")
        }
        let validActions: Set<String> = ["click", "double_click", "right_click", "drag"]
        guard validActions.contains(action) else {
            return ("invalid_arguments", "Unknown pointer action '\(action)'; expected click, double_click, right_click, or drag.")
        }
        let x: Double
        let y: Double
        do {
            x = try args.requireDouble("x")
            y = try args.requireDouble("y")
        } catch {
            return ("invalid_arguments", "\(error)")
        }
        guard x.isFinite, y.isFinite else {
            return ("invalid_coordinates", "Pointer coordinates must be finite numbers.")
        }
        if coordinateSpace == .norm1000 && (!(0.0...1000.0).contains(x) || !(0.0...1000.0).contains(y)) {
            return ("invalid_coordinates", "norm1000 coordinates (\(x), \(y)) must be within 0...1000.")
        } else if coordinateSpace == .pixels && (x < 0 || y < 0) {
            return ("invalid_coordinates", "pixel coordinates (\(x), \(y)) cannot be negative.")
        }
        if action == "drag" {
            let tx: Double
            let ty: Double
            do {
                tx = try args.requireDouble("to_x")
                ty = try args.requireDouble("to_y")
            } catch {
                return ("invalid_arguments", "pointer(action=\"drag\") requires to_x and to_y: \(error)")
            }
            guard tx.isFinite, ty.isFinite else {
                return ("invalid_coordinates", "Drag destination coordinates must be finite numbers.")
            }
            if coordinateSpace == .norm1000 && (!(0.0...1000.0).contains(tx) || !(0.0...1000.0).contains(ty)) {
                return ("invalid_coordinates", "Drag destination norm1000 coordinates (\(tx), \(ty)) must be within 0...1000.")
            } else if coordinateSpace == .pixels && (tx < 0 || ty < 0) {
                return ("invalid_coordinates", "Drag destination pixel coordinates (\(tx), \(ty)) cannot be negative.")
            }
        }
        return nil
    }

    private func dispatchTool(_ call: ToolCall) async -> DispatchOutcome {
        do {
            switch call.name {
            case "look_at_screen":
                let scope = (try? call.arguments.optionalString("scope")) ?? "window"
                let app = try call.arguments.optionalString("app")
                let captured = await environment.captureScreen(
                    scope: scope,
                    appName: app,
                    maxEdge: config.maxScreenshotEdge,
                    jpegQuality: config.jpegQuality,
                    excludedBundleIDs: config.excludedBundleIDs
                )
                switch captured {
                case .failed(let err):
                    return DispatchOutcome(
                        ok: false,
                        detail: err,
                        json: encodeToolJSON(["ok": .bool(false), "error": .string("capture_failed"), "detail": .string(err)])
                    )
                case .captured(let shot):
                    let coordSpace = config.coordinateSpace == .pixels ? "pixels" : "norm1000"
                    let sensitive = SafetyGate.isMessagingApp(appName: shot.appName, bundleID: shot.bundleID)
                    if !shot.frameHash.isEmpty,
                       let existingID = activeShotsByHash[shot.frameHash],
                       await environment.touchShot(id: existingID) {
                        let payload = encodeToolJSON([
                            "ok": .bool(true),
                            "shot_id": .string(existingID),
                            "reused": .bool(true),
                            "width": .int(shot.width),
                            "height": .int(shot.height),
                            "coord_space": .string(coordSpace),
                            "note": .string("Screen unchanged since shot \(existingID); refer to the earlier screenshot."),
                        ])
                        return DispatchOutcome(
                            ok: true,
                            detail: "Reused unchanged screenshot \(existingID)",
                            json: payload,
                            readSensitive: sensitive,
                            reusedScreenshot: true
                        )
                    }
                    let appLabel = shot.appName ?? (scope == "display" ? "Display" : "Frontmost")
                    let caption = "[Screenshot \(shot.shotID) of \(appLabel) (\(shot.width)x\(shot.height), coords: \(coordSpace == "pixels" ? "pixels" : "norm1000 0..1000"), cropped=\(shot.cropped), redacted_secure_fields=\(shot.redactedFieldCount))]"
                    let payload = encodeToolJSON([
                        "ok": .bool(true),
                        "shot_id": .string(shot.shotID),
                        "reused": .bool(false),
                        "width": .int(shot.width),
                        "height": .int(shot.height),
                        "coord_space": .string(coordSpace),
                        "cropped": .bool(shot.cropped),
                        "redacted_fields": .int(shot.redactedFieldCount),
                        "capture_ms": .double(shot.captureMs),
                    ])
                    return DispatchOutcome(
                        ok: true,
                        detail: "Captured screenshot \(shot.shotID) (\(shot.width)x\(shot.height)) in \(shot.captureMs)ms",
                        json: payload,
                        readSensitive: sensitive,
                        visionAttachment: (shot.shotID, shot.jpeg, caption, shot.frameHash)
                    )
                }

            case "pointer":
                let action = try call.arguments.requireString("action").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let shotID = try call.arguments.optionalString("shot_id")
                let x = try call.arguments.requireDouble("x")
                let y = try call.arguments.requireDouble("y")
                let toX = try call.arguments.optionalDouble("to_x")
                let toY = try call.arguments.optionalDouble("to_y")
                let res = await environment.pointerAction(
                    action: action,
                    shotID: shotID,
                    x: x,
                    y: y,
                    toX: toX,
                    toY: toY,
                    coordinateSpace: config.coordinateSpace,
                    excludedBundleIDs: config.excludedBundleIDs
                )
                return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResult(res))

            case "open_app":
                let app = try call.arguments.requireString("app")
                let res = await environment.openApp(app)
                return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResult(res))

            case "open_url":
                let url = try call.arguments.requireString("url")
                let res = await environment.openURL(url)
                return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResult(res))

            case "query_app":
                let app = (try? call.arguments.optionalString("app")) ?? "frontmost"
                let res = await environment.queryApp(app)
                let payload = encodeToolJSON([
                    "ok": .bool(res.ok),
                    "app": .string(res.app),
                    "output": .string(res.output),
                    "error": res.error.map(JSONValue.string) ?? .null,
                ])
                let sensitive = SafetyGate.isMessagingApp(appName: res.app, bundleID: nil) ||
                    ["mail", "notes"].contains(res.app.lowercased())
                let urls = res.output.contains("://") ? SafetyGate.extractURLs(from: res.output) : []
                return DispatchOutcome(
                    ok: res.ok,
                    detail: res.ok ? res.output : (res.error ?? "query_app failed"),
                    json: payload,
                    readSensitive: sensitive,
                    observedURLs: urls
                )

            case "menu_bar":
                let action = ((try? call.arguments.optionalString("action")) ?? "list").lowercased()
                let app = try call.arguments.optionalString("app")
                if action == "click" {
                    let path = try call.arguments.requireString("path")
                    let res = await environment.clickMenuItem(appName: app, path: path)
                    return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResult(res))
                } else {
                    let filter = try call.arguments.optionalString("filter")
                    let limit = min(max(1, (try call.arguments.optionalInt("limit")) ?? 60), 200)
                    guard let res = await environment.listMenuItems(appName: app, filter: filter, limit: limit) else {
                        let msg = "Could not inspect menu bar (app not running or Accessibility permission missing)."
                        return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("menu_unavailable"), "detail": .string(msg)]))
                    }
                    let formatted = res.items.map { item -> String in
                        var line = item.path
                        if let sc = item.shortcut { line += " [\(sc)]" }
                        if !item.enabled { line += " (disabled)" }
                        return line
                    }.joined(separator: "\n")
                    var payloadObj: [String: JSONValue] = [
                        "ok": .bool(true),
                        "app": .string(res.appName),
                        "count": .int(res.items.count),
                        "truncated": .bool(res.truncated),
                        "items": .string(formatted),
                    ]
                    if res.truncated {
                        payloadObj["note"] = .string("Menu scan stopped early (item cap or time limit); pass a more specific filter if a menu item is missing.")
                    }
                    let payload = encodeToolJSON(payloadObj)
                    return DispatchOutcome(ok: true, detail: "Listed \(res.items.count) menu items for \(res.appName)\(res.truncated ? " (truncated)" : "")", json: payload)
                }

            case "windows":
                let action = ((try? call.arguments.optionalString("action")) ?? "list").lowercased()
                let app = try call.arguments.optionalString("app")
                if action == "focus" {
                    let targetApp = try call.arguments.requireString("app")
                    let titleContains = try call.arguments.requireString("title_contains")
                    let res = await environment.focusWindow(appName: targetApp, titleContains: titleContains)
                    return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResult(res))
                } else {
                    let windows = await environment.listWindows(appName: app, excludedBundleIDs: config.excludedBundleIDs)
                    let formatted = windows.map { w -> String in
                        var tags: [String] = []
                        if w.minimized { tags.append("minimized") }
                        if !w.onCurrentSpace && !w.minimized { tags.append("other space") }
                        let suffix = tags.isEmpty ? "" : " (\(tags.joined(separator: ", ")))"
                        return "\(w.appName): \"\(w.title)\"\(suffix)"
                    }.joined(separator: "\n")
                    let payload = encodeToolJSON([
                        "ok": .bool(true),
                        "count": .int(windows.count),
                        "windows": .string(formatted),
                    ])
                    return DispatchOutcome(ok: true, detail: "Listed \(windows.count) windows", json: payload)
                }

            case "browser":
                let action = (try call.arguments.requireString("action")).lowercased()
                let app = try call.arguments.optionalString("app")
                let tabIndex = try call.arguments.optionalInt("tab_index")
                let titleContains = try call.arguments.optionalString("title_contains")
                let filter = try call.arguments.optionalString("filter")
                let res = await environment.browserAction(
                    action: action,
                    app: app,
                    tabIndex: tabIndex,
                    titleContains: titleContains,
                    filter: filter
                )
                var payloadObj: [String: JSONValue] = [
                    "ok": .bool(res.ok),
                    "app": .string(res.app),
                    "output": .string(res.output),
                    "url": res.pageURL.map(JSONValue.string) ?? .null,
                    "truncated": .bool(res.truncated),
                    "error": res.error.map(JSONValue.string) ?? .null,
                ]
                if let reason = res.truncationReason {
                    payloadObj["truncation_reason"] = .string(reason)
                }
                let payload = encodeToolJSON(payloadObj)
                let sensitive = BrowserInspector.isSensitiveWebURL(res.pageURL)
                var urls = res.output.contains("://") ? SafetyGate.extractURLs(from: res.output) : []
                if let u = res.pageURL { urls.insert(SafetyGate.normalizeURLForComparison(u)) }
                return DispatchOutcome(
                    ok: res.ok,
                    detail: res.ok ? res.output : (res.error ?? "browser action failed"),
                    json: payload,
                    readSensitive: sensitive,
                    observedURLs: urls
                )

            case "get_ax_elements":
                let app = try call.arguments.optionalString("app")
                let limit = min(max(1, (try call.arguments.optionalInt("limit")) ?? ElementOrdering.defaultLimit), 150)
                let filter = try call.arguments.optionalString("filter")
                guard let snap = await environment.captureAppAX(appName: app, limit: limit, filter: filter) else {
                    let msg = "Could not capture AX elements (app not found or Accessibility permission missing)."
                    return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("ax_unavailable"), "detail": .string(msg)]))
                }
                if filter == nil {
                    thread.recordAXBaseline(appName: snap.appName, bundleID: snap.bundleID, tableID: snap.tableID, elements: snap.elements)
                }
                let tableText = ElementOrdering.formatPromptTable(
                    tableID: snap.tableID, appName: snap.appName, bundleID: snap.bundleID,
                    elements: snap.elements, truncated: snap.truncated
                )
                let sensitive = SafetyGate.isMessagingApp(appName: snap.appName, bundleID: snap.bundleID)
                let tableHash = filter == nil ? ElementOrdering.tableHash(of: snap.elements) : nil
                var urls = Set<String>()
                for el in snap.elements {
                    for field in [el.value, el.title, el.label, el.help] {
                        if let t = field, t.contains("://") {
                            urls.formUnion(SafetyGate.extractURLs(from: t))
                        }
                    }
                }
                return DispatchOutcome(
                    ok: true,
                    detail: "Captured \(snap.elements.count) elements for \(snap.appName)" + (filter.map { " (filter=\"\($0)\")" } ?? ""),
                    json: encodeToolJSON(["ok": .bool(true), "table_id": .string(snap.tableID), "ax_table": .string(tableText)]),
                    readSensitive: sensitive,
                    observedURLs: urls,
                    axTableHash: tableHash
                )

            case "ax_press":
                let tableID = try call.arguments.requireString("table_id")
                let elementID = try call.arguments.requireInt("element_id")
                let res = await environment.axPress(tableID: tableID, elementID: elementID)
                if !res.ok && res.errorCode == "stale_target" {
                    return await handleStaleTarget(res)
                }
                return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResult(res))

            case "ax_set_value":
                let tableID = try call.arguments.requireString("table_id")
                let elementID = try call.arguments.requireInt("element_id")
                let text = try call.arguments.requireString("text")
                let submit = (try call.arguments.optionalBool("submit")) ?? false
                let mode = (try call.arguments.optionalString("mode")) ?? "replace"
                let res = await environment.axSetValue(tableID: tableID, elementID: elementID, text: text, submit: submit, mode: mode)
                if !res.ok && res.errorCode == "stale_target" {
                    return await handleStaleTarget(res)
                }
                return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResult(res))

            case "key_chord":
                let keys = try call.arguments.requireString("keys")
                let repeatCount = min(max(1, (try call.arguments.optionalInt("repeat")) ?? 1), 20)
                let res = await environment.keyChord(keys, repeatCount: repeatCount)
                return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResult(res))

            case "type_text":
                let text = try call.arguments.requireString("text")
                let res = await environment.typeText(text)
                return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResult(res))

            case "clipboard":
                let action = ((try? call.arguments.optionalString("action")) ?? "read").lowercased()
                if action == "write" || action == "set" {
                    let text = try call.arguments.requireString("text")
                    let res = await environment.setClipboard(text)
                    return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResult(res))
                } else {
                    let res = await environment.readClipboard()
                    let text = res.data["text"] ?? ""
                    let truncated = String(text.prefix(4000))
                    let payload = encodeToolJSON(["ok": .bool(res.ok), "text": .string(truncated), "truncated": .bool(text.count > 4000)])
                    return DispatchOutcome(
                        ok: res.ok,
                        detail: res.detail,
                        json: payload,
                        readSensitive: true,
                        clipboardRead: truncated,
                        redactDiskPersistence: true
                    )
                }

            case "read_clipboard":
                let res = await environment.readClipboard()
                let text = res.data["text"] ?? ""
                let truncated = String(text.prefix(4000))
                let payload = encodeToolJSON(["ok": .bool(res.ok), "text": .string(truncated), "truncated": .bool(text.count > 4000)])
                // Redact clipboard secrets when persisting turns to SQLite on disk!
                return DispatchOutcome(
                    ok: res.ok,
                    detail: res.detail,
                    json: payload,
                    readSensitive: true,
                    clipboardRead: truncated,
                    redactDiskPersistence: true
                )

            case "set_clipboard":
                let text = try call.arguments.requireString("text")
                let res = await environment.setClipboard(text)
                return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResult(res))

            case "scroll":
                let dir = (try call.arguments.requireString("direction")).lowercased()
                let pagesArg = try call.arguments.optionalInt("pages")
                let (sign, fraction, count): (Int, Double, Int)
                switch dir {
                case "down": (sign, fraction, count) = (1, 0.85, pagesArg ?? 1)
                case "up": (sign, fraction, count) = (-1, 0.85, pagesArg ?? 1)
                case "bottom": (sign, fraction, count) = (1, 1.0, pagesArg ?? 12)
                case "top": (sign, fraction, count) = (-1, 1.0, pagesArg ?? 12)
                default:
                    let msg = "Invalid scroll direction '\(dir)'; expected down, up, bottom, or top."
                    return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("invalid_arguments"), "detail": .string(msg)]))
                }
                let res = await environment.scrollPage(direction: sign, fraction: fraction, pages: count)
                return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResult(res))

            case "search_history":
                let threadIDArg = (try call.arguments.optionalString("thread_id"))?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let tid = threadIDArg, !tid.isEmpty {
                    let limit = min(max(1, (try call.arguments.optionalInt("limit")) ?? 20), 40)
                    let snippets = try store.loadSessionTranscript(threadID: tid, maxMessages: limit)
                    let msgArr: [JSONValue] = snippets.map { s in
                        .object([
                            "role": .string(s.role),
                            "text": .string(s.text),
                            "time": .string(Self.formatHistoryTimestamp(s.createdAt)),
                        ])
                    }
                    var out: [String: JSONValue] = [
                        "ok": .bool(true),
                        "thread_id": .string(tid),
                        "messages": .array(msgArr),
                    ]
                    if snippets.isEmpty {
                        out["note"] = .string("No stored user/assistant messages found for thread_id '\(tid)'.")
                    }
                    return DispatchOutcome(ok: true, detail: "Loaded \(snippets.count) messages for \(tid)", json: encodeToolJSON(out))
                }

                // Ensure prior unindexed sessions are indexed before querying.
                _ = try store.indexUnindexedThreads(excludingThreadID: thread.id)

                let query = ((try call.arguments.optionalString("query")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let limit = min(max(1, (try call.arguments.optionalInt("limit")) ?? 5), 20)

                if query.isEmpty {
                    let sessions = try store.listRecentSessions(excludingThreadID: thread.id, limit: limit)
                    let arr: [JSONValue] = sessions.map(Self.encodeSessionSummary)
                    var out: [String: JSONValue] = [
                        "ok": .bool(true),
                        "mode": .string("recent_sessions"),
                        "results": .array(arr),
                    ]
                    if sessions.isEmpty {
                        out["note"] = .string("No previous ctrl sessions recorded yet.")
                    }
                    return DispatchOutcome(ok: true, detail: "Listed \(sessions.count) recent sessions", json: encodeToolJSON(out))
                }

                let ftsHits = try store.searchHistory(query: query, limit: limit)
                let turnHits = try store.searchSessionTurns(query: query, excludingThreadID: thread.id, limit: limit)

                var seenThreads = Set<String>()
                var merged: [JSONValue] = []
                for hit in ftsHits {
                    if let tid = hit.threadID, tid == thread.id { continue }
                    if let tid = hit.threadID { seenThreads.insert(tid) }
                    var item: [String: JSONValue] = [
                        "summary": .string(hit.summary),
                        "apps": .string(hit.apps),
                        "tags": .string(hit.tags),
                        "time": .string(Self.formatHistoryTimestamp(hit.createdAt)),
                    ]
                    if let tid = hit.threadID { item["thread_id"] = .string(tid) }
                    merged.append(.object(item))
                    if merged.count >= limit { break }
                }
                if merged.count < limit {
                    for sess in turnHits {
                        guard seenThreads.insert(sess.threadID).inserted else { continue }
                        merged.append(Self.encodeSessionSummary(sess))
                        if merged.count >= limit { break }
                    }
                }

                var out: [String: JSONValue] = [
                    "ok": .bool(true),
                    "mode": .string("search"),
                    "query": .string(query),
                    "results": .array(merged),
                ]
                if merged.isEmpty {
                    let pastCount = try store.countPastSessions(excludingThreadID: thread.id)
                    out["past_sessions_count"] = .int(pastCount)
                    if pastCount > 0 {
                        out["note"] = .string("No past ctrl sessions matched '\(query)', though \(pastCount) past sessions exist. Call search_history with no query to browse recent sessions, or inspect a live app with open_app/windows/query_app/get_ax_elements if the user meant content in another app.")
                    } else {
                        out["note"] = .string("No past ctrl sessions recorded yet. If the user is referring to content inside an open or installed application, inspect that app directly using open_app, windows, query_app, or get_ax_elements.")
                    }
                }
                return DispatchOutcome(ok: true, detail: "Found \(merged.count) history entries", json: encodeToolJSON(out))

            case "skill":
                let action = (try call.arguments.requireString("action")).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                switch action {
                case "list":
                    let scan = skillStore.listIndex()
                    let items: [JSONValue] = scan.skills.map { s in
                        .object([
                            "name": .string(s.name),
                            "category": .string(s.category.rawValue),
                            "bundle_ids": .array(s.bundleIDs.map(JSONValue.string)),
                            "description": .string(s.description),
                            "updated": s.updatedAt.map(JSONValue.string) ?? .null,
                        ])
                    }
                    var out: [String: JSONValue] = [
                        "ok": .bool(true),
                        "skills": .array(items),
                    ]
                    if !scan.diagnostics.isEmpty {
                        out["diagnostics"] = .array(scan.diagnostics.map(JSONValue.string))
                    }
                    return DispatchOutcome(ok: true, detail: "Listed \(scan.skills.count) skill(s)", json: encodeToolJSON(out))

                case "read":
                    let name = try call.arguments.requireString("name")
                    do {
                        let doc = try skillStore.readSkill(name: name)
                        loadedSkillsInThread.insert(doc.metadata.name)
                        let out: [String: JSONValue] = [
                            "ok": .bool(true),
                            "name": .string(doc.metadata.name),
                            "category": .string(doc.metadata.category.rawValue),
                            "bundle_ids": .array(doc.metadata.bundleIDs.map(JSONValue.string)),
                            "description": .string(doc.metadata.description),
                            "updated": doc.metadata.updatedAt.map(JSONValue.string) ?? .null,
                            "content": .string(doc.body),
                        ]
                        return DispatchOutcome(ok: true, detail: "Read skill '\(doc.metadata.name)' (\(doc.body.count) chars)", json: encodeToolJSON(out))
                    } catch let err as SkillError {
                        let msg = "\(err)"
                        return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("skill_error"), "detail": .string(msg)]))
                    }

                case "write":
                    let name = try call.arguments.requireString("name")
                    let description = try call.arguments.requireString("description")
                    let content = try call.arguments.requireString("content")
                    let rawCategory = try call.arguments.optionalString("category")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    var parsedCategory: SkillCategory? = nil
                    if let rawCategory, !rawCategory.isEmpty {
                        guard let cat = SkillCategory(rawValue: rawCategory) else {
                            let msg = "Invalid skill category '\(rawCategory)'; expected app, preference, or workflow."
                            return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("invalid_arguments"), "detail": .string(msg)]))
                        }
                        parsedCategory = cat
                    }
                    let bundleIDs = (try call.arguments.optionalStringArray("bundle_ids")) ?? []

                    // Strictly validate BEFORE dry-run check so invalid writes fail loudly in every mode.
                    do {
                        let slug = try SkillStore.validateSlug(name)
                        _ = try SkillStore.validateDescription(description)
                        let trimmedBody = content.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmedBody.isEmpty else { throw SkillError.emptyBody }
                        guard trimmedBody.count <= SkillStore.maxBodyLength else {
                            throw SkillError.bodyTooLong(length: trimmedBody.count, max: SkillStore.maxBodyLength)
                        }
                        for bid in bundleIDs {
                            if SafetyGate.isExcluded(bundleID: bid, appName: nil, excludedBundleIDs: config.excludedBundleIDs) {
                                throw SkillError.excludedApp(bid)
                            }
                        }

                        if await environment.isDryRun {
                            let msg = "Dry-run: would save skill '\(slug)'"
                            return DispatchOutcome(ok: true, detail: msg, json: encodeToolJSON(["ok": .bool(true), "via": .string("dry-run"), "saved": .string(slug)]))
                        }

                        let doc = try skillStore.writeSkill(
                            name: slug,
                            description: description,
                            category: parsedCategory,
                            bundleIDs: bundleIDs,
                            body: trimmedBody,
                            excludedBundleIDs: config.excludedBundleIDs
                        )
                        loadedSkillsInThread.insert(doc.metadata.name)
                        let note = "Saved skill '\(doc.metadata.name)'. Its index entry will refresh in Zone 1 on the next thread."
                        let out: [String: JSONValue] = [
                            "ok": .bool(true),
                            "saved": .string(doc.metadata.name),
                            "path": .string(doc.metadata.filePath),
                            "note": .string(note),
                        ]
                        return DispatchOutcome(ok: true, detail: "Saved skill '\(doc.metadata.name)'", json: encodeToolJSON(out))
                    } catch let err as SkillError {
                        let msg = "\(err)"
                        return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("skill_error"), "detail": .string(msg)]))
                    }

                case "delete":
                    let name = try call.arguments.requireString("name")
                    do {
                        let slug = try SkillStore.validateSlug(name)
                        _ = try skillStore.readSkill(name: slug)
                        if await environment.isDryRun {
                            let msg = "Dry-run: would delete skill '\(slug)'"
                            return DispatchOutcome(ok: true, detail: msg, json: encodeToolJSON(["ok": .bool(true), "via": .string("dry-run"), "deleted": .string(slug)]))
                        }
                        try skillStore.deleteSkill(name: slug)
                        loadedSkillsInThread.remove(slug)
                        return DispatchOutcome(ok: true, detail: "Deleted skill '\(slug)' (backup kept in .history/)", json: encodeToolJSON(["ok": .bool(true), "deleted": .string(slug)]))
                    } catch let err as SkillError {
                        let msg = "\(err)"
                        return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("skill_error"), "detail": .string(msg)]))
                    }

                default:
                    let msg = "Unknown skill action '\(action)'; expected read, write, list, or delete."
                    return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("invalid_arguments"), "detail": .string(msg)]))
                }

            default:
                let msg = "Unknown tool '\(call.name)'. Use one of the declared tools."
                return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("unknown_tool"), "detail": .string(msg)]))
            }
        } catch {
            let msg = "\(error)"
            return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("invalid_arguments"), "detail": .string(msg)]))
        }
    }

    private func handleStaleTarget(_ res: ToolExecutionResult) async -> DispatchOutcome {
        var obj: [String: JSONValue] = [
            "ok": .bool(false),
            "error": .string("stale_target"),
            "detail": .string(res.detail),
        ]
        if let fresh = await environment.captureFrontmostAX(limit: ElementOrdering.defaultLimit) {
            thread.recordAXBaseline(appName: fresh.appName, bundleID: fresh.bundleID, tableID: fresh.tableID, elements: fresh.elements)
            let table = ElementOrdering.formatPromptTable(
                tableID: fresh.tableID, appName: fresh.appName, bundleID: fresh.bundleID,
                elements: fresh.elements, truncated: fresh.truncated
            )
            obj["refreshed_table_id"] = .string(fresh.tableID)
            obj["refreshed_ax"] = .string(table)
            return DispatchOutcome(
                ok: false,
                detail: res.detail,
                json: encodeToolJSON(obj),
                readSensitive: SafetyGate.isMessagingApp(appName: fresh.appName, bundleID: fresh.bundleID)
            )
        }
        return DispatchOutcome(ok: false, detail: res.detail, json: encodeToolJSON(obj))
    }

    private func executeTier0(_ action: Tier0Action) async -> ToolExecutionResult {
        switch action {
        case .cancel:
            await environment.releaseHeldInput()
            return ToolExecutionResult(ok: true, detail: "Stopped.", via: "tier0")
        case .scrollPage(let direction, let fraction, let pages):
            return await environment.scrollPage(direction: direction, fraction: fraction, pages: pages)
        case .keyChord(let combo):
            return await environment.keyChord(combo, repeatCount: 1)
        }
    }

    private func collectStream(
        messages: [ChatMessage],
        tools overrideTools: [ToolDefinition]? = nil,
        options: ChatRequestOptions,
        emitTextDeltas: Bool = false,
        onEvent: (@Sendable (TurnEvent) -> Void)?
    ) async throws -> ChatResponse {
        var final: ChatResponse?
        for try await event in inference.streamChat(messages: messages, tools: overrideTools ?? tools, options: options) {
            try Task.checkCancellation()
            switch event {
            case .textDelta(let delta):
                if emitTextDeltas {
                    onEvent?(.textDelta(delta))
                }
            case .reasoningDelta:
                break
            case .completed(let resp):
                final = resp
            }
        }
        guard let final else {
            throw InferenceError.truncatedStream("stream completed without final response")
        }
        return final
    }

    private static func encodeSessionSummary(_ s: SessionSummaryRecord) -> JSONValue {
        .object([
            "thread_id": .string(s.threadID),
            "time": .string(formatHistoryTimestamp(s.lastActivityAt)),
            "turn_count": .int(s.turnCount),
            "apps": .string(s.apps.joined(separator: ", ")),
            "summary": .string(s.summary),
            "recent_requests": .array(s.recentRequests.map(JSONValue.string)),
        ])
    }

    private static func formatHistoryTimestamp(_ unixTime: Double) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: Date(timeIntervalSince1970: unixTime))
    }

    // MARK: - History Balancing & Helpers

    private func appendAndPersistTool(call: ToolCall, json: String, redactDisk: Bool) {
        thread.appendToolResult(callID: call.id, name: call.name, jsonOutput: json)
        let persisted = redactDisk ? "{\"ok\":true,\"text\":\"[redacted clipboard]\"}" : json
        persistTurnSafe(role: "tool", content: persisted, toolCallID: call.id, toolName: call.name)
    }

    private func balanceSkippedTools(_ skipped: [ToolCall], reason: String) {
        for call in skipped {
            let payload = encodeToolJSON(["ok": .bool(false), "error": .string("skipped"), "detail": .string(reason)])
            appendAndPersistTool(call: call, json: payload, redactDisk: false)
        }
    }

    private func cancellationStatus() -> TurnStatus {
        if let reason = cancelReason, reason.hasPrefix("wall-clock timeout") {
            return .limitReached
        }
        return .cancelled
    }

    private func finishTurn(
        traceID: String,
        status: TurnStatus,
        userText: String,
        frontApp: String?,
        answer: String,
        speakText: String = "",
        printText: String = "",
        invocations: [RecordedToolInvocation],
        steps: Int,
        prompt: Int,
        cached: Int,
        completion: Int,
        ttft: Double?,
        startNanos: UInt64,
        error: String?,
        hadNarration: Bool
    ) -> TurnResult {
        let totalMs = elapsedMs(since: startNanos)
        recordTraceSafe(
            traceID: traceID, userText: userText, frontApp: frontApp,
            promptTokens: prompt, cachedTokens: cached, completionTokens: completion,
            ttftMs: ttft, totalMs: totalMs, toolInvocations: invocations,
            status: status, error: error
        )
        CtrlLogger.shared.info(
            "agent",
            "trace=\(traceID) status=\(status.rawValue) steps=\(steps) tools=\(invocations.count) ttft=\(ttft ?? -1)ms total=\(totalMs)ms cached=\(cached)/\(prompt)"
        )
        return TurnResult(
            traceID: traceID, status: status, answerText: answer,
            speakText: speakText, printText: printText,
            toolInvocations: invocations, steps: steps,
            promptTokens: prompt, cachedTokens: cached, completionTokens: completion,
            firstTTFTMs: ttft, totalMs: totalMs, error: error, hadPreToolNarration: hadNarration
        )
    }

    private func recordTraceSafe(
        traceID: String,
        userText: String,
        frontApp: String?,
        promptTokens: Int,
        cachedTokens: Int,
        completionTokens: Int,
        ttftMs: Double?,
        totalMs: Double,
        toolInvocations: [RecordedToolInvocation],
        status: TurnStatus,
        error: String?
    ) {
        let detailJSON: String? = {
            let enc = JSONEncoder()
            enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            guard let d = try? enc.encode(toolInvocations) else { return nil }
            return String(decoding: d, as: UTF8.self)
        }()
        let rec = TraceRecord(
            id: traceID, threadID: thread.id, userText: userText, frontApp: frontApp,
            promptTokens: promptTokens, cachedTokens: cachedTokens, completionTokens: completionTokens,
            ttftMs: ttftMs, totalMs: totalMs, toolCallsCount: toolInvocations.count,
            status: status.rawValue, error: error, detailJSON: detailJSON
        )
        do {
            try store.recordTrace(rec)
        } catch {
            CtrlLogger.shared.error("agent", "Failed to persist trace \(traceID): \(error)")
        }
    }

    private func persistTurnSafe(role: String, content: String?, toolCallID: String? = nil, toolName: String? = nil) {
        let turn = StoredTurnRecord(
            threadID: thread.id, role: role, content: content,
            toolCallID: toolCallID, toolName: toolName
        )
        do {
            try store.appendTurn(turn)
        } catch {
            CtrlLogger.shared.error("agent", "Failed to persist turn (\(role)): \(error)")
        }
    }

    private func encodeExecResult(_ res: ToolExecutionResult) -> String {
        var obj: [String: JSONValue] = [
            "ok": .bool(res.ok),
            "via": .string(res.via),
            "detail": .string(res.detail),
        ]
        if let code = res.errorCode { obj["error"] = .string(code) }
        return encodeToolJSON(obj)
    }

    private func encodeToolJSON(_ dict: [String: JSONValue]) -> String {
        (try? JSONValue.object(dict).canonicalJSONString()) ?? "{\"ok\":false}"
    }

    private func extractUserText(_ msg: ChatMessage) -> String? {
        if case .user(let parts) = msg {
            return parts.compactMap { if case .text(let s) = $0 { return s } else { return nil } }.joined(separator: "\n")
        }
        return nil
    }

    private func elapsedMs(since startNanos: UInt64) -> Double {
        (Double(DispatchTime.now().uptimeNanoseconds &- startNanos) / 1_000_000.0 * 10).rounded() / 10
    }

    private static func newTraceID() -> String {
        "tr_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
    }
}
