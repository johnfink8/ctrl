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

extension OpenAIClient: InferenceBackend {}
extension AnthropicClient: InferenceBackend {}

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
    func captureAndDeliverImage(
        scope: String,
        appName: String?,
        shotID: String?,
        crop: NormalizedCropRect?,
        tableID: String?,
        elementID: Int?,
        paddingPt: Double,
        deliver: String,
        maxEdge: Int,
        excludedBundleIDs: [String]
    ) async -> ToolExecutionResult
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
    func axReadText(tableID: String, elementID: Int, offset: Int, maxChars: Int) async -> ToolExecutionResult
    func axSelectText(tableID: String, elementID: Int, location: Int?, length: Int?, matchText: String?, occurrence: Int, selectLine: Bool, line: Int?, endLine: Int?) async -> ToolExecutionResult
    func axInsertText(tableID: String, elementID: Int, text: String, afterText: String?, beforeText: String?, line: Int?, atLineEnd: Bool, occurrence: Int?) async -> ToolExecutionResult
    func axReplaceSelection(tableID: String, elementID: Int, text: String) async -> ToolExecutionResult
    func axCopyElementText(tableID: String, elementID: Int, entireField: Bool, toClipboard: Bool) async -> ToolExecutionResult
    func axPasteElementText(tableID: String, elementID: Int, explicitText: String?) async -> ToolExecutionResult
    func captureSurroundingState(appName: String?, excludedBundleIDs: [String]) async -> SurroundingStateSnapshot?
    func keyChord(_ combo: String, repeatCount: Int) async -> ToolExecutionResult
    func typeText(_ text: String) async -> ToolExecutionResult
    func openApp(_ name: String) async -> ToolExecutionResult
    func openURL(_ url: String) async -> ToolExecutionResult
    func queryApp(_ app: String) async -> AppQueryResult
    func runCommand(_ command: String, cwd: String?, timeoutSeconds: Int) async -> CommandRunResult
    func readClipboard() async -> ToolExecutionResult
    func setClipboard(_ text: String) async -> ToolExecutionResult
    func writeClipboardImageFile(path: String) async -> ToolExecutionResult
    func scrollAtPointer(dyPx: Int) async -> ToolExecutionResult
    func scrollPage(direction: Int, fraction: Double, pages: Int) async -> ToolExecutionResult
    func listMenuItems(appName: String?, filter: String?, limit: Int) async -> (appName: String, items: [MenuItemInfo], truncated: Bool)?
    func clickMenuItem(appName: String?, path: String) async -> ToolExecutionResult
    func listWindows(appName: String?, excludedBundleIDs: [String]) async -> [WindowInfo]
    func focusWindow(appName: String, titleContains: String) async -> ToolExecutionResult
    func browserAction(action: String, app: String?, tabIndex: Int?, titleContains: String?, filter: String?) async -> BrowserActionResult
    func runningAppNames(excluding excludedBundleIDs: [String]) async -> [String]
    func touchShot(id: String) async -> Bool
    func touchShot(id: String, refreshedFrom freshID: String?) async -> Bool
    func controlSession(action: SessionControlAction, reason: String?) async -> ToolExecutionResult
    func resetCancellation() async
    func releaseHeldInput() async
    func resolveBundleID(for appName: String) async -> String?
    func resolveAppNames(forBundleIDs bundleIDs: [String]) async -> [String]
}

