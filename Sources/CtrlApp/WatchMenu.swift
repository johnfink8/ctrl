import AppKit
import CtrlLink

/// The part of the menu that lists what ctrl is watching and running.
@MainActor
enum WatchMenu {
    static func items(for watches: [WatchInfo], target: AnyObject, cancel: Selector, cancelAll: Selector) -> [NSMenuItem] {
        guard !watches.isEmpty else { return [] }
        var items = [NSMenuItem.sectionHeader(title: "Watching")]
        for watch in watches {
            let item = NSMenuItem(title: shortened(watch.label, to: 60), action: nil, keyEquivalent: "")
            item.subtitle = shortened(watch.detail(), to: 90)
            item.toolTip = watch.nextStep.map { "Then: \($0)" }
            let cancelItem = NSMenuItem(title: watch.isWork ? "Stop" : "Cancel Watch", action: cancel, keyEquivalent: "")
            cancelItem.target = target
            cancelItem.representedObject = watch.id
            item.submenu = NSMenu()
            item.submenu?.addItem(cancelItem)
            items.append(item)
        }
        if watches.count > 1 {
            let title = if watches.allSatisfy(\.isWork) { "Stop All" } else if watches.contains(where: \.isWork) { "Cancel All" } else { "Cancel All Watches" }
            let allItem = NSMenuItem(title: title, action: cancelAll, keyEquivalent: "")
            allItem.target = target
            items.append(allItem)
        }
        return items
    }

    private static func shortened(_ text: String, to limit: Int) -> String {
        text.count > limit ? text.prefix(limit - 1) + "…" : text
    }
}
