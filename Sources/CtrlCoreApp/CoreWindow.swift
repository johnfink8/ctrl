import AppKit
import CtrlLink
import SwiftUI

/// The only window a core has: how to reach it, who may, and what macOS lets it do. Everything else is set from a client.
struct CoreWindow: View {
    let core: CoreController

    var body: some View {
        Form {
            Section("Clients") { clients }
            Section("macOS Permissions") {
                permission(
                    "Accessibility", "Lets ctrl read and use the apps on this machine.",
                    granted: core.state.hasAccessibility, pane: "Privacy_Accessibility", ask: core.askForAccessibility
                )
                permission(
                    "Screen Recording", "Lets ctrl look at the screen when it needs to.",
                    granted: core.state.hasScreenRecording, pane: "Privacy_ScreenCapture", ask: core.askForScreenRecording
                )
            }
            Section("Model Server") {
                Text(core.state.connectionText)
                    .foregroundStyle(core.state.connection == .error ? .red : .secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        .frame(minHeight: 420)
    }

    @ViewBuilder
    private var clients: some View {
        if case .failed(let reason) = core.link.state {
            HStack {
                Text(reason).foregroundStyle(.red)
                Spacer()
                Button("Try Again") { core.restartLink() }
            }
        }
        if let pairing = core.link.pairing {
            VStack(spacing: 6) {
                Text("On the device you talk to, open ctrl Settings > Server and enter:")
                    .foregroundStyle(.secondary)
                Text(CoreController.addresses.first ?? "No network")
                    .font(.system(.title2, design: .monospaced))
                    .textSelection(.enabled)
                Text(pairing.code.text)
                    .font(.system(size: 38, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
                HStack(spacing: 4) {
                    Text("Works once, for")
                    Text(pairing.expires, style: .relative)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if CoreController.addresses.count > 1 {
                    Text("Also reachable as \(CoreController.addresses.dropFirst().joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button("Cancel") { core.link.cancelPairing() }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
        } else {
            Button("Pair a Client…") { core.link.startPairing() }
        }
        ForEach(core.link.pairedClients) { client in
            HStack {
                Circle()
                    .fill(core.link.connectedClient?.id == client.id ? .green : .secondary.opacity(0.4))
                    .frame(width: 8, height: 8)
                Text(client.name)
                Text(core.link.connectedClient?.id == client.id ? "Connected" : "Not connected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Forget", role: .destructive) { core.forget(client) }
                    .controlSize(.small)
            }
        }
    }

    private func permission(
        _ title: String, _ purpose: String, granted: Bool, pane: String, ask: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(granted ? .green : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(purpose).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if granted {
                Text("Granted").foregroundStyle(.secondary)
            } else {
                Button("Ask", action: ask).controlSize(.small)
                Button("System Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
                }
                .controlSize(.small)
            }
        }
    }
}
