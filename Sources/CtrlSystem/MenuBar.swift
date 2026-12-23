import AppKit
import ApplicationServices
import CtrlCore
import Foundation

/// One menu command discovered from an application's native macOS menu bar (`kAXMenuBarAttribute`).
public struct MenuItemInfo: Codable, Equatable, Sendable {
    /// Breadcrumb path from top-level menu to leaf item, e.g. `"File > New Window"`.
    public var path: String
    /// Keyboard shortcut if declared in the menu bar, e.g. `"cmd+shift+p"`.
    public var shortcut: String?
    public var enabled: Bool

    public init(path: String, shortcut: String? = nil, enabled: Bool = true) {
        self.path = path
        self.shortcut = shortcut
        self.enabled = enabled
    }
}

/// Native macOS Menu Bar inspector and invoker via Accessibility (`kAXMenuBarAttribute`).
/// Lets `ctrl` discover real menu commands and keyboard shortcuts across AppKit, SwiftUI, and
/// Electron apps without ever guessing shortcuts or flickering open menus.
public enum MenuBarInspector {
    /// Lists menu items for `app` (defaulting to the frontmost non-self app), optionally filtered
    /// by a case-insensitive substring match against the full breadcrumb path.
    public static func listItems(
        of app: NSRunningApplication? = nil,
        filter: String? = nil,
        limit: Int = 80,
        messagingTimeout: Float = 0.1,
        deadlineSeconds: Double = 0.45
    ) -> (appName: String, bundleID: String?, items: [MenuItemInfo], truncated: Bool)? {
        guard AXPermission.trusted else { return nil }
        guard let target = resolveTargetApp(app) else { return nil }
        let root = AXNode.application(pid: target.processIdentifier, timeout: messagingTimeout)
        guard let menuBar = root.node(kAXMenuBarAttribute) else {
            return (target.localizedName ?? "pid:\(target.processIdentifier)", target.bundleIdentifier, [], false)
        }

        let cleanFilter = filter?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasFilter = !(cleanFilter?.isEmpty ?? true)
        let cap = min(max(1, limit), 200)
        let deadline = ProcessInfo.processInfo.systemUptime + deadlineSeconds

        var items: [MenuItemInfo] = []
        var truncated = false
        let topMenus = menuBar.children
        // Index 0 is typically the Apple menu (""); skip it so we only expose the app's own menus.
        for (idx, barItem) in topMenus.enumerated() {
            if ProcessInfo.processInfo.systemUptime >= deadline || items.count >= cap {
                truncated = true
                break
            }
            let topTitle = barItem.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if idx == 0 && (topTitle == "Apple" || topTitle == "" || topTitle.isEmpty) { continue }
            guard !topTitle.isEmpty else { continue }
            for child in barItem.children where child.role == "AXMenu" {
                collectMenu(
                    child,
                    prefix: [topTitle],
                    depth: 0,
                    maxDepth: 3,
                    filter: hasFilter ? cleanFilter : nil,
                    cap: cap,
                    deadline: deadline,
                    truncated: &truncated,
                    into: &items
                )
            }
        }
        return (target.localizedName ?? target.bundleIdentifier ?? "pid:\(target.processIdentifier)", target.bundleIdentifier, items, truncated)
    }

