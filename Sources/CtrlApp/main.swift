import AppKit
import AVFoundation
import CtrlAgent
import CtrlCore
import CtrlInference
import CtrlSystem
import Foundation

/// Phase 1 signed `Ctrl.app` menu-bar shell (`LSUIElement`, monochrome `⌃` glyph).
/// Connects to `infer`, runs real-root KV-cache pre-warming at launch, wires `Esc Esc` killswitch,
/// and surfaces live macOS TCC readiness.
@MainActor
final class CtrlAppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var statusLineItem: NSMenuItem!
    private var permissionsItem: NSMenuItem!
    private let configStore = CtrlConfigStore()
    private let inputTap = UserInputTap()
    private var coordinator: TurnCoordinator?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupMenuBar()
        refreshPermissions()
        setupCoordinatorAndKillSwitch()
        Task { await probeAndWarmUp() }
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

        let probeItem = NSMenuItem(title: "Probe & Pre-Warm Server", action: #selector(handleProbe), keyEquivalent: "r")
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

    private func setupCoordinatorAndKillSwitch() {
        do {
            let config = configStore.load()
            let systemPrompt = try PromptLoader.load("system.md")
            let store = try CtrlStore()
            let client = SfnxClient(baseURL: config.serverBaseURL)
            let env = LiveDesktopEnvironment(dryRun: false)
            let coord = try TurnCoordinator(
                inference: client,
                environment: env,
                store: store,
                config: config,
                systemPrompt: systemPrompt,
                inventory: SystemInventory.capture()
            )
            self.coordinator = coord

            inputTap.onDecision = { decision, _ in
                if decision == .killAll || decision == .interrupt {
                    Task { await coord.cancelCurrentTurn(reason: decision == .killAll ? "Esc Esc kill switch" : "user takeover") }
                }
            }
            _ = inputTap.start()
        } catch {
            statusLineItem.title = "Init error: \(error)"
            CtrlLogger.shared.error("app", "Failed to initialize TurnCoordinator: \(error)")
        }
    }

    private func refreshPermissions() {
        let ax = AXPermission.trusted ? "AX✓" : "AX✗"
        let sr = ScreenCapturer.hasPermission ? "Screen✓" : "Screen✗"
        let mic = MicStreamer.permission == .authorized ? "Mic✓" : "Mic?"
        permissionsItem.title = "Permissions: \(ax)  \(sr)  \(mic)"
    }

    private func probeAndWarmUp() async {
        let config = configStore.load()
        statusLineItem.title = "Server: warming \(config.serverBaseURL.host() ?? "infer")…"
        let client = SfnxClient(baseURL: config.serverBaseURL)
        do {
            let models = try await client.listModels(timeoutSeconds: 5)
            let loaded = models.first(where: { $0.id == config.modelID }) ?? models.first
            let name = loaded?.id ?? config.modelID
            if let coord = coordinator {
                let warm = try await coord.warmUpThread()
                let ttft = warm.ttftMs.map { String(format: "%.0fms", $0) } ?? "ok"
                statusLineItem.title = "Server: \(name) (warmed \(ttft))"
                CtrlLogger.shared.info("app", "Warmed \(name) real-root prefix in \(ttft)")
            } else {
                statusLineItem.title = "Server: \(name) (\(loaded?.status ?? "ok"))"
            }
        } catch {
            statusLineItem.title = "Server: unreachable (\(error.localizedDescription.prefix(40)))"
            CtrlLogger.shared.warn("app", "Server probe/warm-up failed: \(error)")
        }
    }

    @objc private func handleProbe() {
        refreshPermissions()
        Task { await probeAndWarmUp() }
    }

    @objc private func handleRequestAX() {
        _ = AXPermission.check(prompt: true)
        refreshPermissions()
    }

    @objc private func handleQuit() {
        inputTap.stop()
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
