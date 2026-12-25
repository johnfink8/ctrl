import AppKit
import CtrlCore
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
    private var stopTaskItem: NSMenuItem!
    private var watchItems: [NSMenuItem] = []
    private var isGlyphActive = false
    private var setupNeededItem: NSMenuItem!
    private var commandBarMenuItem: NSMenuItem!
    private var liveToggleItem: NSMenuItem!
    private var ttsToggleItem: NSMenuItem!
    private var reopenAnswerItem: NSMenuItem!
    private var settingsWindow: NSWindow?
    private var settingsPaneState = SettingsPaneSelection()
    private var tracesWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupMainEditMenu()
        hudManager = AmbientHUDManager(controller: controller)
        commandBarManager = CommandBarManager(controller: controller)

        setupMenuBar()

        controller.onHUDStateChanged = { [weak self] state in
            self?.hudManager.update(for: state)
        }
        controller.onCommandBarToggle = { [weak self] in
            self?.commandBarManager.toggle()
        }
        controller.onStatusGlyphAccentChanged = { [weak self] active in
            self?.updateStatusGlyph(active: active)
        }
        controller.onWatchesChanged = { [weak self] in
            self?.showWatches()
        }
        controller.onOpenSettings = { [weak self] in
            self?.handleSettings()
        }

        controller.start()
        refreshMenuState(refreshSystemDevices: true)

        if controller.pairedCore == nil || controller.needsRequiredPermissions { handleSettings() }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        controller.refreshPermissionsAndDevices()
    }

    /// Low fix: Install standard macOS Edit menu so ⌘C / ⌘V / ⌘X / ⌘A / ⌘Z work in Settings and Command Bar.
    private func setupMainEditMenu() {
        let mainMenu = NSMenu()
        let appItem = NSMenuItem()
        let appSub = NSMenu()
        appSub.addItem(withTitle: "Quit ctrl", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appSub
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)
        NSApp.mainMenu = mainMenu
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

        stopTaskItem = NSMenuItem(title: "Stop Current Task", action: #selector(handleStopTask), keyEquivalent: ".")
        stopTaskItem.target = self
        stopTaskItem.isHidden = true
        menu.addItem(stopTaskItem)

        setupNeededItem = NSMenuItem(title: "Setup Required: Grant Permissions…", action: #selector(handleSettings), keyEquivalent: "")
        setupNeededItem.target = self
        setupNeededItem.isHidden = true
        menu.addItem(setupNeededItem)

        menu.addItem(.separator())

        commandBarMenuItem = NSMenuItem(title: "Command Bar…", action: #selector(handleCommandBar), keyEquivalent: "")
        commandBarMenuItem.target = self
        menu.addItem(commandBarMenuItem)

        liveToggleItem = NSMenuItem(title: "Toggle Live Listening", action: #selector(handleToggleLive), keyEquivalent: "l")
        liveToggleItem.target = self
        menu.addItem(liveToggleItem)

        ttsToggleItem = NSMenuItem(title: "Speak Replies", action: #selector(handleToggleTTS), keyEquivalent: "s")
        ttsToggleItem.target = self
        menu.addItem(ttsToggleItem)

        let newThreadItem = NSMenuItem(title: "New Thread", action: #selector(handleNewThread), keyEquivalent: "n")
        newThreadItem.target = self
        menu.addItem(newThreadItem)

        menu.addItem(.separator())

        let tracesItem = NSMenuItem(title: "Traces & Memory…", action: #selector(handleTraces), keyEquivalent: "t")
        tracesItem.target = self
        menu.addItem(tracesItem)

        reopenAnswerItem = NSMenuItem(title: "Reopen Last Answer", action: #selector(handleReopenLastAnswer), keyEquivalent: "r")
        reopenAnswerItem.target = self
        reopenAnswerItem.isHidden = true
        menu.addItem(reopenAnswerItem)

        let repliesLogItem = NSMenuItem(title: "Open Replies Log…", action: #selector(handleOpenRepliesLog), keyEquivalent: "")
        repliesLogItem.target = self
        menu.addItem(repliesLogItem)

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(handleSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit ctrl", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func showWatches() {
        guard let menu = statusItem?.menu else { return }
        watchItems.forEach(menu.removeItem)
        watchItems = WatchMenu.items(
            for: controller.core.watches, target: self, cancel: #selector(handleCancelWatch), cancelAll: #selector(handleCancelWatches)
        )
        let start = menu.index(of: stopTaskItem) + 1
        for (offset, item) in watchItems.enumerated() { menu.insertItem(item, at: start + offset) }
        updateStatusGlyph(active: isGlyphActive)
    }

    private func updateStatusGlyph(active: Bool) {
        isGlyphActive = active
        guard let button = statusItem?.button else { return }
        let color: NSColor = active ? .controlAccentColor : .labelColor
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
            .foregroundColor: color,
        ]
        let title = NSMutableAttributedString(string: "⌃", attributes: attrs)
        let watching = controller.core.watches.count
        if watching > 0 {
            title.append(NSAttributedString(string: " \(watching)", attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
                .foregroundColor: color,
            ]))
        }
        button.attributedTitle = title
        button.toolTip = (active ? "ctrl — active" : "ctrl") + (watching > 0 ? ", watching \(watching)" : "")
    }

    /// H6: Only re-query permissions & audio devices when the menu opens or app activates, NEVER per HUD frame.
    private func refreshMenuState(refreshSystemDevices: Bool = false) {
        if refreshSystemDevices {
            controller.refreshPermissionsAndDevices()
        }
        statusLineItem?.title = controller.statusText
        stopTaskItem?.isHidden = !controller.core.isTurnRunning
        commandBarMenuItem?.title = "Command Bar… (\(controller.config.commandBarShortcut))"
        if controller.pairedCore == nil {
            setupNeededItem?.title = "Setup Needed: Pair with a Core…"
            setupNeededItem?.isHidden = false
        } else if let missing = controller.missingRequiredPermissionsSummary {
            setupNeededItem?.title = "Setup Needed: Grant \(missing)…"
            setupNeededItem?.isHidden = false
        } else {
            setupNeededItem?.isHidden = true
        }
        liveToggleItem?.state = controller.isLiveListening ? .on : .off
        if controller.isLiveListening {
            liveToggleItem?.title = controller.isLivePaused ? "Live Listening (Paused)" : "Live Listening (On)"
        } else {
            liveToggleItem?.title = "Toggle Live Listening"
        }
        ttsToggleItem?.state = controller.coreSettings?.ttsEnabled == true ? .on : .off
        reopenAnswerItem?.isHidden = !controller.answerDeck.hasHistory || controller.answerDeck.isVisible
    }

    @objc private func handleStopTask() {
        controller.stopCurrentTask()
        refreshMenuState()
    }

    @objc private func handleCancelWatches() {
        controller.cancelAllWatches()
    }

    @objc private func handleCancelWatch(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        controller.cancelWatch(id)
    }

    @objc private func handleCommandBar() {
        commandBarManager.toggle()
    }

    @objc private func handleToggleLive() {
        controller.toggleLiveListening()
        refreshMenuState()
    }

    @objc private func handleToggleTTS() {
        controller.toggleTTS()
        refreshMenuState()
    }

    @objc private func handleNewThread() {
        Task {
            await controller.startNewThread()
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
        controller.edit(.reloadTraces)
        NSApp.activate(ignoringOtherApps: true)
        tracesWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func handleReopenLastAnswer() {
        controller.reopenLastAnswer()
    }

    @objc private func handleOpenRepliesLog() {
        controller.open(.repliesLog)
    }

    @objc private func handleSettings() {
        openSettings(pane: controller.pairedCore != nil && controller.needsRequiredPermissions ? .safety : .server)
    }

    private func openSettings(pane: SettingsRootView.Pane) {
        settingsPaneState.selection = pane
        if settingsWindow == nil {
            let win = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 740, height: 540),
                styleMask: [.titled, .closable, .resizable, .miniaturizable],
                backing: .buffered,
                defer: false
            )
            win.title = "ctrl Settings"
            win.minSize = NSSize(width: 700, height: 480)
            win.isReleasedWhenClosed = false
            win.center()
            win.contentView = NSHostingView(rootView: SettingsHostView(controller: controller, state: settingsPaneState))
            settingsWindow = win
        }
        controller.refreshPermissionsAndDevices()
        controller.edit(.reload)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
    }
}

extension CtrlAppDelegate: NSMenuDelegate {
    func menuWillOpen(_ menu: NSMenu) {
        refreshMenuState(refreshSystemDevices: true)
    }
}

@MainActor
@Observable
final class SettingsPaneSelection {
    var selection: SettingsRootView.Pane = .server
}

private struct SettingsHostView: View {
    let controller: AppController
    @Bindable var state: SettingsPaneSelection

    var body: some View {
        SettingsRootView(controller: controller, selection: $state.selection)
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
