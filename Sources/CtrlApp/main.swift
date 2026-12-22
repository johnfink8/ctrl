import AppKit
import AVFoundation
import CtrlAgent
import CtrlCore
import CtrlInference
import CtrlSystem
import Foundation

/// Minimal Phase 1 signed `Ctrl.app` menu-bar shell (`LSUIElement`, monochrome `⌃` glyph).
/// Verifies ATS `NSAllowsLocalNetworking`, Local Network permission, bundled `prompts/`,
/// and stable TCC identity across rebuilds before Phase 2 adds voice + full HUD + Settings panes.
@MainActor
final class CtrlAppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var statusLineItem: NSMenuItem!
    private var permissionsItem: NSMenuItem!
    private let configStore = CtrlConfigStore()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupMenuBar()
        refreshPermissions()
        Task { await probeServer() }
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.title = "⌃"
            button.font = .systemFont(ofSize: 15, weight: .semibold)
            button.toolTip = "ctrl"
        }

        let menu = NSMenu()
        statusLineItem = NSMenuItem(title: "Server: connecting…", action: nil, keyEquivalent: "")
        statusLineItem.isEnabled = false
        menu.addItem(statusLineItem)

        permissionsItem = NSMenuItem(title: "Permissions: checking…", action: nil, keyEquivalent: "")
        permissionsItem.isEnabled = false
        menu.addItem(permissionsItem)

        menu.addItem(.separator())

        let probeItem = NSMenuItem(title: "Probe Server Now", action: #selector(handleProbe), keyEquivalent: "r")
        probeItem.target = self
        menu.addItem(probeItem)

        let axItem = NSMenuItem(title: "Request Accessibility…", action: #selector(handleRequestAX), keyEquivalent: "")
        axItem.target = self
        menu.addItem(axItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit ctrl", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    private func refreshPermissions() {
        let ax = AXPermission.trusted ? "AX✓" : "AX✗"
        let sr = ScreenCapturer.hasPermission ? "Screen✓" : "Screen✗"
        let mic = MicStreamer.permission == .authorized ? "Mic✓" : "Mic?"
        permissionsItem.title = "Permissions: \(ax)  \(sr)  \(mic)"
    }

    private func probeServer() async {
        let config = configStore.load()
        statusLineItem.title = "Server: probing \(config.serverBaseURL.host() ?? "infer")…"
        let client = SfnxClient(baseURL: config.serverBaseURL)
        do {
            let models = try await client.listModels(timeoutSeconds: 5)
            let loaded = models.first(where: { $0.id == config.modelID }) ?? models.first
            let name = loaded?.id ?? "no model"
            statusLineItem.title = "Server: \(name) (\(loaded?.status ?? "ok"))"
            CtrlLogger.shared.info("app", "Connected to \(config.serverBaseURL.absoluteString): \(name)")
        } catch {
            statusLineItem.title = "Server: unreachable (\(error.localizedDescription.prefix(40)))"
            CtrlLogger.shared.warn("app", "Server probe failed: \(error)")
        }
    }

    @objc private func handleProbe() {
        refreshPermissions()
        Task { await probeServer() }
    }

    @objc private func handleRequestAX() {
        _ = AXPermission.check(prompt: true)
        refreshPermissions()
    }

    @objc private func handleQuit() {
        NSApp.terminate(nil)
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
