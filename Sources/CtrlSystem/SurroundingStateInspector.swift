import AppKit
import ApplicationServices
import CtrlCore
import Foundation

/// Captures surrounding macOS Accessibility state (focused control, list/table/outline row counts,
/// selected row counts + sample titles, and visible sheets/dialogs/alerts) before and after destructive actions.
public enum SurroundingStateInspector {
    private static let containerRoles: Set<String> = ["AXOutline", "AXTable", "AXList"]

    public static func capture(
        appName: String? = nil,
        excludedBundleIDs: [String] = []
    ) -> SurroundingStateSnapshot? {
        guard AXPermission.trusted else { return nil }
        let app: NSRunningApplication?
        if let appName, !appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            app = Apps.find(appName)
        } else {
            app = Apps.frontmost
        }
        guard let app else { return nil }
        if SafetyGate.isExcluded(bundleID: app.bundleIdentifier, appName: app.localizedName, excludedBundleIDs: excludedBundleIDs) {
            return nil
        }

        let appNode = AXNode.application(pid: app.processIdentifier, timeout: 0.15)
        let focused = appNode.focused
        let focusedRole = focused?.role
        let focusedTitle = focused.flatMap { n -> String? in
            let s = [n.title, n.label].first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return s?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let selectedTextLen = focused?.selectedText?.count ?? 0

        // 1. Find enclosing list/table/outline around focus, or scan active window shallowly to catch
        //    multi-selected sidebars (like Notes' notes list when Edit > Delete is invoked from the menu bar).
        var bestContainer: AXNode? = enclosingContainer(from: focused)
        var bestSelectedCount = bestContainer.map(selectedCount(of:)) ?? 0

        let windows = appNode.allWindows
        if bestContainer == nil || bestSelectedCount <= 1 {
            if let scanned = scanPrimaryContainer(in: windows) {
                let scannedSel = selectedCount(of: scanned)
                if bestContainer == nil || scannedSel > bestSelectedCount {
                    bestContainer = scanned
                    bestSelectedCount = scannedSel
                }
            }
        }

        var containerRole: String? = nil
        var containerID: String? = nil
        var totalRowCount: Int? = nil
        var selectedRowCount = 0
        var sampleTitles: [String] = []

        if let container = bestContainer {
            containerRole = container.role
            let winTitle = container.node(kAXWindowAttribute)?.title ?? windows.first?.title ?? ""
            let idPart: String = {
                if !container.identifier.isEmpty { return "id:\(container.identifier)" }
                if !container.title.isEmpty { return "title:\(container.title)" }
                if let f = container.frame {
                    // Quantize frame to 20pt buckets so minor scrollbar changes keep the same container ID
                    // while distinct sidebars (e.g. Folders at x=0 vs Notes list at x=240) have distinct IDs!
                    let qx = Int((f.origin.x / 20.0).rounded()) * 20
                    let qy = Int((f.origin.y / 20.0).rounded()) * 20
                    return "pos:\(qx),\(qy)"
                }
                return "anon"
            }()
            let appKey = app.bundleIdentifier ?? app.localizedName ?? "pid:\(app.processIdentifier)"
            containerID = "\(appKey)|\(winTitle)|\(container.role)|\(idPart)"

            let allRows = container.rows
            if !allRows.isEmpty {
                totalRowCount = allRows.count
            } else {
                let kids = container.children.filter { $0.role == "AXRow" || $0.role == "AXCell" || $0.role == "AXGroup" }
                if !kids.isEmpty { totalRowCount = kids.count }
            }
            let selNodes = selectedItems(of: container)
            selectedRowCount = selNodes.count
            for row in selNodes.prefix(5) {
                let label = rowLabel(row)
                if !label.isEmpty { sampleTitles.append(label) }
            }
        }

        let dialogs = collectDialogs(in: windows)

        return SurroundingStateSnapshot(
            appName: app.localizedName,
            focusedRole: focusedRole?.isEmpty == false ? focusedRole : nil,
            focusedTitle: focusedTitle,
            containerRole: containerRole,
            containerID: containerID,
            totalRowCount: totalRowCount,
            selectedRowCount: selectedRowCount,
            selectedSampleTitles: sampleTitles,
            selectedTextLength: selectedTextLen,
            windowCount: windows.count,
            dialogs: dialogs
        )
    }