public extension DesktopEnvironment {
    var hasScreenCapturePermission: Bool { false }
    func resolveBundleID(for appName: String) async -> String? { nil }
    func resolveAppNames(forBundleIDs bundleIDs: [String]) async -> [String] { [] }
    func touchShot(id: String) async -> Bool { true }
    func touchShot(id: String, refreshedFrom freshID: String?) async -> Bool {
        await touchShot(id: id)
    }
    func controlSession(action: SessionControlAction, reason: String?) async -> ToolExecutionResult {
        ToolExecutionResult(ok: true, detail: "Session control: \(action.rawValue)", via: "stub", data: ["action": action.rawValue])
    }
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
    func captureAndDeliverImage(
        scope: String,
        appName: String?,
        shotID: String?,
        crop: NormalizedCropRect?,
        tableID: String?,
        elementID: Int?,
        paddingPt: Double,
        deliver: String,
        maxEdge: Int,
        excludedBundleIDs: [String]
    ) async -> ToolExecutionResult {
        ToolExecutionResult(ok: false, errorCode: "capture_unavailable", detail: "Image capture unavailable in this environment.", via: "none")
    }
    func writeClipboardImageFile(path: String) async -> ToolExecutionResult {
        ToolExecutionResult(ok: false, errorCode: "clipboard_unavailable", detail: "Clipboard image writing unavailable in this environment.", via: "none")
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
    func runCommand(_ command: String, cwd: String?, timeoutSeconds: Int) async -> CommandRunResult {
        CommandRunResult(ok: false, exitCode: -1, error: "Command execution unavailable in this environment.")
    }
    func axReadText(tableID: String, elementID: Int, offset: Int, maxChars: Int) async -> ToolExecutionResult {
        ToolExecutionResult(ok: false, errorCode: "ax_text_unavailable", detail: "ax_text unavailable in this environment.", via: "none")
    }
    func axSelectText(tableID: String, elementID: Int, location: Int?, length: Int?, matchText: String?, occurrence: Int, selectLine: Bool, line: Int?, endLine: Int?) async -> ToolExecutionResult {
        ToolExecutionResult(ok: false, errorCode: "ax_text_unavailable", detail: "ax_text unavailable in this environment.", via: "none")
    }
    func axInsertText(tableID: String, elementID: Int, text: String, afterText: String?, beforeText: String?, line: Int?, atLineEnd: Bool, occurrence: Int?) async -> ToolExecutionResult {
        ToolExecutionResult(ok: false, errorCode: "ax_text_unavailable", detail: "ax_text unavailable in this environment.", via: "none")
    }
    func axReplaceSelection(tableID: String, elementID: Int, text: String) async -> ToolExecutionResult {
        ToolExecutionResult(ok: false, errorCode: "ax_text_unavailable", detail: "ax_text unavailable in this environment.", via: "none")
    }
    func axCopyElementText(tableID: String, elementID: Int, entireField: Bool, toClipboard: Bool) async -> ToolExecutionResult {
        ToolExecutionResult(ok: false, errorCode: "ax_text_unavailable", detail: "ax_text unavailable in this environment.", via: "none")
    }
    func axPasteElementText(tableID: String, elementID: Int, explicitText: String?) async -> ToolExecutionResult {
        ToolExecutionResult(ok: false, errorCode: "ax_text_unavailable", detail: "ax_text unavailable in this environment.", via: "none")
    }
    func captureSurroundingState(appName: String?, excludedBundleIDs: [String]) async -> SurroundingStateSnapshot? { nil }
}

/// Live macOS desktop environment backed by `AXSearch`, `ScreenCapturer`, `DesktopExecutor`, `Apps`, and `AppQuery`.
public actor LiveDesktopEnvironment: DesktopEnvironment {
    private struct StoredShot {
        let id: String
        var mapping: Mapping
        let targetPID: pid_t?
        let cropped: Bool
        let frameHash: String
        let appName: String?
        let bundleID: String?
        var captureScope: CaptureScope
        /// Deterministic capture-time screen state (frontmost app, window id/bounds/title, scroll offset, navEpoch).
        var freshnessState: ShotScreenState
        /// 256×160 luma grid captured alongside the screenshot for silent visual layout-shift detection.
        var lumaGrid: [UInt8]?
        /// Front-to-back occluding windows at capture time for full-display occlusion verification.
        var windowsAtCapture: [(pid: pid_t, owner: String?, rect: CGRect)]
    }

    private let executor: DesktopExecutor
    private let capturer = ScreenCapturer()
    private let onSessionControl: (@Sendable (SessionControlAction, String?) -> Void)?
    private var tables = ElementTableStore<AXNode>(capacity: 8)
    private var shots: [StoredShot] = []
    private var shotCounter = 0
    private var navEpoch = 0
    private var lastNavReason = ""

    private func bumpNavEpoch(_ reason: String) {
        navEpoch += 1
        lastNavReason = reason
    }

    private func captureFreshnessState(
        targetPID: pid_t?,
        targetAppName: String?,
        cropped: Bool
    ) -> ShotScreenState {
        let own = ProcessInfo.processInfo.processIdentifier
        let liveFront = Apps.frontmost
        let frontPID: Int32? = (liveFront != nil && liveFront!.processIdentifier != own) ? liveFront!.processIdentifier : nil
        let frontName: String? = (frontPID != nil) ? liveFront?.localizedName : nil
        let metaPID = targetPID ?? frontPID
        let meta = metaPID.flatMap { Apps.activeWindowMeta(pid: $0) }
        let scrollSig = metaPID.flatMap { Apps.scrollSignature(pid: $0) }
        return ShotScreenState(
            frontmostPID: frontPID,
            frontmostAppName: frontName,
            targetPID: targetPID,
            targetAppName: targetAppName,
            cropped: cropped,
            windowNumber: meta?.windowNumber,
            windowTitle: meta?.title,
            windowBounds: meta?.bounds,
            scrollSignature: scrollSig,
            navEpoch: navEpoch
        )
    }

    public init(
        dryRun: Bool = false,
        onSessionControl: (@Sendable (SessionControlAction, String?) -> Void)? = nil
    ) {
        self.executor = DesktopExecutor(dryRun: dryRun)
        self.onSessionControl = onSessionControl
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

    public func resolveAppNames(forBundleIDs bundleIDs: [String]) -> [String] {
        var names = Set<String>()
        for bid in bundleIDs {
            if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bid).first,
               let name = running.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                names.insert(name)
            }
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
                let stem = url.deletingPathExtension().lastPathComponent
                if !stem.isEmpty { names.insert(stem) }
                if let bundle = Bundle(url: url) {
                    for key in ["CFBundleDisplayName", "CFBundleName"] {
                        if let val = bundle.object(forInfoDictionaryKey: key) as? String, !val.isEmpty {
                            names.insert(val)
                        }
                    }
                }
            }
        }
        return names.sorted()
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
            let freshnessState = captureFreshnessState(
                targetPID: targetApp?.processIdentifier,
                targetAppName: targetApp?.localizedName,
                cropped: res.cropped
            )
            let capturedStack = res.cropped ? [] : Apps.occludingWindowsSnapshot(excludingOwnPID: own)
            let stored = StoredShot(
                id: shotID,
                mapping: res.mapping,
                targetPID: targetApp?.processIdentifier,
                cropped: res.cropped,
                frameHash: res.frameHash,
                appName: targetApp?.localizedName,
                bundleID: targetApp?.bundleIdentifier,
                captureScope: scope,
                freshnessState: freshnessState,
                lumaGrid: res.lumaGrid,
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

    public func captureAndDeliverImage(
        scope rawScope: String,
        appName: String?,
        shotID: String?,
        crop: NormalizedCropRect?,
        tableID: String?,
        elementID: Int?,
        paddingPt: Double,
        deliver rawDeliver: String,
        maxEdge: Int,
        excludedBundleIDs: [String]
    ) async -> ToolExecutionResult {
        let scope = rawScope.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let deliver = rawDeliver.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let validScopes: Set<String> = ["window", "display", "region", "element"]
        guard validScopes.contains(scope) else {
            return ToolExecutionResult(ok: false, errorCode: "invalid_arguments", detail: "Invalid capture_image scope '\(rawScope)'; expected window, display, region, or element.", via: "none")
        }
        let validDelivers: Set<String> = ["clipboard", "file", "both"]
        guard validDelivers.contains(deliver) else {
            return ToolExecutionResult(ok: false, errorCode: "invalid_arguments", detail: "Invalid capture_image deliver '\(rawDeliver)'; expected clipboard, file, or both.", via: "none")
        }
        guard (256...3840).contains(maxEdge) else {
            return ToolExecutionResult(ok: false, errorCode: "invalid_arguments", detail: "capture_image max_edge (\(maxEdge)) must be within 256...3840.", via: "none")
        }
        guard paddingPt.isFinite, (0.0...64.0).contains(paddingPt) else {
            return ToolExecutionResult(ok: false, errorCode: "invalid_arguments", detail: "capture_image padding_pt (\(paddingPt)) must be finite and within 0...64.", via: "none")
        }

        let trimmedApp = appName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitApp = (trimmedApp?.isEmpty == false) ? trimmedApp : nil
        let trimmedShotID = shotID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitShotID = (trimmedShotID?.isEmpty == false) ? trimmedShotID : nil

        // Validate scope-specific parameters and Excluded Apps BEFORE checking dryRun so invalid
        // arguments and policy violations always fail loudly.
        if let explicitApp {
            let bid = await resolveBundleID(for: explicitApp)
            if SafetyGate.isExcluded(bundleID: bid, appName: explicitApp, excludedBundleIDs: excludedBundleIDs) {
                return ToolExecutionResult(ok: false, errorCode: "safety_denied", detail: "App '\(explicitApp)' is in Excluded Apps (never captured).", via: "none")
            }
        }

        if scope == "region" {
            guard let crop else {
                return ToolExecutionResult(ok: false, errorCode: "invalid_arguments", detail: "capture_image(scope=\"region\") requires x, y, w, and h in norm1000 (0..1000).", via: "none")
            }
            do {
                _ = try ScreenCapturer.cropNormalizedRect(imageWidth: 1000, imageHeight: 1000, crop: crop)
            } catch {
                return ToolExecutionResult(ok: false, errorCode: "invalid_crop", detail: "\(error)", via: "none")
            }
            if explicitApp == nil, let sid = explicitShotID, resolveShot(sid) == nil {
                return ToolExecutionResult(ok: false, errorCode: "no_screenshot", detail: "Unknown shot_id '\(sid)'. Call look_at_screen first or omit shot_id.", via: "none")
            }
        }

        var elementEntry: ElementEntry<AXNode>? = nil
        if scope == "element" {
            guard let tid = tableID?.trimmingCharacters(in: .whitespacesAndNewlines), !tid.isEmpty,
                  let eid = elementID else {
                return ToolExecutionResult(ok: false, errorCode: "invalid_arguments", detail: "capture_image(scope=\"element\") requires table_id and element_id.", via: "none")
            }
            guard let entry = tables.lookup(table: tid, n: eid) else {
                return ToolExecutionResult(ok: false, errorCode: "stale_target", detail: "Unknown table_id '\(tid)' or element #\(eid).", via: "none")
            }
            if let owningApp = NSRunningApplication(processIdentifier: entry.snapshot.pid),
               SafetyGate.isExcluded(bundleID: owningApp.bundleIdentifier, appName: owningApp.localizedName, excludedBundleIDs: excludedBundleIDs) {
                return ToolExecutionResult(ok: false, errorCode: "safety_denied", detail: "Element #\(eid) belongs to Excluded App '\(owningApp.localizedName ?? owningApp.bundleIdentifier ?? "excluded")'.", via: "none")
            }
            elementEntry = entry
        }

        if executor.dryRun {
            return ToolExecutionResult(
                ok: true,
                detail: "Dry-run: would capture \(scope) PNG and deliver to \(deliver)",
                via: "dry-run",
                data: [
                    "scope": scope,
                    "deliver": deliver,
                    "max_edge": "\(maxEdge)",
                ]
            )
        }

        guard ScreenCapturer.hasPermission else {
            return ToolExecutionResult(
                ok: false,
                errorCode: "no_permission",
                detail: "Screen Recording permission is not granted. Open ctrl Settings → Safety & Permissions to enable Screen Recording.",
                via: "none"
            )
        }

        let own = ProcessInfo.processInfo.processIdentifier
        var targetApp: NSRunningApplication? = nil
        if let explicitApp {
            guard let found = BrowserInspector.findRunningBrowserApp(explicitApp) ?? Apps.find(explicitApp) else {
                return ToolExecutionResult(ok: false, errorCode: "app_not_found", detail: "Running app '\(explicitApp)' not found.", via: "none")
            }
            if SafetyGate.isExcluded(bundleID: found.bundleIdentifier, appName: found.localizedName, excludedBundleIDs: excludedBundleIDs) {
                return ToolExecutionResult(ok: false, errorCode: "safety_denied", detail: "App '\(found.localizedName ?? explicitApp)' is in Excluded Apps (never captured).", via: "none")
            }
            targetApp = found
        }

        let captureScope: CaptureScope
        var cropNorm1000: NormalizedCropRect? = nil

        switch scope {
        case "window":
            if let targetApp {
                captureScope = .appWindow(pid: targetApp.processIdentifier)
            } else {
                if let front = Apps.frontmost, front.processIdentifier != own,
                   SafetyGate.isExcluded(bundleID: front.bundleIdentifier, appName: front.localizedName, excludedBundleIDs: excludedBundleIDs) {
                    return ToolExecutionResult(ok: false, errorCode: "safety_denied", detail: "Frontmost app '\(front.localizedName ?? front.bundleIdentifier ?? "excluded")' is in Excluded Apps (never captured).", via: "none")
                }
                captureScope = .frontmostWindow
            }

        case "display":
            captureScope = .display(nil)

        case "region":
            guard let crop else {
                return ToolExecutionResult(ok: false, errorCode: "invalid_arguments", detail: "capture_image(scope=\"region\") requires x, y, w, and h.", via: "none")
            }
            if let targetApp {
                captureScope = .appWindow(pid: targetApp.processIdentifier)
                cropNorm1000 = crop
            } else if let sid = explicitShotID, let shot = resolveShot(sid) {
                if SafetyGate.isExcluded(bundleID: shot.bundleID, appName: shot.appName, excludedBundleIDs: excludedBundleIDs) {
                    return ToolExecutionResult(ok: false, errorCode: "safety_denied", detail: "Shot '\(sid)' belongs to an Excluded App (never captured).", via: "none")
                }
                if shot.cropped, let pid = shot.targetPID {
                    captureScope = .appWindow(pid: pid)
                    cropNorm1000 = crop
                } else {
                    let tl = shot.mapping.norm1000ToGlobal(crop.x, crop.y)
                    let br = shot.mapping.norm1000ToGlobal(crop.x + crop.w, crop.y + crop.h)
                    captureScope = .region(CGRect(x: tl.x, y: tl.y, width: br.x - tl.x, height: br.y - tl.y))
                }
            } else {
                let mapping = Displays.mapping(for: Displays.main)
                let tl = mapping.norm1000ToGlobal(crop.x, crop.y)
                let br = mapping.norm1000ToGlobal(crop.x + crop.w, crop.y + crop.h)
                captureScope = .region(CGRect(x: tl.x, y: tl.y, width: br.x - tl.x, height: br.y - tl.y))
            }

        case "element":
            guard let entry = elementEntry else {
                return ToolExecutionResult(ok: false, errorCode: "stale_target", detail: "Element handle not available.", via: "none")
            }
            if let reason = ElementCheck.changed(entry.snapshot, AXSearch.snapshot(entry.ref)) {
                return ToolExecutionResult(ok: false, errorCode: "stale_target", detail: "Element #\(entry.info.n ?? 0) is stale: \(reason)", via: "none")
            }
            let rawFrame: CGRect? = entry.ref.frame ?? entry.snapshot.center.map { _ in
                CGRect(x: entry.info.x, y: entry.info.y, width: entry.info.w, height: entry.info.h)
            }
            guard let frame = rawFrame, frame.width >= 2, frame.height >= 2 else {
                return ToolExecutionResult(ok: false, errorCode: "invalid_crop", detail: "Element #\(entry.info.n ?? 0) has no valid on-screen bounding box.", via: "none")
            }
            let padded = frame.insetBy(dx: -paddingPt, dy: -paddingPt)
            // If the element sits inside its app's active window, capture that window directly and crop
            // so occluded windows still capture cleanly without switching focus away from Antigravity.
            if let win = Apps.activeWindowBounds(pid: entry.snapshot.pid), win.w > 2, win.h > 2 {
                let winRect = CGRect(x: win.x, y: win.y, width: win.w, height: win.h)
                if winRect.insetBy(dx: -2, dy: -2).contains(frame) {
                    let clipped = padded.intersection(winRect)
                    if !clipped.isNull, clipped.width >= 2, clipped.height >= 2 {
                        captureScope = .appWindow(pid: entry.snapshot.pid)
                        cropNorm1000 = NormalizedCropRect(
                            x: Double((clipped.minX - winRect.minX) / winRect.width) * 1000.0,
                            y: Double((clipped.minY - winRect.minY) / winRect.height) * 1000.0,
                            w: Double(clipped.width / winRect.width) * 1000.0,
                            h: Double(clipped.height / winRect.height) * 1000.0
                        )
                    } else {
                        captureScope = .region(padded)
                    }
                } else {
                    captureScope = .region(padded)
                }
            } else {
                captureScope = .region(padded)
            }

        default:
            return ToolExecutionResult(ok: false, errorCode: "invalid_arguments", detail: "Unsupported capture_image scope '\(scope)'.", via: "none")
        }

        do {
            let captured = try await capturer.capture(
                scope: captureScope,
                maxEdge: maxEdge,
                format: .png,
                cropNorm1000: cropNorm1000,
                redactSecureFields: true,
                excludedBundleIDs: excludedBundleIDs
            )
            guard let pngData = captured.png, !pngData.isEmpty else {
                return ToolExecutionResult(ok: false, errorCode: "png_encode_failed", detail: "PNG capture produced empty image data.", via: "none")
            }

            var clipboardWritten = false
            var savedPath: String? = nil

            if deliver == "clipboard" || deliver == "both" {
                let clipRes = executor.writeClipboardImage(pngData: pngData)
                guard clipRes.ok else {
                    return ToolExecutionResult(
                        ok: false,
                        errorCode: clipRes.errorCode ?? "clipboard_write_failed",
                        detail: clipRes.detail,
                        via: clipRes.via
                    )
                }
                clipboardWritten = true
            }
            if deliver == "file" || deliver == "both" {
                let url = try DesktopExecutor.saveCapturedPNG(pngData)
                savedPath = url.path
            }

            var data: [String: String] = [
                "scope": scope,
                "deliver": deliver,
                "width": "\(captured.width)",
                "height": "\(captured.height)",
                "bytes": "\(pngData.count)",
                "redacted_fields": "\(captured.redactedFieldCount)",
                "capture_ms": "\(captured.captureMs)",
                "clipboard_written": clipboardWritten ? "true" : "false",
            ]
            if let savedPath { data["file_path"] = savedPath }

            var targets: [String] = []
            if clipboardWritten { targets.append("clipboard (PNG+TIFF)") }
            if let savedPath { targets.append(savedPath) }
            let detail = "Captured \(captured.width)x\(captured.height) PNG (\(pngData.count)B) -> \(targets.joined(separator: " + "))"
            return ToolExecutionResult(ok: true, detail: detail, via: "screencapturekit-png", data: data)
        } catch {
            return ToolExecutionResult(ok: false, errorCode: "capture_failed", detail: "\(error)", via: "none")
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
    ) async -> ToolExecutionResult {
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

        // Deterministic stale-screenshot guard (app switches, nav/scroll epochs, window identity/bounds/title, scrollbar drift).
        if shot.freshnessState.navEpoch != navEpoch {
            let reason = ShotFreshnessGuard.evaluate(
                captured: shot.freshnessState,
                current: ShotScreenState(navEpoch: navEpoch),
                shotID: shot.id,
                lastNavReason: lastNavReason
            ).staleReason ?? "Stale screenshot '\(shot.id)'."
            return ToolExecutionResult(ok: false, errorCode: "stale_screenshot", detail: reason, via: "shot-freshness-guard")
        }
        if !executor.dryRun {
            let liveState = captureFreshnessState(
                targetPID: shot.targetPID,
                targetAppName: shot.appName,
                cropped: shot.cropped
            )
            if case .stale(let reason) = ShotFreshnessGuard.evaluate(
                captured: shot.freshnessState,
                current: liveState,
                shotID: shot.id,
                lastNavReason: lastNavReason
            ) {
                return ToolExecutionResult(ok: false, errorCode: "stale_screenshot", detail: reason, via: "shot-freshness-guard")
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

        // Lightweight (~20ms) area-averaged luma-grid verification catches silent in-window layout shifts,
        // newly streamed content, or modals even when app/window title/bounds did not change.
        // If a diff triggers, confirm once after 60 ms so transient hover/redraw flicker never causes false refusals.
        if !executor.dryRun, let beforeGrid = shot.lumaGrid {
            let normStart: (x: Double, y: Double) = coordinateSpace == .norm1000
                ? (x, y)
                : (x / Double(max(1, shot.mapping.shotW)) * 1000.0, y / Double(max(1, shot.mapping.shotH)) * 1000.0)
            let normDest: (x: Double, y: Double)? = (action.lowercased() == "drag" && toX != nil && toY != nil)
                ? (coordinateSpace == .norm1000
                    ? (toX!, toY!)
                    : (toX! / Double(max(1, shot.mapping.shotW)) * 1000.0, toY! / Double(max(1, shot.mapping.shotH)) * 1000.0))
                : nil
            if let afterGrid = await capturer.captureLumaGrid(scope: shot.captureScope, maxEdge: 640, excludedBundleIDs: excludedBundleIDs),
               case .stale(let firstReason) = ShotFreshnessGuard.compareLumaGrids(
                   before: beforeGrid,
                   after: afterGrid,
                   shotID: shot.id,
                   normPoint: normStart,
                   destNormPoint: normDest
               ) {
                try? await Task.sleep(nanoseconds: 60_000_000)
                let confirmedReason: String?
                if let confirmGrid = await capturer.captureLumaGrid(scope: shot.captureScope, maxEdge: 640, excludedBundleIDs: excludedBundleIDs) {
                    confirmedReason = ShotFreshnessGuard.compareLumaGrids(
                        before: beforeGrid,
                        after: confirmGrid,
                        shotID: shot.id,
                        normPoint: normStart,
                        destNormPoint: normDest
                    ).staleReason
                } else {
                    confirmedReason = firstReason
                }
                if let reason = confirmedReason {
                    return ToolExecutionResult(ok: false, errorCode: "stale_screenshot", detail: reason, via: "shot-visual-guard")
                }
            }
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

    public func axReadText(tableID: String, elementID: Int, offset: Int, maxChars: Int) -> ToolExecutionResult {
        guard let entry = tables.lookup(table: tableID, n: elementID) else {
            return ToolExecutionResult(ok: false, errorCode: "stale_target", detail: "Unknown table_id '\(tableID)' or element #\(elementID)", via: "none")
        }
        return executor.axReadText(entry: entry, offset: offset, maxChars: maxChars)
    }

    public func axSelectText(tableID: String, elementID: Int, location: Int?, length: Int?, matchText: String?, occurrence: Int, selectLine: Bool, line: Int?, endLine: Int?) -> ToolExecutionResult {
        guard let entry = tables.lookup(table: tableID, n: elementID) else {
            return ToolExecutionResult(ok: false, errorCode: "stale_target", detail: "Unknown table_id '\(tableID)' or element #\(elementID)", via: "none")
        }
        return executor.axSelectText(entry: entry, location: location, length: length, matchText: matchText, occurrence: occurrence, selectLine: selectLine, line: line, endLine: endLine)
    }

    public func axInsertText(tableID: String, elementID: Int, text: String, afterText: String?, beforeText: String?, line: Int?, atLineEnd: Bool, occurrence: Int?) -> ToolExecutionResult {
        guard let entry = tables.lookup(table: tableID, n: elementID) else {
            return ToolExecutionResult(ok: false, errorCode: "stale_target", detail: "Unknown table_id '\(tableID)' or element #\(elementID)", via: "none")
        }
        return executor.axInsertText(entry: entry, text: text, afterText: afterText, beforeText: beforeText, line: line, atLineEnd: atLineEnd, occurrence: occurrence)
    }

    public func axReplaceSelection(tableID: String, elementID: Int, text: String) -> ToolExecutionResult {
        guard let entry = tables.lookup(table: tableID, n: elementID) else {
            return ToolExecutionResult(ok: false, errorCode: "stale_target", detail: "Unknown table_id '\(tableID)' or element #\(elementID)", via: "none")
        }
        return executor.axReplaceSelection(entry: entry, text: text)
    }

    public func axCopyElementText(tableID: String, elementID: Int, entireField: Bool, toClipboard: Bool) -> ToolExecutionResult {
        guard let entry = tables.lookup(table: tableID, n: elementID) else {
            return ToolExecutionResult(ok: false, errorCode: "stale_target", detail: "Unknown table_id '\(tableID)' or element #\(elementID)", via: "none")
        }
        return executor.axCopyElementText(entry: entry, entireField: entireField, toClipboard: toClipboard)
    }

    public func axPasteElementText(tableID: String, elementID: Int, explicitText: String?) -> ToolExecutionResult {
        guard let entry = tables.lookup(table: tableID, n: elementID) else {
            return ToolExecutionResult(ok: false, errorCode: "stale_target", detail: "Unknown table_id '\(tableID)' or element #\(elementID)", via: "none")
        }
        return executor.axPasteElementText(entry: entry, explicitText: explicitText)
    }

    public func captureSurroundingState(appName: String?, excludedBundleIDs: [String]) -> SurroundingStateSnapshot? {
        SurroundingStateInspector.capture(appName: appName, excludedBundleIDs: excludedBundleIDs)
    }

    public func keyChord(_ combo: String, repeatCount: Int = 1) -> ToolExecutionResult {
        let res = executor.keyChord(combo, repeatCount: repeatCount)
        if res.ok {
            let norm = combo.lowercased().replacingOccurrences(of: " ", with: "")
            let navChords: Set<String> = [
                "cmd+tab", "cmd+shift+tab", "cmd+`", "cmd+w", "cmd+t", "cmd+n",
                "cmd+shift+]", "cmd+shift+[", "ctrl+tab", "ctrl+shift+tab",
                "pageup", "pagedown",
            ]
            if navChords.contains(norm) {
                bumpNavEpoch("key_chord(\(combo))")
            }
        }
        return res
    }
    public func typeText(_ text: String) -> ToolExecutionResult { executor.typeText(text) }
    public func openApp(_ name: String) -> ToolExecutionResult {
        let beforePID = Apps.frontmost?.processIdentifier
        let beforeName = Apps.frontmost?.localizedName?.lowercased()
        let beforeBid = Apps.frontmost?.bundleIdentifier?.lowercased()
        let res = executor.openApp(name)
        if res.ok {
            let afterPID = Apps.frontmost?.processIdentifier
            let q = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let sameApp = (executor.dryRun && (beforeName == q || beforeBid == q)) || (!executor.dryRun && beforePID != nil && afterPID == beforePID)
            if !sameApp {
                bumpNavEpoch("switched app to \(name)")
            }
        }
        return res
    }
    public func openURL(_ url: String) -> ToolExecutionResult {
        let res = executor.openURL(url)
        if res.ok { bumpNavEpoch("opened URL") }
        return res
    }
    public func queryApp(_ app: String) -> AppQueryResult { AppQuery.query(app: app) }
    public func runCommand(_ command: String, cwd: String?, timeoutSeconds: Int) async -> CommandRunResult {
        await CommandRunner.run(command: command, cwd: cwd, timeoutSeconds: timeoutSeconds, dryRun: executor.dryRun)
    }
    public func readClipboard() -> ToolExecutionResult { executor.readClipboard() }
    public func setClipboard(_ text: String) -> ToolExecutionResult { executor.setClipboard(text) }
    public func writeClipboardImageFile(path: String) -> ToolExecutionResult { executor.writeClipboardImageFile(atPath: path) }

    public func scrollAtPointer(dyPx: Int) -> ToolExecutionResult {
        let p = Displays.pointer
        let display = Displays.containing(p) ?? Displays.main
        let mapping = Displays.mapping(for: display)
        let norm = mapping.globalToNorm1000(Double(p.x), Double(p.y)) ?? (500, 500)
        let res = executor.scrollNorm1000(nx: Double(norm.x), ny: Double(norm.y), dxPx: 0, dyPx: dyPx, mapping: mapping)
        if res.ok { bumpNavEpoch("scrolled viewport") }
        return res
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
        if last.ok { bumpNavEpoch("scrolled page") }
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
        let res = WindowInspector.focusWindow(appName: appName, titleContains: titleContains, dryRun: executor.dryRun)
        if res.ok { bumpNavEpoch("focused window '\(titleContains)' in \(appName)") }
        return res
    }

    public func browserAction(action: String, app: String?, tabIndex: Int?, titleContains: String?, filter: String?) -> BrowserActionResult {
        switch action.lowercased() {
        case "tabs":
            return BrowserInspector.listTabs(app: app)
        case "switch_tab":
            let res = BrowserInspector.switchTab(app: app, tabIndex: tabIndex, titleContains: titleContains, dryRun: executor.dryRun)
            if res.ok { bumpNavEpoch("switched browser tab") }
            return res
        case "close_tab":
            let res = BrowserInspector.closeTab(app: app, tabIndex: tabIndex, titleContains: titleContains, dryRun: executor.dryRun)
            if res.ok { bumpNavEpoch("closed browser tab") }
            return res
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
    /// When `refreshedFrom` names the just-captured duplicate shot whose frame matched `id`, copies its live
    /// freshness metadata (navEpoch, frontmost app, window bounds/title/scroll, lumaGrid) onto `id` so
    /// reusing a cached Zone 2 screenshot after returning to an app never falsely fails as stale.
    public func touchShot(id: String) -> Bool {
        touchShot(id: id, refreshedFrom: nil)
    }

    public func touchShot(id: String, refreshedFrom freshID: String?) -> Bool {
        guard let idx = shots.lastIndex(where: { $0.id == id }) else { return false }
        var entry = shots.remove(at: idx)
        if let freshID, freshID != id, let fIdx = shots.lastIndex(where: { $0.id == freshID }) {
            let fresh = shots.remove(at: fIdx)
            entry.mapping = fresh.mapping
            entry.captureScope = fresh.captureScope
            entry.freshnessState = fresh.freshnessState
            entry.lumaGrid = fresh.lumaGrid
            entry.windowsAtCapture = fresh.windowsAtCapture
        }
        shots.append(entry)
        return true
    }

    public func controlSession(action: SessionControlAction, reason: String?) -> ToolExecutionResult {
        executor.cancelActiveActions()
        executor.releaseAll()
        if executor.dryRun {
            return ToolExecutionResult(
                ok: true,
                detail: "Dry-run: would \(action.rawValue)\(reason.map { " (\($0))" } ?? "")",
                via: "dry-run",
                data: ["action": action.rawValue]
            )
        }
        onSessionControl?(action, reason)
        let label: String
        switch action {
        case .pauseListening: label = "Paused listening and halted current turn"
        case .interrupt: label = "Halted current turn"
        case .stopListening: label = "Stopped live listening and halted current turn"
        }
        return ToolExecutionResult(
            ok: true,
            detail: reason.map { "\(label) (\($0))" } ?? label,
            via: "session-control",
            data: ["action": action.rawValue]
        )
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

public struct MidTurnInjection: Equatable, Sendable {
    public var text: String
    public var source: TurnInputSource
    public var timestamp: Date

    public init(text: String, source: TurnInputSource = .commandBar, timestamp: Date = Date()) {
        self.text = text
        self.source = source
        self.timestamp = timestamp
    }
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
    /// Fresh mid-turn context items that arrived after the final tool boundary (while the final reply was streaming)
    /// so the caller can dispatch them immediately as the next turn without losing user input.
    public var unconsumedInjections: [MidTurnInjection]
    /// Human-readable descriptions of any mid-turn context items dropped because they exceeded `midTurnDropAfterSeconds` (Finding #10).
    public var droppedStaleInjections: [String]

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
        hadPreToolNarration: Bool,
        unconsumedInjections: [MidTurnInjection] = [],
        droppedStaleInjections: [String] = []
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
        self.unconsumedInjections = unconsumedInjections
        self.droppedStaleInjections = droppedStaleInjections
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
    public var failedSkillUpdates: [String]

    public init(
        oldThreadID: String,
        newThreadID: String,
        threadSummary: String,
        episodicEntriesInserted: Int,
        hotwordsLearned: Int,
        skillsUpdated: Int,
        failedSkillUpdates: [String] = []
    ) {
        self.oldThreadID = oldThreadID
        self.newThreadID = newThreadID
        self.threadSummary = threadSummary
        self.episodicEntriesInserted = episodicEntriesInserted
        self.hotwordsLearned = hotwordsLearned
        self.skillsUpdated = skillsUpdated
        self.failedSkillUpdates = failedSkillUpdates
    }
}

public struct AgentLimits: Sendable {
    public var maxSteps: Int
    public var maxToolCalls: Int
    public var wallClockTimeoutSeconds: TimeInterval
    public var maxRepeatedIdenticalCalls: Int
    /// Hard prompt-token ceiling triggering automatic in-turn compaction before exceeding the model's context window.
    public var maxContextPromptTokens: Int
    /// Mid-turn context injections older than this (in seconds) carry an explicit `[STALE WARNING]` tag.
    public var midTurnStaleWarningSeconds: TimeInterval
    /// Mid-turn context injections older than this (in seconds) are dropped as expired instead of polluting context.
    public var midTurnDropAfterSeconds: TimeInterval

    public init(
        maxSteps: Int = 40,
        maxToolCalls: Int = 80,
        wallClockTimeoutSeconds: TimeInterval = 180,
        maxRepeatedIdenticalCalls: Int = 3,
        maxContextPromptTokens: Int = 96_000,
        midTurnStaleWarningSeconds: TimeInterval = 20,
        midTurnDropAfterSeconds: TimeInterval = 90
    ) {
        self.maxSteps = maxSteps
        self.maxToolCalls = maxToolCalls
        self.wallClockTimeoutSeconds = wallClockTimeoutSeconds
        self.maxRepeatedIdenticalCalls = maxRepeatedIdenticalCalls
        self.maxContextPromptTokens = maxContextPromptTokens
        self.midTurnStaleWarningSeconds = midTurnStaleWarningSeconds
        self.midTurnDropAfterSeconds = midTurnDropAfterSeconds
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
    public let watchManager: WatchManager
    public let tools: [ToolDefinition]
    public let limits: AgentLimits

    public private(set) var config: CtrlConfig
    public private(set) var thread: ThreadSession
    private let systemPrompt: String
    private let compactionPrompt: String?
    private let inventory: SystemInventory?
    /// All indexed skills captured at thread start (kept for fallback if disk is empty).
    private var skillsIndexSnapshot: [SkillMetadata] = []
    /// Maps loaded skill slug -> SHA-256 content fingerprint at the time it entered Zone 1/2
    /// so mid-session edits or deletes on disk are surfaced immediately in Zone 3 (#13).
    private var loadedSkillFingerprints: [String: String] = [:]
    /// Bundle IDs observed in this thread so compaction knows which app skills to include for consolidation (#9).
    private var touchedBundleIDsInThread: Set<String> = []
    /// True once ANY untrusted screen/AX/browser/mail/clipboard content entered this thread (#1).
    private var threadObservedUntrustedContent: Bool = false

    // Explicit FIFO turn serialization (Swift actors are reentrant across `await`!).
    private var turnInProgress = false
    private var turnWaiters: [CheckedContinuation<Bool, Never>] = []
    private var activeWorkTask: Task<TurnResult, Never>?
    private var cancelReason: String?
    /// Mailbox for non-interrupting mid-turn context injected at tool boundaries with freshness timestamps.
    private var midTurnInbox: [MidTurnInjection] = []
    /// Finding #9: Remembers a refused bulk-delete `(actionLabel, selectedCount)` across turns so saying
    /// "yes" / "go ahead" on the next turn approves that exact operation.
    private var pendingBulkDeleteRefusal: (actionLabel: String, selectedCount: Int)? = nil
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
        watchManager: WatchManager = WatchManager(),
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
        self.watchManager = watchManager
        self.config = config
        self.systemPrompt = systemPrompt
        self.compactionPrompt = compactionPrompt
        self.inventory = inventory
        self.tools = tools.sorted { $0.name < $1.name }
        self.limits = limits

        // Fail loudly on database read errors instead of silently treating a broken DB as "no rules".
        let profile = try store.loadProfile()
        let globalRules = try store.listAppRules(globalOnly: true).map(\.ruleText)
        let zone1Skills = skillStore.loadZone1Context()
        for diag in zone1Skills.diagnostics {
            CtrlLogger.shared.warn("skills", diag)
        }
        self.skillsIndexSnapshot = zone1Skills.allSkills
        var initialFingerprints: [String: String] = [:]
        for pref in zone1Skills.inlinePreferences {
            initialFingerprints[pref.metadata.name] = pref.metadata.fingerprint
        }
        self.loadedSkillFingerprints = initialFingerprints
        let session = ThreadSession(
            systemPrompt: systemPrompt,
            profileText: profile,
            inventory: inventory,
            inlinePreferences: zone1Skills.inlinePreferences,
            skillsIndex: zone1Skills.indexedSkills,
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

    /// Enqueues additional user context into the currently running turn so it lands cleanly at the next
    /// tool boundary without interrupting or cancelling active work. Returns `false` if no turn is active.
    public func injectMidTurnContext(
        _ text: String,
        source: TurnInputSource = .commandBar,
        timestamp: Date = Date()
    ) -> Bool {
        guard turnInProgress else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        midTurnInbox.append(MidTurnInjection(text: trimmed, source: source, timestamp: timestamp))
        return true
    }

    public func clearMidTurnInbox() {
        midTurnInbox.removeAll()
    }

    /// Cancels the active turn immediately and releases held OS keys/mouse buttons.
    /// Wired to user takeover and Tier 0 `"stop"`.
    public func cancelCurrentTurn(reason: String = "cancelled by user") async {
        cancelReason = reason
        midTurnInbox.removeAll()
        activeWorkTask?.cancel()
        await environment.releaseHeldInput()
    }

    /// B3: Cancels the active turn AND flushes every queued turn waiting for a slot so nothing
    /// runs after `Esc Esc` kill switch or app shutdown.
    public func cancelAllTurns(reason: String = "Esc Esc kill switch") async {
        cancelReason = reason
        midTurnInbox.removeAll()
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
        let zone1Skills = skillStore.loadZone1Context()
        for diag in zone1Skills.diagnostics {
            CtrlLogger.shared.warn("skills", diag)
        }
        self.skillsIndexSnapshot = zone1Skills.allSkills
        var initialFingerprints: [String: String] = [:]
        for pref in zone1Skills.inlinePreferences {
            initialFingerprints[pref.metadata.name] = pref.metadata.fingerprint
        }
        self.loadedSkillFingerprints = initialFingerprints
        self.touchedBundleIDsInThread.removeAll()
        self.threadObservedUntrustedContent = false
        self.pendingBulkDeleteRefusal = nil
        let session = ThreadSession(
            systemPrompt: systemPrompt,
            profileText: profile,
            inventory: inventory,
            inlinePreferences: zone1Skills.inlinePreferences,
            skillsIndex: zone1Skills.indexedSkills,
            globalRules: globalRules,
            ttsEnabled: config.ttsEnabled
        )
        self.thread = session
        self.activeShotsByHash.removeAll()
        self.userTurnsInThread = 0
        self.lastPromptTokens = 0
        try store.ensureThread(id: session.id)
    }

    private struct CompactionPayload {
        struct EpisodicEntry {
            let summary: String
            let apps: [String]
            let tags: [String]
        }
        struct LearnedHotword {
            let term: String
            let heard_as: String?
        }
        struct SkillUpdate {
            let name: String
            let description: String?
            let category: String?
            let bundle_ids: [String]
            let content: String?
            let notes: [String]
        }
        let thread_summary: String
        let episodic_entries: [EpisodicEntry]
        let learned_hotwords: [LearnedHotword]
        let skill_updates: [SkillUpdate]
        let skippedUpdateWarnings: [String]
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

        let basePromptText: String
        if let explicit = reflectionPrompt ?? compactionPrompt {
            basePromptText = explicit
        } else {
            basePromptText = try PromptLoader.load("compact_and_reflect.md")
        }

        // #9: Provide current skill text for preference skills & skills touched in this thread so
        // compaction consolidates cleanly into full `"content"` replacements instead of blindly appending.
        let consolidationContext = buildCompactionSkillsContext()
        let promptText = consolidationContext.isEmpty
            ? basePromptText
            : "\(consolidationContext)\n\n\(basePromptText)"

        // #18: Keep the exact same `tools` list as normal turns so `sfnx` reuses 95%+ of the cached Zone 0 + Zone 2 prefix!
        // #17: Raise compaction cap to 2048 tokens and explicitly handle `finish_reason == "length"` or stray tool calls with a retry.
        var reflectionMessages = thread.fullMessages + [.userText(promptText)]
        let opts = ChatRequestOptions(
            model: config.modelID,
            enableThinking: false,
            maxTokens: 2048,
            timeoutSeconds: config.visionTimeoutSeconds
        )
        var resp = try await collectStream(messages: reflectionMessages, options: opts, onEvent: nil)
        try Task.checkCancellation()

        if resp.finishReason == "length" || !resp.toolCalls.isEmpty {
            let retryPrompt = resp.finishReason == "length"
                ? "Your previous compaction JSON was truncated at max_tokens. Return a tighter, shorter valid JSON object (keep thread_summary under 150 words and at most 3 episodic_entries, no tool calls)."
                : "Do not call any tools during compaction. Return ONLY the single valid JSON reflection object."
            reflectionMessages.append(.assistant(
                content: resp.toolCalls.isEmpty ? resp.content : nil,
                toolCalls: resp.toolCalls,
                thinkingBlocks: resp.thinkingBlocks
            ))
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
        for warning in payload.skippedUpdateWarnings {
            CtrlLogger.shared.warn("compaction", warning)
        }
        let oldThreadID = thread.id
        let now = Date().timeIntervalSince1970

        var entries: [HistoryEntryRecord] = payload.episodic_entries.compactMap { item in
            let summary = item.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !summary.isEmpty else { return nil }
            let apps = item.apps.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: ", ")
            let tags = item.tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: ", ")
            return HistoryEntryRecord(summary: summary, apps: apps, tags: tags, threadID: oldThreadID, createdAt: now)
        }
        var cleanSummary = payload.thread_summary.trimmingCharacters(in: .whitespacesAndNewlines)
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
        let existingByName = Dictionary(uniqueKeysWithValues: currentScan.skills.map { ($0.name, $0) })

        // #4: Normalize names (auto-slugify), clamp/default descriptions, filter bad bundle IDs leniently,
        // and apply updates BEFORE building/warming `newSession`? Wait: keep cancellation-safe by
        // validating first, committing on disk only if not cancelled, then building `newSession` from
        // the REAL on-disk `skillStore.loadZone1Context()` so a failed write can NEVER create a ghost Zone 1 entry!
        struct PreparedSkillUpdate {
            let name: String
            let description: String
            let category: SkillCategory?
            let bundleIDs: [String]
            let content: String?
            let notes: [String]
        }
        var preparedUpdates: [PreparedSkillUpdate] = []
        var failedSkillUpdates: [String] = payload.skippedUpdateWarnings

        for upd in payload.skill_updates {
            let trimmedContent = upd.content?.trimmingCharacters(in: .whitespacesAndNewlines)
            let notes = upd.notes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard (trimmedContent?.isEmpty == false) || !notes.isEmpty else { continue }

            // #4: Auto-slugify names like "Slack" or "user_preferences" instead of dropping the note!
            let slug = SkillStore.slugify(upd.name)

            // Validate bundle_ids leniently (drop only invalid entries with a warning instead of losing the note).
            var validBundles: [String] = []
            for rawBid in upd.bundle_ids {
                if let parsed = try? SkillStore.parseAndValidateBundleIDs([rawBid]) {
                    validBundles.append(contentsOf: parsed)
                } else {
                    CtrlLogger.shared.warn("compaction", "Ignoring invalid bundle_id '\(rawBid)' on skill_update '\(slug)'.")
                }
            }
            if let excluded = validBundles.first(where: { SafetyGate.isExcluded(bundleID: $0, appName: nil, excludedBundleIDs: config.excludedBundleIDs) }) {
                let msg = "Skipped skill_update '\(slug)' targeting Excluded App '\(excluded)'."
                CtrlLogger.shared.warn("compaction", msg)
                failedSkillUpdates.append(msg)
                continue
            }

            let parsedCategory = upd.category.flatMap { SkillCategory(rawValue: $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }
            // #4: Clamp or default descriptions cleanly so an empty/overlong description never discards a learned note.
            let validDesc = SkillStore.clampDescription(
                existingByName[slug]?.description ?? upd.description,
                fallback: "Learned notes for \(slug)."
            )

            preparedUpdates.append(PreparedSkillUpdate(
                name: slug,
                description: validDesc,
                category: parsedCategory,
                bundleIDs: Array(Set(validBundles)).sorted(),
                content: (trimmedContent?.isEmpty == false) ? trimmedContent : nil,
                notes: notes
            ))
        }

        try Task.checkCancellation()

        var learnedHotwords = 0
        var updatedSkills = 0
        var unappliedNotesForSummary: [String] = []

        if !isDryRun {
            for upd in preparedUpdates {
                do {
                    if let fullContent = upd.content {
                        let existing = existingByName[upd.name]
                        let mergedBundles: [String]? = upd.bundleIDs.isEmpty
                            ? nil
                            : Array(Set((existing?.bundleIDs ?? []) + upd.bundleIDs)).sorted()
                        _ = try skillStore.writeSkill(
                            name: upd.name,
                            description: upd.description,
                            category: upd.category ?? existing?.category,
                            bundleIDs: mergedBundles,
                            body: fullContent,
                            excludedBundleIDs: config.excludedBundleIDs
                        )
                        updatedSkills += 1
                    } else if try skillStore.mergeCompactionNotes(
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
                    let notePreview = upd.notes.isEmpty ? String((upd.content ?? "").prefix(160)) : upd.notes.joined(separator: "; ")
                    let msg = "Could not save skill '\(upd.name)': \(error) (notes: \(notePreview))"
                    CtrlLogger.shared.warn("compaction", msg)
                    failedSkillUpdates.append(msg)
                    unappliedNotesForSummary.append("[\(upd.name)] \(notePreview)")
                }
            }
        }

        // #4: Carry any failed skill notes into the new thread's continuity summary so nothing you taught ctrl is lost!
        if !unappliedNotesForSummary.isEmpty {
            let carry = "Unapplied skill notes (file full or unparseable — please trim/review):\n"
                + unappliedNotesForSummary.map { "- \($0)" }.joined(separator: "\n")
            cleanSummary = cleanSummary.isEmpty ? carry : "\(cleanSummary)\n\n\(carry)"
        }

        // #4: Build `newSession` from the REAL post-write on-disk Zone 1 context (never a stale/ghost preview!).
        let refreshedZone1 = skillStore.loadZone1Context()
        for diag in refreshedZone1.diagnostics {
            CtrlLogger.shared.warn("skills", diag)
        }
        var newSession = ThreadSession(
            systemPrompt: systemPrompt,
            profileText: profile,
            inventory: inventory,
            inlinePreferences: refreshedZone1.inlinePreferences,
            skillsIndex: refreshedZone1.indexedSkills,
            globalRules: globalRules,
            ttsEnabled: config.ttsEnabled
        )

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
                timeoutSeconds: requestTimeout()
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

        if !isDryRun {
            try store.replaceHistoryForThread(
                threadID: oldThreadID,
                entries: entries,
                threadSummary: cleanSummary.isEmpty ? nil : cleanSummary,
                summarySource: "reflected",
                indexedTraceCount: userTurnsInThread
            )
            for hw in payload.learned_hotwords {
                let term = hw.term.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !term.isEmpty else { continue }
                try store.upsertHotword(term: term, source: "learned_stt", pinned: false)
                learnedHotwords += 1
            }
            try store.ensureThread(id: newSession.id)
        }

        self.skillsIndexSnapshot = refreshedZone1.allSkills
        var newFingerprints: [String: String] = [:]
        for pref in refreshedZone1.inlinePreferences {
            newFingerprints[pref.metadata.name] = pref.metadata.fingerprint
        }
        self.loadedSkillFingerprints = newFingerprints
        self.touchedBundleIDsInThread.removeAll()
        self.threadObservedUntrustedContent = false
        self.pendingBulkDeleteRefusal = nil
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
            skillsUpdated: updatedSkills,
            failedSkillUpdates: failedSkillUpdates
        )
    }

    /// #9: Builds a bounded snapshot of existing relevant skills (preference skills + app skills touched
    /// in this thread) so compaction can return consolidated full `"content"` replacements.
    private func buildCompactionSkillsContext() -> String {
        let scan = skillStore.listIndex()
        let relevant = scan.skills.filter { meta in
            if meta.category == .preference { return true }
            if loadedSkillFingerprints[meta.name] != nil { return true }
            return meta.bundleIDs.contains { bid in
                touchedBundleIDsInThread.contains(bid.lowercased())
            }
        }
        guard !relevant.isEmpty else { return "" }
        var blocks: [String] = []
        var totalChars = 0
        for meta in relevant {
            guard let res = try? skillStore.readSkillBounded(name: meta.name, maxChars: 2400) else { continue }
            let block = "### \(meta.name) (\(meta.category.rawValue), bundles: \(meta.bundleIDs.joined(separator: ", ")))\n\(res.document.body)"
            if totalChars + block.count > 6000 { break }
            totalChars += block.count
            blocks.append(block)
        }
        guard !blocks.isEmpty else { return "" }
        return "<existing_skills_for_consolidation>\n\(blocks.joined(separator: "\n\n"))\n</existing_skills_for_consolidation>"
    }

    /// #7: Lenient per-entry decoding for compaction JSON so one malformed `skill_updates` entry
    /// (e.g. `"notes": "single string"` or missing field) never aborts the entire compaction!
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
        let rootVal: JSONValue
        do {
            rootVal = try JSONDecoder().decode(JSONValue.self, from: data)
        } catch {
            throw CompactionError.invalidJSON("\(error)")
        }
        guard case .object(let root) = rootVal else {
            throw CompactionError.invalidJSON("top-level reflection value must be a JSON object")
        }
        guard let summary = root["thread_summary"]?.stringValue else {
            throw CompactionError.invalidJSON("missing required 'thread_summary' string")
        }

        var episodic: [CompactionPayload.EpisodicEntry] = []
        if case .array(let arr) = root["episodic_entries"] {
            for item in arr {
                guard case .object(let obj) = item, let s = obj["summary"]?.coercedString else { continue }
                let apps = Self.coerceStringList(obj["apps"])
                let tags = Self.coerceStringList(obj["tags"])
                episodic.append(.init(summary: s, apps: apps, tags: tags))
            }
        }

        var hotwords: [CompactionPayload.LearnedHotword] = []
        if case .array(let arr) = root["learned_hotwords"] {
            for item in arr {
                if case .object(let obj) = item, let term = obj["term"]?.coercedString {
                    hotwords.append(.init(term: term, heard_as: obj["heard_as"]?.coercedString))
                } else if let term = item.coercedString {
                    hotwords.append(.init(term: term, heard_as: nil))
                }
            }
        }

        var skillUpdates: [CompactionPayload.SkillUpdate] = []
        var skippedWarnings: [String] = []
        if let rawUpdates = root["skill_updates"], rawUpdates != .null {
            let items: [JSONValue]
            switch rawUpdates {
            case .array(let a): items = a
            case .object: items = [rawUpdates]
            default:
                items = []
                skippedWarnings.append("Ignored non-array skill_updates value in compaction reflection.")
            }
            for (idx, item) in items.enumerated() {
                guard case .object(let obj) = item else {
                    skippedWarnings.append("Skipped non-object skill_updates[\(idx)].")
                    continue
                }
                guard let name = obj["name"]?.coercedString?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !name.isEmpty else {
                    skippedWarnings.append("Skipped skill_updates[\(idx)] with missing 'name'.")
                    continue
                }
                let desc = obj["description"]?.coercedString
                let cat = obj["category"]?.coercedString
                let bundles = Self.coerceStringList(obj["bundle_ids"])
                let content = obj["content"]?.coercedString
                let notes = Self.coerceStringList(obj["notes"])
                if (content?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) && notes.isEmpty {
                    skippedWarnings.append("Skipped skill_updates[\(idx)] ('\(name)') with neither 'content' nor 'notes'.")
                    continue
                }
                skillUpdates.append(.init(
                    name: name,
                    description: desc,
                    category: cat,
                    bundle_ids: bundles,
                    content: content,
                    notes: notes
                ))
            }
        }

        return CompactionPayload(
            thread_summary: summary,
            episodic_entries: episodic,
            learned_hotwords: hotwords,
            skill_updates: skillUpdates,
            skippedUpdateWarnings: skippedWarnings
        )
    }

    private static func coerceStringList(_ value: JSONValue?) -> [String] {
        guard let value, value != .null else { return [] }
        switch value {
        case .array(let items):
            return items.compactMap { $0.coercedString?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        case .string(let single):
            let t = single.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? [] : [t]
        default:
            return []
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
            timeoutSeconds: requestTimeout()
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
        taintUntrustedContent: Bool = false,
        watchEventDetail: String? = nil,
        onEvent: (@Sendable (TurnEvent) -> Void)? = nil
    ) async -> TurnResult {
        // Tier 0 `"stop"` / `"cancel"` preempts any running turn immediately without waiting in the queue!
        if inputSource != .watch && Tier0Matcher.match(userText) == .cancel {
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
                taintUntrustedContent: taintUntrustedContent,
                watchEventDetail: watchEventDetail,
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

        var result = await workTask.value
        watchdog.cancel()
        // Finding #1 & #10: Drain any remaining mid-turn injections centrally in `runTurn` for EVERY
        // non-cancel exit (`.completed`, `.ignored`, `.failed`, `.limitReached`, `.stuckAborted`, `.tier0Executed`)
        // so user words never vanish or leak into an unrelated future turn!
        if result.status != .cancelled {
            let leftover = drainFreshMidTurnInbox(now: Date())
            if !leftover.kept.isEmpty {
                result.unconsumedInjections.append(contentsOf: leftover.kept)
            }
            if !leftover.droppedDescriptions.isEmpty {
                result.droppedStaleInjections.append(contentsOf: leftover.droppedDescriptions)
            }
        } else {
            midTurnInbox.removeAll()
        }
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
        taintUntrustedContent: Bool,
        watchEventDetail: String?,
        onEvent: (@Sendable (TurnEvent) -> Void)?
    ) async -> TurnResult {
        await environment.resetCancellation()
        let tStart = DispatchTime.now().uptimeNanoseconds
        let traceID = Self.newTraceID()

        // 1. Tier 0 deterministic instant commands (0 ms, zero LLM call) — never fire Tier 0 on background watch wakeups
        if inputSource != .watch, let tier0 = Tier0Matcher.match(userText) {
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
        // #13: Re-scan live skills on disk (<1 ms) to detect mid-session edits or deletions of loaded skills,
        // and check pending approval drafts (#1).
        let liveSkillScan = skillStore.listIndex()
        let liveSkillsByName = Dictionary(uniqueKeysWithValues: liveSkillScan.skills.map { ($0.name, $0) })
        let pendingSkillNames = skillStore.listPendingSkills().map(\.document.metadata.name)
        var skillNotices: [String] = []
        var deletedLoadedSlugs: [String] = []
        var changedLoadedSlugs = Set<String>()
        for (slug, loadedFP) in loadedSkillFingerprints.sorted(by: { $0.key < $1.key }) {
            guard let current = liveSkillsByName[slug] else {
                skillNotices.append("Skill '\(slug)' was deleted on disk — stop following its earlier instructions.")
                deletedLoadedSlugs.append(slug)
                continue
            }
            if !loadedFP.isEmpty && current.fingerprint != loadedFP {
                changedLoadedSlugs.insert(slug)
                skillNotices.append("Skill '\(slug)' was edited on disk — call skill(action=\"read\", name=\"\(slug)\") before relying on it.")
            }
        }

        var axContext: CapturedAXContext? = nil
        let activeSkillPool = liveSkillScan.skills
        func computeMatchingSkills(for bundleID: String?) -> [String] {
            SkillStore.matchingSkills(forBundleID: bundleID, in: activeSkillPool)
                .map(\.name)
                .filter { slug in
                    // Re-hint if never loaded OR if edited on disk since last read (#13).
                    loadedSkillFingerprints[slug] == nil || changedLoadedSlugs.contains(slug)
                }
        }

        if let bid = initialFront?.bundleID, !bid.isEmpty {
            touchedBundleIDsInThread.insert(bid.lowercased())
        }
        let activeWatchSummaries = await watchManager.listWatches().map { "\($0.id): \($0.label)" }
        var observation = DesktopObservation(
            appName: initialFront?.name,
            bundleID: initialFront?.bundleID,
            pid: initialFront?.pid,
            runningApps: runningApps,
            matchingSkills: computeMatchingSkills(for: initialFront?.bundleID),
            pendingSkills: pendingSkillNames,
            skillNotices: skillNotices,
            activeWatches: activeWatchSummaries,
            watchEventDetail: watchEventDetail
        )
        if captureAX && !initialFrontExcluded {
            axContext = await environment.captureFrontmostAX(limit: ElementOrdering.defaultLimit)
            if let ax = axContext {
                if let bid = ax.bundleID, !bid.isEmpty {
                    touchedBundleIDsInThread.insert(bid.lowercased())
                }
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
                observation = DesktopObservation(
                    appName: ax.appName,
                    bundleID: ax.bundleID,
                    pid: ax.pid,
                    runningApps: runningApps,
                    tableID: ax.tableID,
                    elements: ax.elements,
                    truncated: ax.truncated,
                    appRules: appRules,
                    matchingSkills: computeMatchingSkills(for: ax.bundleID ?? initialFront?.bundleID),
                    pendingSkills: pendingSkillNames,
                    skillNotices: skillNotices,
                    activeWatches: activeWatchSummaries,
                    watchEventDetail: watchEventDetail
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
        let loadedFingerprintsBeforeTurn = loadedSkillFingerprints
        let observedUntrustedBeforeTurn = threadObservedUntrustedContent
        func rollBackThread() {
            thread = threadBeforeTurn
            userTurnsInThread = userTurnsBeforeTurn
            activeShotsByHash = activeShotsBeforeTurn
            loadedSkillFingerprints = loadedFingerprintsBeforeTurn
            threadObservedUntrustedContent = observedUntrustedBeforeTurn
        }

        // Apply deletion/stale-fingerprint state updates for this turn (rolled back if `.ignored`).
        for slug in deletedLoadedSlugs {
            loadedSkillFingerprints.removeValue(forKey: slug)
        }
        // #1: Mark untrusted content observed if this turn captured AX elements, an auto-screenshot,
        // or was triggered by a background watch carrying external file/window/AX text.
        if taintUntrustedContent || (axContext != nil && !(axContext?.elements.isEmpty ?? true)) || initialScreenshot != nil {
            threadObservedUntrustedContent = true
        }
        var stagedPendingInThisTurn = Set<String>()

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

        // Finding #9: Keep any pending bulk-delete refusal only if this user turn is confirming it;
        // clear stale refusals when the user moves on to a new unrelated request.
        if inputSource != .watch && !DestructiveActionGuard.userConfirmedRefusedBulkDelete(userText) {
            pendingBulkDeleteRefusal = nil
        }

        var effectiveUserTextForGuards = userText
        var turnDroppedStaleInjections: [String] = []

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
                timeoutSeconds: requestTimeout(isSlow: shouldThink || isVisionTurn)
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
                // A model that declined goes on declining while the conversation still holds that request.
                if case InferenceError.refused = error { rollBackThread() }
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
                thread.appendAssistant(content: response.content, toolCalls: [], thinkingBlocks: response.thinkingBlocks)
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
            thread.appendAssistant(content: response.content, toolCalls: response.toolCalls, thinkingBlocks: response.thinkingBlocks)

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
                        rollBackThread()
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
                        ttft: firstTTFT, startNanos: tStart, error: nil, hadNarration: hadPreToolNarration,
                        droppedStaleInjections: turnDroppedStaleInjections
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
                if resolvedTargetBundleID == nil, call.name == "watch",
                   let kind = (try? call.arguments.optionalString("kind"))?.lowercased(), kind == "window",
                   let targetApp = try? call.arguments.optionalString("target"), !targetApp.isEmpty {
                    resolvedTargetBundleID = await environment.resolveBundleID(for: targetApp)
                }

                let excludedNames = (call.name == "run_command" && !config.excludedBundleIDs.isEmpty)
                    ? await environment.resolveAppNames(forBundleIDs: config.excludedBundleIDs)
                    : []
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
                    excludedAppNames: excludedNames,
                    commandDefaultCwd: CommandRunner.defaultScratchDirectoryURL.path,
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
                let dispatched = await dispatchTool(
                    call,
                    currentUserText: effectiveUserTextForGuards,
                    inputSource: inputSource,
                    inspectedTargetElement: targetEl,
                    stagedPendingInThisTurn: &stagedPendingInThisTurn
                )
                if !dispatched.ok { lastStepHadFailure = true }
                if dispatched.readUntrustedScreen {
                    threadObservedUntrustedContent = true
                }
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

                if let haltAction = dispatched.haltTurnAction {
                    balanceSkippedTools(Array(remaining.dropFirst()), reason: "halted by pause(\(haltAction.rawValue))")
                    midTurnInbox.removeAll()
                    await environment.releaseHeldInput()
                    return finishTurn(
                        traceID: traceID, status: .cancelled, userText: userText, frontApp: liveFrontBefore?.name ?? initialFront?.name,
                        answer: "", speakText: "", printText: "",
                        invocations: invocations, steps: step,
                        prompt: totalPromptTokens, cached: totalCachedTokens, completion: totalCompletionTokens,
                        ttft: firstTTFT, startNanos: tStart, error: "paused by tool (\(haltAction.rawValue))",
                        hadNarration: hadPreToolNarration
                    )
                }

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

            // Mid-turn context injection at clean tool boundaries (append-only, preserving KV cache,
            // with timestamps, stale warnings, and expiry drops).
            let midTurn = drainAndFormatMidTurnContext(now: Date())
            if !midTurn.droppedDescriptions.isEmpty {
                turnDroppedStaleInjections.append(contentsOf: midTurn.droppedDescriptions)
            }
            if let injectedBlock = midTurn.formattedBlock {
                if !midTurn.appendedTexts.isEmpty {
                    effectiveUserTextForGuards += "\n" + midTurn.appendedTexts.joined(separator: "\n")
                }
                thread.appendUserFeedback(injectedBlock)
                persistTurnSafe(role: "user", content: injectedBlock)
                onEvent?(.status("Incorporating mid-turn context…"))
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
        var readUntrustedScreen: Bool = false
        var observedURLs: Set<String> = []
        var clipboardRead: String? = nil
        var redactDiskPersistence: Bool = false
        var axTableHash: String? = nil
        var reusedScreenshot: Bool = false
        var visionAttachment: (shotID: String, jpeg: Data, caption: String, frameHash: String)? = nil
        var haltTurnAction: SessionControlAction? = nil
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

    private func dispatchTool(
        _ call: ToolCall,
        currentUserText: String,
        inputSource: TurnInputSource,
        inspectedTargetElement: AXElementInfo?,
        stagedPendingInThisTurn: inout Set<String>
    ) async -> DispatchOutcome {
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
                       await environment.touchShot(id: existingID, refreshedFrom: shot.shotID) {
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
                            readUntrustedScreen: true,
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
                        readUntrustedScreen: true,
                        visionAttachment: (shot.shotID, shot.jpeg, caption, shot.frameHash)
                    )
                }

            case "capture_image":
                let scope = ((try call.arguments.optionalString("scope")) ?? "window").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let app = try call.arguments.optionalString("app")
                let shotID = try call.arguments.optionalString("shot_id")
                let x = try call.arguments.optionalDouble("x")
                let y = try call.arguments.optionalDouble("y")
                let w = try call.arguments.optionalDouble("w")
                let h = try call.arguments.optionalDouble("h")
                let tableID = try call.arguments.optionalString("table_id")
                let elementID = try call.arguments.optionalInt("element_id")
                let paddingPt = (try call.arguments.optionalDouble("padding_pt")) ?? 8.0
                let deliver = ((try call.arguments.optionalString("deliver")) ?? "clipboard").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let maxEdge = (try call.arguments.optionalInt("max_edge")) ?? 1920

                var crop: NormalizedCropRect? = nil
                if scope == "region" {
                    guard let x, let y, let w, let h else {
                        let msg = "capture_image(scope=\"region\") requires x, y, w, and h in norm1000 (0..1000)."
                        return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("invalid_arguments"), "detail": .string(msg)]))
                    }
                    crop = NormalizedCropRect(x: x, y: y, w: w, h: h)
                }

                let res = await environment.captureAndDeliverImage(
                    scope: scope,
                    appName: app,
                    shotID: shotID,
                    crop: crop,
                    tableID: tableID,
                    elementID: elementID,
                    paddingPt: paddingPt,
                    deliver: deliver,
                    maxEdge: maxEdge,
                    excludedBundleIDs: config.excludedBundleIDs
                )
                if !res.ok && res.errorCode == "stale_target" {
                    return await handleStaleTarget(res)
                }
                return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResultWithData(res))

            case "pause":
                let rawAction = ((try call.arguments.optionalString("action")) ?? "pause_listening")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                guard let parsedAction = SessionControlAction(rawValue: rawAction) else {
                    let msg = "Invalid pause action '\(rawAction)'; expected pause_listening, interrupt, or stop_listening."
                    return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("invalid_arguments"), "detail": .string(msg)]))
                }
                let reason = try call.arguments.optionalString("reason")?.trimmingCharacters(in: .whitespacesAndNewlines)
                let cleanReason = (reason?.isEmpty == false) ? reason : nil
                let res = await environment.controlSession(action: parsedAction, reason: cleanReason)
                return DispatchOutcome(
                    ok: res.ok,
                    detail: res.detail,
                    json: encodeExecResultWithData(res),
                    haltTurnAction: res.ok ? parsedAction : nil
                )

            case "pointer":
                let action = try call.arguments.requireString("action").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let shotID = try call.arguments.optionalString("shot_id")
                let x = try call.arguments.requireDouble("x")
                let y = try call.arguments.requireDouble("y")
                let toX = try call.arguments.optionalDouble("to_x")
                let toY = try call.arguments.optionalDouble("to_y")
                // Finding #4: Route destructive pointer clicks through the exact same scope guard & verification!
                if (action == "click" || action == "double_click"),
                   let kind = DestructiveActionGuard.classifyButton(inspectedTargetElement) {
                    let label = "pointer(\(action) '\(inspectedTargetElement?.displayName ?? "")')"
                    let outcome = await runWithDestructiveVerification(
                        kind: kind,
                        actionLabel: label,
                        appName: nil,
                        userText: currentUserText
                    ) {
                        await environment.pointerAction(
                            action: action,
                            shotID: shotID,
                            x: x,
                            y: y,
                            toX: toX,
                            toY: toY,
                            coordinateSpace: config.coordinateSpace,
                            excludedBundleIDs: config.excludedBundleIDs
                        )
                    }
                    if !outcome.ok && (outcome.json.contains("\"stale_screenshot\"") || outcome.json.contains("\"click_occluded\"")) {
                        let code = outcome.json.contains("\"click_occluded\"") ? "click_occluded" : "stale_screenshot"
                        return await handleStaleScreenshot(ToolExecutionResult(ok: false, errorCode: code, detail: outcome.detail, via: "shot-freshness-guard"))
                    }
                    return outcome
                }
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
                if !res.ok && (res.errorCode == "stale_screenshot" || res.errorCode == "click_occluded") {
                    return await handleStaleScreenshot(res)
                }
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
                    readUntrustedScreen: res.ok,
                    observedURLs: urls
                )

            case "run_command":
                let command = try call.arguments.requireString("command")
                let cwd = try call.arguments.optionalString("cwd")
                let timeout = min(max((try call.arguments.optionalInt("timeout_seconds")) ?? CommandRunner.defaultTimeoutSeconds, CommandRunner.minTimeoutSeconds), CommandRunner.maxTimeoutSeconds)
                let res = await environment.runCommand(command, cwd: cwd, timeoutSeconds: timeout)
                var obj: [String: JSONValue] = [
                    "ok": .bool(res.ok),
                    "exit_code": .int(res.exitCode),
                    "cwd": .string(res.cwd),
                    "stdout": .string(res.stdout),
                    "stderr": .string(res.stderr),
                    "duration_ms": .double(res.durationMs),
                ]
                if res.stdoutTruncated { obj["stdout_truncated"] = .bool(true) }
                if res.stderrTruncated { obj["stderr_truncated"] = .bool(true) }
                if let sig = res.terminatedBySignal { obj["terminated_by_signal"] = .int(sig) }
                if res.backgroundProcessesRunning {
                    obj["background_processes_running"] = .bool(true)
                    obj["note"] = .string("Shell exited while background process(es) remained running; stdout/stderr capture closed.")
                }
                if res.timedOut { obj["timed_out"] = .bool(true) }
                if res.cancelled { obj["cancelled"] = .bool(true) }
                if let err = res.error { obj["error"] = .string(err) }
                // Finding #6: Explain nested-sandbox failures clearly (e.g. `swift build` / `swift test`).
                if !res.ok && (res.stderr.contains("sandbox_apply") || res.stdout.contains("sandbox_apply")) {
                    obj["hint"] = .string("Nested macOS sandboxing is blocked inside run_command (Seatbelt). Re-run with --disable-sandbox (e.g. `swift build --disable-sandbox` or `swift test --disable-sandbox`).")
                }
                let combinedOutput = res.stdout + "\n" + res.stderr
                let urls = combinedOutput.contains("://") ? SafetyGate.extractURLs(from: combinedOutput) : []
                let summary: String
                if let err = res.error {
                    summary = err
                } else {
                    summary = "Exit 0 in \(Int(res.durationMs))ms (\(res.stdout.count)B stdout)"
                }
                return DispatchOutcome(
                    ok: res.ok,
                    detail: summary,
                    json: encodeToolJSON(obj),
                    readUntrustedScreen: !res.stdout.isEmpty || !res.stderr.isEmpty,
                    observedURLs: urls
                )

            case "menu_bar":
                let action = ((try? call.arguments.optionalString("action")) ?? "list").lowercased()
                let app = try call.arguments.optionalString("app")
                if action == "click" {
                    let path = try call.arguments.requireString("path")
                    if let kind = DestructiveActionGuard.classifyMenuPath(path) {
                        return await runWithDestructiveVerification(
                            kind: kind,
                            actionLabel: "menu_bar(\(path))",
                            appName: app,
                            userText: currentUserText
                        ) {
                            await environment.clickMenuItem(appName: app, path: path)
                        }
                    }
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
                    return DispatchOutcome(
                        ok: true,
                        detail: "Listed \(res.items.count) menu items for \(res.appName)\(res.truncated ? " (truncated)" : "")",
                        json: payload,
                        readUntrustedScreen: true
                    )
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
                    return DispatchOutcome(ok: true, detail: "Listed \(windows.count) windows", json: payload, readUntrustedScreen: !windows.isEmpty)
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
                    readUntrustedScreen: res.ok && (action == "read_page" || action == "tabs"),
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
                    readUntrustedScreen: !snap.elements.isEmpty,
                    observedURLs: urls,
                    axTableHash: tableHash
                )

            case "ax_press":
                let tableID = try call.arguments.requireString("table_id")
                let elementID = try call.arguments.requireInt("element_id")
                let targetInfo = await environment.lookupElement(tableID: tableID, elementID: elementID)
                if let kind = DestructiveActionGuard.classifyButton(targetInfo) {
                    let label = "ax_press(#\(elementID) '\(targetInfo?.displayName ?? "")')"
                    let outcome = await runWithDestructiveVerification(
                        kind: kind,
                        actionLabel: label,
                        appName: nil,
                        userText: currentUserText
                    ) {
                        await environment.axPress(tableID: tableID, elementID: elementID)
                    }
                    if !outcome.ok && outcome.json.contains("\"stale_target\"") {
                        return await handleStaleTarget(ToolExecutionResult(ok: false, errorCode: "stale_target", detail: outcome.detail, via: "none"))
                    }
                    return outcome
                }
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

            case "ax_text":
                let action = (try call.arguments.requireString("action")).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let tableID = try call.arguments.requireString("table_id")
                let elementID = try call.arguments.requireInt("element_id")
                switch action {
                case "read":
                    let offset = (try call.arguments.optionalInt("offset")) ?? 0
                    let maxChars = (try call.arguments.optionalInt("max_chars")) ?? 16_000
                    let res = await environment.axReadText(tableID: tableID, elementID: elementID, offset: offset, maxChars: maxChars)
                    if !res.ok && res.errorCode == "stale_target" { return await handleStaleTarget(res) }
                    var obj: [String: JSONValue] = [
                        "ok": .bool(res.ok),
                        "via": .string(res.via),
                        "detail": .string(res.detail),
                    ]
                    if let code = res.errorCode { obj["error"] = .string(code) }
                    if let t = res.data["text"] { obj["text"] = .string(t) }
                    if let tot = res.data["total_length"].flatMap(Int.init) { obj["total_length"] = .int(tot) }
                    if let off = res.data["offset"].flatMap(Int.init) { obj["offset"] = .int(off) }
                    if let lc = res.data["line_count"].flatMap(Int.init) { obj["line_count"] = .int(lc) }
                    if let trunc = res.data["truncated"] { obj["truncated"] = .bool(trunc == "true") }
                    if let sl = res.data["selected_location"].flatMap(Int.init),
                       let slen = res.data["selected_length"].flatMap(Int.init) {
                        obj["selected_range"] = .object(["location": .int(sl), "length": .int(slen)])
                    }
                    if let st = res.data["selected_text"] { obj["selected_text"] = .string(st) }
                    let urls = (res.data["text"] ?? "").contains("://") ? SafetyGate.extractURLs(from: res.data["text"] ?? "") : []
                    return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeToolJSON(obj), readUntrustedScreen: res.ok, observedURLs: urls)

                case "select":
                    let location = try call.arguments.optionalInt("location")
                    let length = try call.arguments.optionalInt("length")
                    let matchText = try call.arguments.optionalString("match_text")
                    let occurrence = (try call.arguments.optionalInt("occurrence")) ?? 1
                    let selectLine = (try call.arguments.optionalBool("select_line")) ?? false
                    let line = try call.arguments.optionalInt("line")
                    let endLine = try call.arguments.optionalInt("end_line")
                    let res = await environment.axSelectText(
                        tableID: tableID, elementID: elementID,
                        location: location, length: length,
                        matchText: matchText, occurrence: occurrence,
                        selectLine: selectLine, line: line, endLine: endLine
                    )
                    if !res.ok && res.errorCode == "stale_target" { return await handleStaleTarget(res) }
                    return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResultWithData(res))

                case "insert":
                    let text = try call.arguments.requireString("text")
                    let afterText = try call.arguments.optionalString("after_text")
                    let beforeText = try call.arguments.optionalString("before_text")
                    let line = try call.arguments.optionalInt("line")
                    let atLineEnd = (try call.arguments.optionalBool("at_line_end")) ?? false
                    let occurrence = try call.arguments.optionalInt("occurrence")
                    let res = await environment.axInsertText(
                        tableID: tableID, elementID: elementID,
                        text: text, afterText: afterText, beforeText: beforeText,
                        line: line, atLineEnd: atLineEnd, occurrence: occurrence
                    )
                    if !res.ok && res.errorCode == "stale_target" { return await handleStaleTarget(res) }
                    return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResultWithData(res))

                case "replace_selection":
                    let text = try call.arguments.requireString("text")
                    let res = await environment.axReplaceSelection(tableID: tableID, elementID: elementID, text: text)
                    if !res.ok && res.errorCode == "stale_target" { return await handleStaleTarget(res) }
                    return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResultWithData(res))

                case "copy":
                    let entireField = (try call.arguments.optionalBool("entire_field")) ?? false
                    let toClipboard = (try call.arguments.optionalBool("to_clipboard")) ?? true
                    let res = await environment.axCopyElementText(tableID: tableID, elementID: elementID, entireField: entireField, toClipboard: toClipboard)
                    if !res.ok && res.errorCode == "stale_target" { return await handleStaleTarget(res) }
                    let copied = res.data["text"]
                    return DispatchOutcome(
                        ok: res.ok,
                        detail: res.detail,
                        json: encodeExecResultWithData(res),
                        readSensitive: toClipboard,
                        readUntrustedScreen: res.ok,
                        clipboardRead: toClipboard ? copied : nil,
                        redactDiskPersistence: toClipboard
                    )

                case "paste":
                    let explicitText = try call.arguments.optionalString("text")
                    let res = await environment.axPasteElementText(tableID: tableID, elementID: elementID, explicitText: explicitText)
                    if !res.ok && res.errorCode == "stale_target" { return await handleStaleTarget(res) }
                    return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResultWithData(res))

                default:
                    let msg = "Unknown ax_text action '\(action)'; expected read, select, insert, replace_selection, copy, or paste."
                    return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("invalid_arguments"), "detail": .string(msg)]))
                }

            case "key_chord":
                let keys = try call.arguments.requireString("keys")
                let repeatCount = min(max(1, (try call.arguments.optionalInt("repeat")) ?? 1), 20)
                if let kind = DestructiveActionGuard.classifyKeyChord(keys) {
                    return await runWithDestructiveVerification(
                        kind: kind,
                        actionLabel: "key_chord(\(keys))",
                        appName: nil,
                        userText: currentUserText
                    ) {
                        await environment.keyChord(keys, repeatCount: repeatCount)
                    }
                }
                let res = await environment.keyChord(keys, repeatCount: repeatCount)
                return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResult(res))

            case "type_text":
                let text = try call.arguments.requireString("text")
                let res = await environment.typeText(text)
                return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResult(res))

            case "watch":
                let action = (try call.arguments.requireString("action")).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                switch action {
                case "list":
                    let watches = await watchManager.listWatches()
                    let now = Date().timeIntervalSince1970
                    let items: [JSONValue] = watches.map { w in
                        var entry: [String: JSONValue] = [
                            "watch_id": .string(w.id),
                            "kind": .string(w.kind.rawValue),
                            "condition": .string(w.condition.rawValue),
                            "label": .string(w.label),
                            "wakeup": .string(w.wakeup.rawValue),
                            "expires_in_seconds": .int(max(0, Int((w.expiresAt - now).rounded()))),
                        ]
                        if let t = w.target { entry["target"] = .string(t) }
                        if let p = w.pattern { entry["pattern"] = .string(p) }
                        if let trig = w.onTrigger { entry["on_trigger"] = .string(trig) }
                        return .object(entry)
                    }
                    return DispatchOutcome(
                        ok: true,
                        detail: "Listed \(watches.count) active watch(es)",
                        json: encodeToolJSON(["ok": .bool(true), "count": .int(watches.count), "watches": .array(items)])
                    )

                case "cancel":
                    let watchID = (try call.arguments.requireString("watch_id")).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !watchID.isEmpty else {
                        let msg = "watch(action=\"cancel\") requires watch_id (or \"all\")."
                        return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("invalid_arguments"), "detail": .string(msg)]))
                    }
                    if await environment.isDryRun {
                        let msg = "Dry-run: would cancel watch '\(watchID)'."
                        return DispatchOutcome(ok: true, detail: msg, json: encodeToolJSON(["ok": .bool(true), "via": .string("dry-run"), "watch_id": .string(watchID), "detail": .string(msg)]))
                    }
                    if watchID.lowercased() == "all" {
                        let count = await watchManager.cancelAllWatches()
                        let msg = "Cancelled \(count) active watch(es)."
                        return DispatchOutcome(ok: true, detail: msg, json: encodeToolJSON(["ok": .bool(true), "cancelled_count": .int(count), "detail": .string(msg)]))
                    }
                    do {
                        let cancelled = try await watchManager.cancelWatch(id: watchID)
                        let msg = "Cancelled watch \(cancelled.id) (\(cancelled.label))."
                        return DispatchOutcome(ok: true, detail: msg, json: encodeToolJSON(["ok": .bool(true), "watch_id": .string(cancelled.id), "label": .string(cancelled.label), "detail": .string(msg)]))
                    } catch let err as WatchError {
                        let msg = "\(err)"
                        return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("watch_error"), "detail": .string(msg)]))
                    }

                case "create":
                    let rawKind = (try call.arguments.requireString("kind")).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard let kind = WatchKind(rawValue: rawKind) else {
                        let msg = "Invalid watch kind '\(rawKind)'; expected timer, file, process, or window."
                        return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("invalid_arguments"), "detail": .string(msg)]))
                    }
                    let label = try call.arguments.requireString("label")
                    let target = try call.arguments.optionalString("target")
                    let rawCondition = try call.arguments.optionalString("condition")?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    var parsedCondition: WatchCondition? = nil
                    if let rawCondition, !rawCondition.isEmpty {
                        guard let cond = WatchCondition(rawValue: rawCondition) else {
                            let msg = "Invalid watch condition '\(rawCondition)'."
                            return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("invalid_arguments"), "detail": .string(msg)]))
                        }
                        parsedCondition = cond
                    }
                    let pattern = try call.arguments.optionalString("pattern")
                    let delaySeconds = try call.arguments.optionalInt("delay_seconds")
                    let timeoutSeconds = try call.arguments.optionalInt("timeout_seconds")
                    let idleSeconds = try call.arguments.optionalInt("idle_seconds")
                    let rawWakeup = ((try call.arguments.optionalString("wakeup")) ?? "notify").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard let wakeup = WatchWakeup(rawValue: rawWakeup) else {
                        let msg = "Invalid watch wakeup '\(rawWakeup)'; expected notify or agent."
                        return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("invalid_arguments"), "detail": .string(msg)]))
                    }
                    let onTrigger = try call.arguments.optionalString("on_trigger")

                    let req = WatchRequest(
                        kind: kind,
                        label: label,
                        target: target,
                        condition: parsedCondition,
                        pattern: pattern,
                        delaySeconds: delaySeconds,
                        timeoutSeconds: timeoutSeconds,
                        idleSeconds: idleSeconds,
                        wakeup: wakeup,
                        onTrigger: onTrigger,
                        createdInUntrustedThread: threadObservedUntrustedContent
                    )
                    let resolvedBid: String? = (kind == .window && target != nil)
                        ? await environment.resolveBundleID(for: target!)
                        : nil

                    do {
                        let effectiveCondition = try WatchManager.validateSchema(
                            req,
                            excludedBundleIDs: config.excludedBundleIDs,
                            resolvedTargetBundleID: resolvedBid
                        )
                        if await environment.isDryRun {
                            var out: [String: JSONValue] = [
                                "ok": .bool(true),
                                "via": .string("dry-run"),
                                "watch_id": .string("w_dryrun"),
                                "kind": .string(kind.rawValue),
                                "condition": .string(effectiveCondition.rawValue),
                                "label": .string(label.trimmingCharacters(in: .whitespacesAndNewlines)),
                                "wakeup": .string(wakeup.rawValue),
                            ]
                            if let t = target { out["target"] = .string(t) }
                            if let p = pattern { out["pattern"] = .string(p) }
                            if let trig = onTrigger { out["on_trigger"] = .string(trig) }
                            return DispatchOutcome(ok: true, detail: "Dry-run: would register \(kind.rawValue) watch '\(label)'", json: encodeToolJSON(out))
                        }

                        let summary = try await watchManager.createWatch(
                            req,
                            excludedBundleIDs: config.excludedBundleIDs,
                            resolvedTargetBundleID: resolvedBid
                        )
                        let now = Date().timeIntervalSince1970
                        var out: [String: JSONValue] = [
                            "ok": .bool(true),
                            "watch_id": .string(summary.id),
                            "kind": .string(summary.kind.rawValue),
                            "condition": .string(summary.condition.rawValue),
                            "label": .string(summary.label),
                            "wakeup": .string(summary.wakeup.rawValue),
                            "expires_in_seconds": .int(max(0, Int((summary.expiresAt - now).rounded()))),
                        ]
                        if let t = summary.target { out["target"] = .string(t) }
                        if let p = summary.pattern { out["pattern"] = .string(p) }
                        if let trig = summary.onTrigger { out["on_trigger"] = .string(trig) }
                        if let warn = summary.warning { out["warning"] = .string(warn) }
                        return DispatchOutcome(
                            ok: true,
                            detail: "Registered \(summary.kind.rawValue) watch \(summary.id): \(summary.label)",
                            json: encodeToolJSON(out)
                        )
                    } catch let err as WatchError {
                        let msg = "\(err)"
                        return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("watch_error"), "detail": .string(msg)]))
                    }

                default:
                    let msg = "Invalid watch action '\(action)'; expected create, list, or cancel."
                    return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("invalid_arguments"), "detail": .string(msg)]))
                }

            case "clipboard":
                let action = ((try call.arguments.optionalString("action")) ?? "read").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                switch action {
                case "write", "set":
                    let text = try call.arguments.requireString("text")
                    let res = await environment.setClipboard(text)
                    return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResult(res))
                case "write_image":
                    let path = try call.arguments.requireString("path")
                    let res = await environment.writeClipboardImageFile(path: path)
                    return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResultWithData(res))
                case "read":
                    let res = await environment.readClipboard()
                    let text = res.data["text"] ?? ""
                    let hasImage = res.data["has_image"] == "true"
                    let truncated = String(text.prefix(4000))
                    let payload = encodeToolJSON([
                        "ok": .bool(res.ok),
                        "text": .string(truncated),
                        "has_image": .bool(hasImage),
                        "truncated": .bool(text.count > 4000),
                    ])
                    return DispatchOutcome(
                        ok: res.ok,
                        detail: res.detail,
                        json: payload,
                        readSensitive: true,
                        readUntrustedScreen: res.ok && !truncated.isEmpty,
                        clipboardRead: truncated,
                        redactDiskPersistence: true
                    )
                default:
                    let msg = "Unknown clipboard action '\(action)'; expected read, write, or write_image."
                    return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("invalid_arguments"), "detail": .string(msg)]))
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
                    readUntrustedScreen: res.ok && !truncated.isEmpty,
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
                    let pending = skillStore.listPendingSkills().map(\.document.metadata.name)
                    var out: [String: JSONValue] = [
                        "ok": .bool(true),
                        "skills": .array(items),
                        "pending_approvals": .array(pending.map(JSONValue.string)),
                    ]
                    if !scan.diagnostics.isEmpty {
                        out["diagnostics"] = .array(scan.diagnostics.map(JSONValue.string))
                    }
                    return DispatchOutcome(ok: true, detail: "Listed \(scan.skills.count) skill(s)", json: encodeToolJSON(out))

                case "list_pending":
                    let pending = skillStore.listPendingSkills()
                    let items: [JSONValue] = pending.map { p in
                        .object([
                            "name": .string(p.document.metadata.name),
                            "category": .string(p.document.metadata.category.rawValue),
                            "bundle_ids": .array(p.document.metadata.bundleIDs.map(JSONValue.string)),
                            "description": .string(p.document.metadata.description),
                            "reason": .string(p.reason),
                            "content": .string(p.document.body),
                        ])
                    }
                    return DispatchOutcome(
                        ok: true,
                        detail: "Listed \(pending.count) pending skill draft(s)",
                        json: encodeToolJSON(["ok": .bool(true), "pending": .array(items)])
                    )

                case "read":
                    let name = try call.arguments.requireString("name")
                    do {
                        let res = try skillStore.readSkillBounded(name: name)
                        let doc = res.document
                        loadedSkillFingerprints[doc.metadata.name] = doc.metadata.fingerprint
                        var out: [String: JSONValue] = [
                            "ok": .bool(true),
                            "name": .string(doc.metadata.name),
                            "category": .string(doc.metadata.category.rawValue),
                            "bundle_ids": .array(doc.metadata.bundleIDs.map(JSONValue.string)),
                            "description": .string(doc.metadata.description),
                            "updated": doc.metadata.updatedAt.map(JSONValue.string) ?? .null,
                            "content": .string(doc.body),
                            "truncated": .bool(res.truncated),
                        ]
                        if res.truncated {
                            out["original_length"] = .int(res.originalBodyLength)
                        }
                        return DispatchOutcome(ok: true, detail: "Read skill '\(doc.metadata.name)' (\(doc.body.count) chars\(res.truncated ? ", truncated" : ""))", json: encodeToolJSON(out))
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
                    // #6: Distinguish omitted `bundle_ids` (nil -> preserve existing) from explicit `[]` (clear).
                    let rawBundleIDs = try call.arguments.optionalStringArray("bundle_ids")

                    // Strictly validate BEFORE dry-run / staging so bad slugs, bundle IDs, excluded apps,
                    // or >3,200-char bodies fail loudly in every mode (#6, #14).
                    do {
                        let slug = try SkillStore.validateSlug(name)
                        _ = try SkillStore.validateDescription(description)
                        let validatedBundles: [String]?
                        if let rawBundleIDs {
                            validatedBundles = try SkillStore.parseAndValidateBundleIDs(rawBundleIDs)
                        } else {
                            validatedBundles = nil
                        }
                        let trimmedBody = content.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmedBody.isEmpty else { throw SkillError.emptyBody }
                        guard trimmedBody.count <= SkillStore.maxBodyLength else {
                            throw SkillError.bodyTooLong(length: trimmedBody.count, max: SkillStore.maxBodyLength)
                        }
                        for bid in validatedBundles ?? [] {
                            if SafetyGate.isExcluded(bundleID: bid, appName: nil, excludedBundleIDs: config.excludedBundleIDs) {
                                throw SkillError.excludedApp(bid)
                            }
                        }

                        // #1: If this thread observed untrusted screen/AX/browser/mail/clipboard text,
                        // stage the draft as PENDING APPROVAL instead of saving straight to active skills!
                        let requiresApproval = threadObservedUntrustedContent
                        if await environment.isDryRun {
                            let msg = requiresApproval
                                ? "Dry-run: would stage skill '\(slug)' as pending approval"
                                : "Dry-run: would save skill '\(slug)'"
                            let statusVal = requiresApproval ? "pending_approval" : "saved"
                            return DispatchOutcome(ok: true, detail: msg, json: encodeToolJSON([
                                "ok": .bool(true),
                                "via": .string("dry-run"),
                                "status": .string(statusVal),
                                "saved": .string(slug),
                            ]))
                        }

                        if requiresApproval {
                            let pending = try skillStore.stagePendingSkill(
                                name: slug,
                                description: description,
                                category: parsedCategory,
                                bundleIDs: validatedBundles,
                                body: trimmedBody,
                                reason: "Drafted after reading screen/app content; awaiting user confirmation.",
                                excludedBundleIDs: config.excludedBundleIDs
                            )
                            stagedPendingInThisTurn.insert(slug)
                            let note = "Skill '\(slug)' was staged as PENDING APPROVAL (not active yet) because this session read screen/app content. Show the user the drafted content in `print` and ask them aloud to say 'save it' to approve or 'discard' to drop it."
                            let out: [String: JSONValue] = [
                                "ok": .bool(true),
                                "status": .string("pending_approval"),
                                "pending_name": .string(pending.document.metadata.name),
                                "note": .string(note),
                            ]
                            return DispatchOutcome(ok: true, detail: "Staged pending skill '\(slug)' (awaiting user approval)", json: encodeToolJSON(out))
                        }

                        let doc = try skillStore.writeSkill(
                            name: slug,
                            description: description,
                            category: parsedCategory,
                            bundleIDs: validatedBundles,
                            body: trimmedBody,
                            excludedBundleIDs: config.excludedBundleIDs
                        )
                        loadedSkillFingerprints[doc.metadata.name] = doc.metadata.fingerprint
                        let note = "Saved skill '\(doc.metadata.name)'. It is live now: use skill(action=\"read\", name=\"\(doc.metadata.name)\") in this thread. Only the skills index in the system prompt waits for the next thread to refresh."
                        let out: [String: JSONValue] = [
                            "ok": .bool(true),
                            "status": .string("saved"),
                            "saved": .string(doc.metadata.name),
                            "bundle_ids": .array(doc.metadata.bundleIDs.map(JSONValue.string)),
                            "path": .string(doc.metadata.filePath),
                            "note": .string(note),
                        ]
                        return DispatchOutcome(ok: true, detail: "Saved skill '\(doc.metadata.name)'", json: encodeToolJSON(out))
                    } catch let err as SkillError {
                        let msg = "\(err)"
                        return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("skill_error"), "detail": .string(msg)]))
                    }

                case "approve":
                    let name = try call.arguments.requireString("name")
                    do {
                        let slug = try SkillStore.validateSlug(name)
                        // #1: Hard harness gate — cannot self-approve a skill drafted in the SAME turn,
                        // cannot approve from a background watch wakeup turn, and cannot approve unless
                        // the user's own utterance explicitly consents!
                        if inputSource == .watch {
                            let msg = "Refused approval for pending skill '\(slug)': background watch wakeups cannot approve pending skills. Ask the user directly."
                            return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("approval_required"), "detail": .string(msg)]))
                        }
                        if stagedPendingInThisTurn.contains(slug) {
                            let msg = "Refused self-approval: skill '\(slug)' was just drafted in this turn. Present the draft to the user and wait for their explicit approval in the next turn."
                            return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("approval_required"), "detail": .string(msg)]))
                        }
                        guard Self.userTextHasSkillApprovalIntent(currentUserText) else {
                            let msg = "Refused approval for pending skill '\(slug)': the user's message did not explicitly ask to approve or save the pending skill."
                            return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("approval_required"), "detail": .string(msg)]))
                        }
                        _ = try skillStore.readPendingSkill(name: slug)
                        if await environment.isDryRun {
                            let msg = "Dry-run: would approve pending skill '\(slug)'"
                            return DispatchOutcome(ok: true, detail: msg, json: encodeToolJSON(["ok": .bool(true), "via": .string("dry-run"), "approved": .string(slug)]))
                        }
                        let doc = try skillStore.approvePendingSkill(name: slug, excludedBundleIDs: config.excludedBundleIDs)
                        loadedSkillFingerprints[doc.metadata.name] = doc.metadata.fingerprint
                        let out: [String: JSONValue] = [
                            "ok": .bool(true),
                            "approved": .string(doc.metadata.name),
                            "path": .string(doc.metadata.filePath),
                            "note": .string("Approved and saved skill '\(doc.metadata.name)'. It is live now: use skill(action=\"read\", name=\"\(doc.metadata.name)\") in this thread. Only the skills index in the system prompt waits for the next thread to refresh."),
                        ]
                        return DispatchOutcome(ok: true, detail: "Approved skill '\(doc.metadata.name)'", json: encodeToolJSON(out))
                    } catch let err as SkillError {
                        let msg = "\(err)"
                        return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("skill_error"), "detail": .string(msg)]))
                    }

                case "reject":
                    let name = try call.arguments.requireString("name")
                    do {
                        let slug = try SkillStore.validateSlug(name)
                        _ = try skillStore.readPendingSkill(name: slug)
                        if await environment.isDryRun {
                            let msg = "Dry-run: would discard pending skill '\(slug)'"
                            return DispatchOutcome(ok: true, detail: msg, json: encodeToolJSON(["ok": .bool(true), "via": .string("dry-run"), "rejected": .string(slug)]))
                        }
                        try skillStore.rejectPendingSkill(name: slug)
                        return DispatchOutcome(ok: true, detail: "Discarded pending skill '\(slug)'", json: encodeToolJSON(["ok": .bool(true), "rejected": .string(slug)]))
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
                        loadedSkillFingerprints.removeValue(forKey: slug)
                        return DispatchOutcome(ok: true, detail: "Deleted skill '\(slug)' (backup kept in .history/\(slug)/)", json: encodeToolJSON(["ok": .bool(true), "deleted": .string(slug)]))
                    } catch let err as SkillError {
                        let msg = "\(err)"
                        return DispatchOutcome(ok: false, detail: msg, json: encodeToolJSON(["ok": .bool(false), "error": .string("skill_error"), "detail": .string(msg)]))
                    }

                default:
                    let msg = "Unknown skill action '\(action)'; expected read, write, list, delete, list_pending, approve, or reject."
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

    /// Mirrors `handleStaleTarget` for `pointer`: refuses the stale/occluded click loudly AND
    /// automatically attaches a fresh screenshot of the current frontmost window (when permitted and
    /// not an Excluded App) so the model can immediately see the live screen and retry accurately.
    private func handleStaleScreenshot(_ res: ToolExecutionResult) async -> DispatchOutcome {
        let code = res.errorCode ?? "stale_screenshot"
        var obj: [String: JSONValue] = [
            "ok": .bool(false),
            "error": .string(code),
            "detail": .string(res.detail),
        ]
        guard !(await environment.isDryRun) else {
            return DispatchOutcome(ok: false, detail: res.detail, json: encodeToolJSON(obj))
        }
        let recaptured = await environment.captureScreen(
            scope: "window",
            appName: nil,
            maxEdge: config.maxScreenshotEdge,
            jpegQuality: config.jpegQuality,
            excludedBundleIDs: config.excludedBundleIDs
        )
        guard case .captured(let fresh) = recaptured else {
            return DispatchOutcome(ok: false, detail: res.detail, json: encodeToolJSON(obj))
        }
        let coordSpace = config.coordinateSpace == .pixels ? "pixels" : "norm1000"
        let sensitive = SafetyGate.isMessagingApp(appName: fresh.appName, bundleID: fresh.bundleID)
        let appLabel = fresh.appName ?? "Frontmost"

        if !fresh.frameHash.isEmpty,
           let existingID = activeShotsByHash[fresh.frameHash],
           await environment.touchShot(id: existingID, refreshedFrom: fresh.shotID) {
            obj["refreshed_shot_id"] = .string(existingID)
            obj["refreshed_app"] = .string(appLabel)
            obj["coord_space"] = .string(coordSpace)
            obj["note"] = .string("Pointer action was REFUSED because the screenshot was stale. Re-verified current window '\(appLabel)' matches cached shot \(existingID); retry pointer with shot_id=\"\(existingID)\" (or use ax_press/ax_set_value).")
            return DispatchOutcome(
                ok: false,
                detail: res.detail,
                json: encodeToolJSON(obj),
                readSensitive: sensitive,
                readUntrustedScreen: true,
                reusedScreenshot: true
            )
        }

        let caption = "[Refreshed Screenshot \(fresh.shotID) of \(appLabel) (\(fresh.width)x\(fresh.height), coords: \(coordSpace == "pixels" ? "pixels" : "norm1000 0..1000"), cropped=\(fresh.cropped), redacted_secure_fields=\(fresh.redactedFieldCount))]"
        obj["refreshed_shot_id"] = .string(fresh.shotID)
        obj["refreshed_app"] = .string(appLabel)
        obj["refreshed_width"] = .int(fresh.width)
        obj["refreshed_height"] = .int(fresh.height)
        obj["coord_space"] = .string(coordSpace)
        obj["note"] = .string("Pointer action was REFUSED because the screenshot was stale. Attached fresh screenshot \(fresh.shotID) of '\(appLabel)' — inspect \(fresh.shotID) and retry pointer with shot_id=\"\(fresh.shotID)\" (or use ax_press/ax_set_value).")
        return DispatchOutcome(
            ok: false,
            detail: res.detail,
            json: encodeToolJSON(obj),
            readSensitive: sensitive,
            readUntrustedScreen: true,
            visionAttachment: (fresh.shotID, fresh.jpeg, caption, fresh.frameHash)
        )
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

    /// Claude 5 and later think on every request, so each one gets the longer limit.
    private func requestTimeout(isSlow: Bool = false) -> TimeInterval {
        let alwaysThinks = config.apiProtocol == .anthropic && AnthropicClient.thinksByDefault(model: config.modelID)
        return isSlow || alwaysThinks ? config.visionTimeoutSeconds : config.actionTimeoutSeconds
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
        hadNarration: Bool,
        unconsumedInjections: [MidTurnInjection] = [],
        droppedStaleInjections: [String] = []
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
            firstTTFTMs: ttft, totalMs: totalMs, error: error, hadPreToolNarration: hadNarration,
            unconsumedInjections: unconsumedInjections,
            droppedStaleInjections: droppedStaleInjections
        )
    }

    private func drainFreshMidTurnInbox(now: Date) -> (kept: [MidTurnInjection], droppedDescriptions: [String]) {
        guard !midTurnInbox.isEmpty else { return ([], []) }
        let pending = midTurnInbox
        midTurnInbox.removeAll()
        var kept: [MidTurnInjection] = []
        var dropped: [String] = []
        for item in pending {
            let age = max(0, now.timeIntervalSince(item.timestamp))
            if age > limits.midTurnDropAfterSeconds {
                let desc = "\(item.text) (\(Int(age.rounded()))s old)"
                dropped.append(desc)
                CtrlLogger.shared.warn("agent", "Dropped stale mid-turn context (\(Int(age))s old > \(Int(limits.midTurnDropAfterSeconds))s): \(item.text.prefix(100))")
            } else {
                kept.append(item)
            }
        }
        return (kept, dropped)
    }

    private func drainAndFormatMidTurnContext(now: Date) -> (formattedBlock: String?, appendedTexts: [String], droppedDescriptions: [String]) {
        let drained = drainFreshMidTurnInbox(now: now)
        guard !drained.kept.isEmpty else { return (nil, [], drained.droppedDescriptions) }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "HH:mm:ss"
        var lines: [String] = []
        var texts: [String] = []
        for item in drained.kept {
            let age = max(0, now.timeIntervalSince(item.timestamp))
            let ageSec = Int(age.rounded())
            let ts = fmt.string(from: item.timestamp)
            let staleTag = age >= limits.midTurnStaleWarningSeconds
                ? " [STALE WARNING: captured \(ageSec)s ago — verify if still relevant before acting]"
                : ""
            lines.append("- [\(ts), \(ageSec)s ago, Input: \(item.source.rawValue)]\(staleTag) \(item.text)")
            if item.source != .watch {
                texts.append(item.text)
            }
        }
        let block = "<mid_turn_context>\nNew user context arrived while you were working (adjust your remaining steps if relevant; do not repeat already-completed work):\n\(lines.joined(separator: "\n"))\n</mid_turn_context>"
        return (block, texts, drained.droppedDescriptions)
    }

    private func runWithDestructiveVerification(
        kind: DestructiveActionKind,
        actionLabel: String,
        appName: String?,
        userText: String,
        execute: () async -> ToolExecutionResult
    ) async -> DispatchOutcome {
        let dryRun = await environment.isDryRun
        let before: SurroundingStateSnapshot? = dryRun
            ? nil
            : await environment.captureSurroundingState(appName: appName, excludedBundleIDs: config.excludedBundleIDs)

        let confirmedBulk: Bool = {
            guard let before, before.selectedRowCount > 1,
                  let pending = pendingBulkDeleteRefusal,
                  pending.selectedCount == before.selectedRowCount else { return false }
            return DestructiveActionGuard.userConfirmedRefusedBulkDelete(userText)
        }()

        if let before,
           let refusal = DestructiveActionGuard.evaluatePreFlight(
               kind: kind,
               actionLabel: actionLabel,
               before: before,
               userText: userText,
               confirmedBulkApproval: confirmedBulk
           ) {
            // Finding #9: Remember this refusal so saying "yes" / "go ahead" on the next turn approves it!
            pendingBulkDeleteRefusal = (actionLabel: actionLabel, selectedCount: before.selectedRowCount)
            var obj: [String: JSONValue] = [
                "ok": .bool(false),
                "error": .string("bulk_selection_guard"),
                "detail": .string(refusal),
                "selected_before": .int(before.selectedRowCount),
            ]
            if let rows = before.totalRowCount { obj["rows_before"] = .int(rows) }
            if let role = before.containerRole { obj["container_role"] = .string(role) }
            if !before.selectedSampleTitles.isEmpty {
                obj["selected_sample"] = .array(before.selectedSampleTitles.map(JSONValue.string))
            }
            return DispatchOutcome(ok: false, detail: refusal, json: encodeToolJSON(obj))
        }

        if confirmedBulk {
            pendingBulkDeleteRefusal = nil
        }

        let res = await execute()
        guard res.ok, !dryRun, let before else {
            return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResult(res))
        }

        // Wait briefly for macOS list counts or confirmation sheets/alerts to settle, then verify surrounding state.
        try? await Task.sleep(nanoseconds: 120_000_000)
        guard let after = await environment.captureSurroundingState(appName: appName, excludedBundleIDs: config.excludedBundleIDs) else {
            return DispatchOutcome(ok: res.ok, detail: res.detail, json: encodeExecResult(res))
        }

        let report = DestructiveActionGuard.evaluatePostAction(
            kind: kind,
            before: before,
            after: after,
            userText: userText,
            confirmedBulkApproval: confirmedBulk
        )
        var verObj: [String: JSONValue] = [
            "kind": .string(report.kind.rawValue),
            "same_container": .bool(report.sameContainer),
            "selected_before": .int(report.selectedBefore),
            "selected_after": .int(report.selectedAfter),
        ]
        if let f = report.focusedBefore { verObj["focused_before"] = .string(f) }
        if let c = report.containerRole { verObj["container_role"] = .string(c) }
        if let rb = report.rowsBefore { verObj["rows_before"] = .int(rb) }
        if let ra = report.rowsAfter { verObj["rows_after"] = .int(ra) }
        if let rd = report.rowDelta { verObj["row_delta"] = .int(rd) }
        if !report.newDialogs.isEmpty {
            verObj["dialog_appeared"] = .bool(true)
            verObj["new_dialogs"] = .array(report.newDialogs.map(JSONValue.string))
        }
        if !report.allDialogsAfter.isEmpty {
            verObj["dialogs"] = .array(report.allDialogsAfter.map(JSONValue.string))
        }
        if let anomaly = report.anomaly {
            verObj["anomaly"] = .string(anomaly)
        }

        var out: [String: JSONValue] = [
            "ok": .bool(res.ok),
            "via": .string(res.via),
            "detail": .string(res.detail),
            "verification": .object(verObj),
        ]
        if let code = res.errorCode { out["error"] = .string(code) }
        let detailSuffix = report.anomaly.map { " [\($0)]" } ?? (report.newDialogs.isEmpty ? "" : " [Dialog appeared: \(report.newDialogs[0])]")
        return DispatchOutcome(
            ok: res.ok,
            detail: res.detail + detailSuffix,
            json: encodeToolJSON(out),
            readUntrustedScreen: !report.allDialogsAfter.isEmpty
        )
    }

    private func encodeExecResultWithData(_ res: ToolExecutionResult) -> String {
        var obj: [String: JSONValue] = [
            "ok": .bool(res.ok),
            "via": .string(res.via),
            "detail": .string(res.detail),
        ]
        if let code = res.errorCode { obj["error"] = .string(code) }
        if !res.data.isEmpty {
            var dataObj: [String: JSONValue] = [:]
            for (k, v) in res.data { dataObj[k] = .string(v) }
            obj["data"] = .object(dataObj)
        }
        return encodeToolJSON(obj)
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

    /// #1: Deterministic check on the user's raw utterance (`userText`, never screen text) to verify
    /// explicit consent before `skill(action="approve")` promotes a screen-derived pending draft.
    public static func userTextHasSkillApprovalIntent(_ raw: String) -> Bool {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        let rejectPhrases = ["don't save", "do not save", "don't approve", "do not approve", "don't keep", "do not keep", "discard", "reject", "cancel", "never mind", "nevermind"]
        if rejectPhrases.contains(where: { lower.contains($0) }) {
            return false
        }
        let approvePhrases = [
            "looks good", "sounds good", "go ahead", "do it", "save it", "keep it", "lock it in",
        ]
        if approvePhrases.contains(where: { lower.contains($0) }) {
            return true
        }
        let words = Set(lower.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty })
        let approveWords: Set<String> = ["approve", "approved", "save", "keep", "confirm", "accept", "yes", "yeah", "yep", "sure", "commit", "apply"]
        return !words.isDisjoint(with: approveWords)
    }
}