    /// Invokes a menu item directly via `AXPress` using its breadcrumb path (e.g. `"File > New Window"`).
    /// Matches case-insensitively and normalizes `"..."` vs `"…"`.
    public static func clickItem(
        of app: NSRunningApplication? = nil,
        path rawPath: String,
        dryRun: Bool = false,
        messagingTimeout: Float = 0.1
    ) -> ToolExecutionResult {
        guard AXPermission.trusted else {
            return ToolExecutionResult(ok: false, errorCode: "ax_untrusted", detail: "Accessibility permission not granted.", via: "none")
        }
        guard let target = resolveTargetApp(app) else {
            return ToolExecutionResult(ok: false, errorCode: "app_not_found", detail: "Target application not found.", via: "none")
        }
        let segments = splitPath(rawPath)
        guard !segments.isEmpty else {
            return ToolExecutionResult(ok: false, errorCode: "invalid_menu_path", detail: "Menu path must not be empty.", via: "none")
        }

        let root = AXNode.application(pid: target.processIdentifier, timeout: messagingTimeout)
        guard let menuBar = root.node(kAXMenuBarAttribute) else {
            return ToolExecutionResult(ok: false, errorCode: "menu_bar_unavailable", detail: "App '\(target.localizedName ?? "")' exposes no menu bar.", via: "none")
        }

        guard let match = findMenuItem(in: menuBar, segments: segments) else {
            return ToolExecutionResult(
                ok: false,
                errorCode: "menu_item_not_found",
                detail: "Menu item '\(rawPath)' not found in \(target.localizedName ?? "app"). Call list_menu_items to see exact paths.",
                via: "none"
            )
        }
        guard match.node.enabled else {
            return ToolExecutionResult(
                ok: false,
                errorCode: "menu_item_disabled",
                detail: "Menu item '\(match.resolvedPath)' is currently disabled.",
                via: "none"
            )
        }
        if dryRun {
            return ToolExecutionResult(
                ok: true,
                detail: "Dry-run: would click menu item '\(match.resolvedPath)' in \(target.localizedName ?? "app")",
                via: "dry-run"
            )
        }

        let err = match.node.performWithError(kAXPressAction)
        if err == .success || err == .cannotComplete {
            return ToolExecutionResult(
                ok: true,
                detail: "Clicked menu item '\(match.resolvedPath)' in \(target.localizedName ?? "app")",
                via: err == .success ? "ax-menu-press" : "ax-menu-press-unconfirmed"
            )
        }
        return ToolExecutionResult(
            ok: false,
            errorCode: "menu_press_failed",
            detail: "AXPress on menu item '\(match.resolvedPath)' failed with AXError(\(err.rawValue)).",
            via: "none"
        )
    }

    // MARK: - Pure Helpers (Testable)

    /// Splits `"File > Open Recent > Clear Menu"` into normalized segments (`...` -> `…`, lowercased).
    public static func splitPath(_ raw: String) -> [String] {
        let separators = raw.contains(">") ? ">" : (raw.contains("→") ? "→" : (raw.contains("/") ? "/" : ">"))
        return raw
            .components(separatedBy: separators)
            .map { normalizeLabel($0) }
            .filter { !$0.isEmpty }
    }