    private static func enclosingContainer(from node: AXNode?) -> AXNode? {
        var cur = node
        for _ in 0..<10 {
            guard let n = cur else { break }
            if containerRoles.contains(n.role) { return n }
            if n.role == "AXWindow" || n.role == "AXApplication" { break }
            cur = n.parent
        }
        return nil
    }

    private static func scanPrimaryContainer(in windows: [AXNode]) -> AXNode? {
        var stack: [(AXNode, Int)] = windows.prefix(2).map { ($0, 0) }
        var visited = 0
        var best: (node: AXNode, selected: Int, rows: Int)? = nil
        while let (node, depth) = stack.popLast(), visited < 120 {
            visited += 1
            if containerRoles.contains(node.role) {
                let sel = selectedCount(of: node)
                let rowCount = node.rows.count
                if best == nil || sel > best!.selected || (sel == best!.selected && rowCount > best!.rows) {
                    best = (node, sel, rowCount)
                }
                continue
            }
            if depth < 6 {
                for child in node.children.prefix(16).reversed() {
                    stack.append((child, depth + 1))
                }
            }
        }
        return best?.node
    }

    private static func selectedItems(of container: AXNode) -> [AXNode] {
        let sr = container.selectedRows
        if !sr.isEmpty { return sr }
        return container.selectedChildren
    }

    private static func selectedCount(of container: AXNode) -> Int {
        selectedItems(of: container).count
    }

    private static func rowLabel(_ row: AXNode) -> String {
        let direct = [row.title, row.label, row.value ?? ""].first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if let d = direct?.trimmingCharacters(in: .whitespacesAndNewlines), !d.isEmpty {
            return String(d.prefix(60))
        }
        return String(row.synthesizedChildLabel(maxDepth: 2, maxChildren: 4).prefix(60))
    }

    private static func collectDialogs(in windows: [AXNode]) -> [String] {
        var results: [String] = []
        var stack: [(AXNode, Int)] = windows.map { ($0, 0) }
        var visited = 0
        while let (node, depth) = stack.popLast(), visited < 150 {
            visited += 1
            let role = node.role
            let subrole = node.subrole
            if ElementContext.isDialog(role: role, subrole: subrole, title: node.title) {
                let desc = describeDialog(node)
                if !desc.isEmpty && !results.contains(desc) {
                    results.append(desc)
                }
                continue
            }
            if depth < 5 {
                for child in node.children.prefix(16).reversed() {
                    stack.append((child, depth + 1))
                }
            }
        }
        return results
    }

    private static func describeDialog(_ dialog: AXNode) -> String {
        var texts: [String] = []
        var buttons: [String] = []
        let title = dialog.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { texts.append(title) }

        var stack: [(AXNode, Int)] = dialog.children.prefix(24).reversed().map { ($0, 1) }
        var visited = 0
        while let (n, depth) = stack.popLast(), visited < 60 {
            visited += 1
            if n.role == "AXStaticText" {
                let t = (n.value ?? n.title).trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty && !texts.contains(t) { texts.append(t) }
            } else if n.role == "AXButton" {
                let b = [n.title, n.label].first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? ""
                if !b.isEmpty && !buttons.contains(b) { buttons.append(b) }
            } else if depth < 4 {
                stack.append(contentsOf: n.children.prefix(16).reversed().map { ($0, depth + 1) })
            }
        }
        var summary = String(texts.joined(separator: " — ").prefix(280))
        if !buttons.isEmpty {
            summary += (summary.isEmpty ? "" : " ") + "[Buttons: \(buttons.joined(separator: ", "))]"
        }
        return summary
    }
}
