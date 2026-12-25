import AppKit
import CtrlCore
import CtrlLink
import CtrlSystem
import SwiftUI

/// ctrl without a voice or a face: a menu bar item on the machine being controlled, reached from a client elsewhere.
@MainActor
final class CoreAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let core: CoreController
    private let isDevelopment: Bool
    private var statusItem: NSStatusItem!
    private var window: NSWindow?

    init(core: CoreController, isDevelopment: Bool) {
        self.core = core
        self.isDevelopment = isDevelopment
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        core.start()
        if isDevelopment {
            print("pairing code: \(core.link.pairing?.code.text ?? "none, already paired")")
            fflush(stdout)
            return
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "⌃"
        statusItem.button?.toolTip = "ctrl core"
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        if core.link.pairing != nil || !core.state.hasAccessibility { showWindow() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        core.shutdown()
        CommandRunner.stopAllBeforeQuitting()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(withTitle: core.state.connectionText, action: nil, keyEquivalent: "")
        menu.addItem(withTitle: clientLine, action: nil, keyEquivalent: "")
        menu.addItem(.separator())
        if core.state.isTurnRunning { add(to: menu, "Stop Current Task", #selector(stopTask), ".") }
        add(to: menu, "Clients & Permissions…", #selector(showWindow), ",")
        add(to: menu, "Open Replies Log…", #selector(openReplies), "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit ctrl core", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    private var clientLine: String {
        if case .failed(let reason) = core.link.state { return reason }
        return core.link.connectedClient.map { "Connected to \($0.name)" } ?? "No client connected"
    }

    private func add(to menu: NSMenu, _ title: String, _ action: Selector, _ key: String) {
        menu.addItem(withTitle: title, action: action, keyEquivalent: key).target = self
    }

    @objc private func stopTask() { core.stopTask() }
    @objc private func openReplies() { core.openRepliesLog() }

    @objc private func showWindow() {
        if window == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: CoreWindow(core: core)))
            window.title = "ctrl core"
            window.styleMask = [.titled, .closable, .miniaturizable]
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

@main
struct CtrlCoreMain {
    /// `--state <folder>` keeps everything in that folder, shows no menu bar item, and prints the pairing code.
    @MainActor
    static func main() {
        do {
            let args = try ParsedCLIArgs.parse(
                Array(CommandLine.arguments.dropFirst()), booleanFlags: [], valueFlags: ["--state", "--port"]
            )
            let folder = args.option("--state").map { URL(fileURLWithPath: $0, isDirectory: true) }
            var port = LinkAddress.defaultPort
            if let typed = args.option("--port") {
                guard let number = UInt16(typed) else { throw CocoaError(.formatting, userInfo: [NSLocalizedDescriptionKey: "Not a port: \(typed)"]) }
                port = number
            }
            let core = CoreController(storage: try folder.map(CoreStorage.folder) ?? .home, port: port)
            let delegate = CoreAppDelegate(core: core, isDevelopment: folder != nil)
            NSApplication.shared.delegate = delegate
            withExtendedLifetime(delegate) { NSApplication.shared.run() }
        } catch {
            fputs("ctrl core: \(error.localizedDescription)\n", stderr)
            exit(2)
        }
    }
}
