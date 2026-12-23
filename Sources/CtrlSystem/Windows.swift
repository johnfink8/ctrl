import AppKit
import ApplicationServices
import CtrlCore
import Foundation

/// Metadata for one open desktop window across apps and macOS Spaces.
public struct WindowInfo: Codable, Equatable, Sendable {
    public var appName: String
    public var bundleID: String?
    public var pid: pid_t
    public var title: String
    public var minimized: Bool
    public var onCurrentSpace: Bool

    public init(
        appName: String,
        bundleID: String?,
        pid: pid_t,
        title: String,
        minimized: Bool = false,
        onCurrentSpace: Bool = true
    ) {
        self.appName = appName
        self.bundleID = bundleID
        self.pid = pid
        self.title = title
        self.minimized = minimized
        self.onCurrentSpace = onCurrentSpace
    }
}

/// Native macOS multi-window & multi-Space inspector and focuser.
/// Combines `AXWindows`, `CGWindowList`, and each app's native `Window` menu so `ctrl` can
/// list and switch between multiple windows of the same app (even across macOS Spaces).
public enum WindowInspector {
    /// Lists open windows (for one app if `appName` is provided, or across all normal running apps).
    /// Always filters out `Ctrl.app` itself and any `excludedBundleIDs`.
    public static func listWindows(
        appName: String? = nil,
        excludedBundleIDs: [String] = [],
        messagingTimeout: Float = 0.08
    ) -> [WindowInfo] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let apps: [NSRunningApplication]
        if let q = appName?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
            if let found = Apps.find(q) {
                apps = [found]
            } else {
                return []
            }
        } else {
            apps = NSWorkspace.shared.runningApplications.filter {
                $0.activationPolicy == .regular && $0.processIdentifier != ownPID
            }
        }

        // Collect on-screen normal window titles from CGWindowList as a fast fallback/cross-check
        var cgTitlesByPID: [pid_t: [String]] = [:]
        if let rawList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
            for w in rawList {
                guard (w[kCGWindowLayer as String] as? Int) == 0,
                      let pid = w[kCGWindowOwnerPID as String] as? pid_t,
                      pid != ownPID else { continue }
                let title = (w[kCGWindowName as String] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty {
                    cgTitlesByPID[pid, default: []].append(title)
                }
            }
        }

        var results: [WindowInfo] = []
        let axTrusted = AXPermission.trusted

        for app in apps {
            let pid = app.processIdentifier
            let name = app.localizedName ?? app.bundleIdentifier ?? "pid:\(pid)"
            let bid = app.bundleIdentifier
            if SafetyGate.isExcluded(bundleID: bid, appName: name, excludedBundleIDs: excludedBundleIDs) {
                continue
            }

            var seenTitles = Set<String>()
            if axTrusted {
                let root = AXNode.application(pid: pid, timeout: messagingTimeout)
                for w in root.allWindows {
                    let title = w.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !title.isEmpty else { continue }
                    let minimized = (w.attr(kAXMinimizedAttribute) as? Bool) ?? false
                    if seenTitles.insert(title.lowercased()).inserted {
                        results.append(WindowInfo(
                            appName: name,
                            bundleID: bid,
                            pid: pid,
                            title: title,
                            minimized: minimized,
                            onCurrentSpace: !minimized
                        ))
                    }
                }

                // Also inspect the app's native "Window" menu to discover windows on OTHER macOS Spaces!
                if let menuBar = root.node(kAXMenuBarAttribute) {
                    for title in windowMenuTitles(in: menuBar) {
                        if seenTitles.insert(title.lowercased()).inserted {
                            results.append(WindowInfo(
                                appName: name,
                                bundleID: bid,
                                pid: pid,
                                title: title,
                                minimized: false,
                                onCurrentSpace: false
                            ))
                        }
                    }
                }
            }

            // Fallback to CGWindowList titles if AX returned none
            if seenTitles.isEmpty, let cgTitles = cgTitlesByPID[pid] {
                for title in cgTitles where seenTitles.insert(title.lowercased()).inserted {
                    results.append(WindowInfo(
                        appName: name,
                        bundleID: bid,
                        pid: pid,
                        title: title,
                        minimized: false,
                        onCurrentSpace: true
                    ))
                }
            }
        }

        return results
    }

    /// Focuses and raises a specific window of `appName` matching `titleContains` (case-insensitive).
    /// Handles unminimizing and cross-Space switching via the app's native `Window` menu!
    public static func focusWindow(
        appName: String,
        titleContains: String,
        dryRun: Bool = false,
        messagingTimeout: Float = 0.1
    ) -> ToolExecutionResult {
        guard let app = Apps.find(appName) else {
            return ToolExecutionResult(ok: false, errorCode: "app_not_found", detail: "Running app '\(appName)' not found.", via: "none")
        }
        let needle = titleContains.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else {
            return ToolExecutionResult(ok: false, errorCode: "invalid_window_title", detail: "title_contains must not be empty.", via: "none")
        }
        if dryRun {
            return ToolExecutionResult(
                ok: true,
                detail: "Dry-run: would focus window matching '\(titleContains)' in \(app.localizedName ?? appName)",
                via: "dry-run"
            )
        }
        guard AXPermission.trusted else {
            return ToolExecutionResult(ok: false, errorCode: "ax_untrusted", detail: "Accessibility permission not granted.", via: "none")
        }

        let root = AXNode.application(pid: app.processIdentifier, timeout: messagingTimeout)

        // 1. Direct AXWindow match (current Space or minimized)
        if let win = root.allWindows.first(where: { $0.title.lowercased().contains(needle) }) {
            if (win.attr(kAXMinimizedAttribute) as? Bool) == true {
                _ = win.set(kAXMinimizedAttribute, kCFBooleanFalse)
            }
            app.activate()
            _ = win.set(kAXMainAttribute, kCFBooleanTrue)
            _ = win.perform(kAXRaiseAction)
            return ToolExecutionResult(
                ok: true,
                detail: "Focused window '\(win.title)' in \(app.localizedName ?? appName)",
                via: "ax-window-raise"
            )
        }

        // 2. Cross-Space fallback: press the matching window entry in the app's native "Window" menu!
        if let menuBar = root.node(kAXMenuBarAttribute),
           let menuItem = findWindowMenuItem(in: menuBar, matching: needle) {
            app.activate()
            let err = menuItem.node.performWithError(kAXPressAction)
            if err == .success || err == .cannotComplete {
                return ToolExecutionResult(
                    ok: true,
                    detail: "Switched to window '\(menuItem.title)' in \(app.localizedName ?? appName) via Window menu",
                    via: "ax-window-menu"
                )
            }
        }

        return ToolExecutionResult(
            ok: false,
            errorCode: "window_not_found",
            detail: "No window matching '\(titleContains)' found in \(app.localizedName ?? appName). Call list_windows to inspect open titles.",
            via: "none"
        )
    }

    // MARK: - Window Menu Helpers

    /// Standard non-window command titles in macOS `Window` menus so we only list real window titles.
    private static let standardWindowCommands: Set<String> = [
        "minimize", "minimize all", "zoom", "fill", "center", "move & resize", "full screen tile",
        "tile window to left of screen", "tile window to right of screen", "replace tiled window",
        "move to built-in retina display", "remove window from set", "cycle through windows",
        "show progress window", "show previous tab", "show next tab", "move tab to new window",
        "merge all windows", "bring all to front", "arrange in front", "close", "close window",
        "enter full screen", "exit full screen", "new window", "switch window…", "switch window...",
    ]

    private static func windowMenuTitles(in menuBar: AXNode) -> [String] {
        guard let windowMenu = findWindowMenu(in: menuBar) else { return [] }
        // In macOS Window menus, real open window titles appear after the last separator!
        var afterLastSep: [String] = []
        var sawSeparator = false
        for item in windowMenu.children where item.role == "AXMenuItem" {
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if title.isEmpty {
                sawSeparator = true
                afterLastSep.removeAll(keepingCapacity: true)
                continue
            }
            if sawSeparator && item.children.isEmpty && !standardWindowCommands.contains(title.lowercased()) {
                afterLastSep.append(title)
            }
        }
        return afterLastSep
    }

    private static func findWindowMenuItem(in menuBar: AXNode, matching needle: String) -> (node: AXNode, title: String)? {
        guard let windowMenu = findWindowMenu(in: menuBar) else { return nil }
        for item in windowMenu.children where item.role == "AXMenuItem" {
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, item.children.isEmpty else { continue }
            if !standardWindowCommands.contains(title.lowercased()) && title.lowercased().contains(needle) {
                return (item, title)
            }
        }
        return nil
    }

    private static func findWindowMenu(in menuBar: AXNode) -> AXNode? {
        for barItem in menuBar.children {
            if barItem.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "window" {
                return barItem.children.first { $0.role == "AXMenu" }
            }
        }
        return nil
    }
}