    public static func normalizeLabel(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "...", with: "…")
            .lowercased()
    }

    /// Formats macOS `AXMenuItemCmdChar` + `AXMenuItemCmdModifiers` bitmask into `ctrl`'s chord syntax (e.g. `"cmd+shift+p"`).
    /// Note: macOS `AXMenuItemCmdModifiers` bit meanings:
    /// - bit 0 (1): Shift
    /// - bit 1 (2): Option
    /// - bit 2 (4): Control
    /// - bit 3 (8): NO Command (when bit 3 is 0, Command IS included!)
    public static func formatShortcut(cmdChar: String?, modifiers: Int?, virtualKey: Int? = nil) -> String? {
        let keyPart: String?
        if let ch = cmdChar?.trimmingCharacters(in: .whitespacesAndNewlines), !ch.isEmpty {
            keyPart = ch == " " ? "space" : ch.lowercased()
        } else if let vk = virtualKey, let name = virtualKeyName(vk) {
            keyPart = name
        } else {
            keyPart = nil
        }
        guard let key = keyPart else { return nil }
        let mods = modifiers ?? 0
        var parts: [String] = []
        if (mods & 4) != 0 { parts.append("ctrl") }
        if (mods & 2) != 0 { parts.append("option") }
        if (mods & 1) != 0 { parts.append("shift") }
        if (mods & 8) == 0 { parts.append("cmd") }
        parts.append(key)
        return parts.joined(separator: "+")
    }

    private static func virtualKeyName(_ code: Int) -> String? {
        switch code {
        case 36: return "return"
        case 48: return "tab"
        case 49: return "space"
        case 51: return "delete"
        case 53: return "escape"
        case 117: return "forwarddelete"
        case 123: return "left"
        case 124: return "right"
        case 125: return "down"
        case 126: return "up"
        default: return nil
        }
    }

    // MARK: - Internals

    private static func resolveTargetApp(_ app: NSRunningApplication?) -> NSRunningApplication? {
        if let app { return app }
        let own = ProcessInfo.processInfo.processIdentifier
        return Apps.frontmost.flatMap { $0.processIdentifier == own ? nil : $0 }
    }

    private static func collectMenu(
        _ menu: AXNode,
        prefix: [String],
        depth: Int,
        maxDepth: Int,
        filter: String?,
        cap: Int,
        deadline: Double,
        truncated: inout Bool,
        into out: inout [MenuItemInfo]
    ) {
        for item in menu.children {
            if ProcessInfo.processInfo.systemUptime >= deadline || out.count >= cap {
                truncated = true
                return
            }
            guard item.role == "AXMenuItem" else { continue }
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue } // skip separators

            let pathParts = prefix + [title]
            let submenus = item.children.filter { $0.role == "AXMenu" }
            if !submenus.isEmpty && depth < maxDepth {
                for sub in submenus {
                    collectMenu(sub, prefix: pathParts, depth: depth + 1, maxDepth: maxDepth, filter: filter, cap: cap, deadline: deadline, truncated: &truncated, into: &out)
                }
            } else {
                let fullPath = pathParts.joined(separator: " > ")
                if let filter, !fullPath.lowercased().contains(filter) {
                    continue
                }
                let cmdChar = item.string("AXMenuItemCmdChar")
                let cmdMods = (item.attr("AXMenuItemCmdModifiers") as? NSNumber)?.intValue
                let cmdVK = (item.attr("AXMenuItemCmdVirtualKey") as? NSNumber)?.intValue
                let shortcut = formatShortcut(cmdChar: cmdChar, modifiers: cmdMods, virtualKey: cmdVK)
                out.append(MenuItemInfo(path: fullPath, shortcut: shortcut, enabled: item.enabled))
            }
        }
    }

    private static func findMenuItem(in menuBar: AXNode, segments: [String]) -> (node: AXNode, resolvedPath: String)? {
        // 1. Exact hierarchical match starting from top-level menu bar items
        if segments.count >= 2 {
            for barItem in menuBar.children {
                let topTitle = barItem.title.trimmingCharacters(in: .whitespacesAndNewlines)
                guard normalizeLabel(topTitle) == segments[0] else { continue }
                for menu in barItem.children where menu.role == "AXMenu" {
                    if let found = walkMatch(menu: menu, segments: Array(segments.dropFirst()), prefix: [topTitle]) {
                        return found
                    }
                }
            }
        }

        // 2. Fallback: single leaf name match across all menus (e.g. user/model passed `"New Window"`)
        if segments.count == 1 {
            let targetLeaf = segments[0]
            for (idx, barItem) in menuBar.children.enumerated() {
                let topTitle = barItem.title.trimmingCharacters(in: .whitespacesAndNewlines)
                if idx == 0 && (topTitle == "Apple" || topTitle == "" || topTitle.isEmpty) { continue }
                for menu in barItem.children where menu.role == "AXMenu" {
                    if let found = findLeaf(in: menu, targetLeaf: targetLeaf, prefix: [topTitle], depth: 0) {
                        return found
                    }
                }
            }
        }
        return nil
    }

    private static func walkMatch(menu: AXNode, segments: [String], prefix: [String]) -> (node: AXNode, resolvedPath: String)? {
        guard let head = segments.first else { return nil }
        for item in menu.children where item.role == "AXMenuItem" {
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard normalizeLabel(title) == head else { continue }
            let nextPrefix = prefix + [title]
            if segments.count == 1 {
                return (item, nextPrefix.joined(separator: " > "))
            }
            for sub in item.children where sub.role == "AXMenu" {
                if let found = walkMatch(menu: sub, segments: Array(segments.dropFirst()), prefix: nextPrefix) {
                    return found
                }
            }
        }
        return nil
    }

    private static func findLeaf(in menu: AXNode, targetLeaf: String, prefix: [String], depth: Int) -> (node: AXNode, resolvedPath: String)? {
        for item in menu.children where item.role == "AXMenuItem" {
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            let nextPrefix = prefix + [title]
            let subs = item.children.filter { $0.role == "AXMenu" }
            if subs.isEmpty && normalizeLabel(title) == targetLeaf {
                return (item, nextPrefix.joined(separator: " > "))
            }
            if depth < 2 {
                for sub in subs {
                    if let found = findLeaf(in: sub, targetLeaf: targetLeaf, prefix: nextPrefix, depth: depth + 1) {
                        return found
                    }
                }
            }
        }
        return nil
    }
}
