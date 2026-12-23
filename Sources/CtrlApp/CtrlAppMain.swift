import AppKit
import SwiftUI

/// Monochrome `⌃` menu-bar delegate (`LSUIElement`) wiring the ambient HUD panels,
/// Spotlight-style Command Bar, Traces inspector, and 4-pane native Settings window.
@MainActor
final class CtrlAppDelegate: NSObject, NSApplicationDelegate {
    private let controller = AppController()
    private var hudManager: AmbientHUDManager!
    private var commandBarManager: CommandBarManager!

    private var statusItem: NSStatusItem!
    private var statusLineItem: NSMenuItem!
    private var liveToggleItem: NSMenuItem!
    private var settingsWindow: NSWindow?
    private var tracesWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        hudManager = AmbientHUDManager(controller: controller)
        commandBarManager = CommandBarManager(controller: controller)

        setupMenuBar()

        controller.onHUDStateChanged = { [weak self] state in
            self?.hudManager.update(for: state)
            self?.refreshMenuState()
        }
        controller.onCommandBarToggle = { [weak self] in
            self?.commandBarManager.toggle()
        }
        controller.onStatusGlyphAccentChanged = { [weak self] active in
            self?.updateStatusGlyph(active: active)
        }

        controller.start()
        refreshMenuState()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.shutdown()
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        updateStatusGlyph(active: false)

        let menu = NSMenu()
        menu.delegate = self

        statusLineItem = NSMenuItem(title: "Connecting…", action: nil, keyEquivalent: "")
        statusLineItem.isEnabled = false
        menu.addItem(statusLineItem)

        menu.addItem(.separator())

        let cmdItem = NSMenuItem(title: "Command Bar…", action: #selector(handleCommandBar), keyEquivalent: " ")
        cmdItem.keyEquivalentModifierMask = [.option]
        cmdItem.target = self
        menu.addItem(cmdItem)

        liveToggleItem = NSMenuItem(title: "Toggle Live Listening", action: #selector(handleToggleLive), keyEquivalent: "l")
        liveToggleItem.target = self
        menu.addItem(liveToggleItem)

        let newThreadItem = NSMenuItem(title: "New Thread", action: #selector(handleNewThread), keyEquivalent: "n")
        newThreadItem.target = self
        menu.addItem(newThreadItem)

        menu.addItem(.separator())

        let tracesItem = NSMenuItem(title: "Traces & Memory…", action: #selector(handleTraces), keyEquivalent: "t")
        tracesItem.target = self
        menu.addItem(tracesItem)

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(handleSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit ctrl", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func updateStatusGlyph(active: Bool) {
        guard let button = statusItem?.button else { return }
        let color: NSColor = active ? .controlAccentColor : .labelColor
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
            .foregroundColor: color,
        ]
        button.attributedTitle = NSAttributedString(string: "⌃", attributes: attrs)
        button.toolTip = active ? "ctrl — active" : "ctrl"
    }

    private func refreshMenuState() {
        statusLineItem?.title = controller.serverStatusText
        liveToggleItem?.state = controller.isLiveListening ? .on : .off
        liveToggleItem?.title = controller.isLiveListening ? "Live Listening (On)" : "Toggle Live Listening"
    }

    @objc private func handleCommandBar() {
        commandBarManager.toggle()
    }

    @objc private func handleToggleLive() {
        controller.toggleLiveListening()
        refreshMenuState()
    }

    @objc private func handleNewThread() {
        Task {
            await controller.resetThreadAndWarmUp()
            refreshMenuState()
        }
    }

    @objc private func handleTraces() {
        if tracesWindow == nil {
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 720, height: 460),
                styleMask: [.titled, .closable, .resizable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            win.title = "ctrl — Traces"
            win.isReleasedWhenClosed = false
            win.center()
            win.contentView = NSHostingView(rootView: TracesInspectorView(controller: controller))
            tracesWindow = win
        }
        controller.reloadTraces()
        NSApp.activate(ignoringOtherApps: true)
        tracesWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func handleSettings() {
        if settingsWindow == nil {
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 720, height: 540),
                styleMask: [.titled, .closable, .resizable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            win.title = "ctrl Settings"
            win.minSize = NSSize(width: 680, height: 480)
            win.isReleasedWhenClosed = false
            win.center()
            win.contentView = NSHostingView(rootView: SettingsRootView(controller: controller))
            settingsWindow = win
        }
        controller.refreshPermissionsAndDevices()
        controller.reloadMemorySnapshots()
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }
}

extension CtrlAppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        refreshMenuState()
    }
}

@main
struct CtrlAppMain {
    static func main() {
        let app = NSApplication.shared
        let delegate = CtrlAppDelegate()
        app.delegate = delegate
        app.run()
    }
}
