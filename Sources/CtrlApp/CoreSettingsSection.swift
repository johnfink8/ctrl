import CtrlLink
import SwiftUI

/// Where ctrl does its work: in this app, or in a ctrl core on another machine.
struct CoreSettingsSection: View {
    let controller: AppController
    /// Shows the pairing form before there is anything to switch to.
    @State private var wantsRemote = false
    @State private var address = ""
    @State private var code = ""

    private var showsRemote: Bool { controller.usesRemoteCore || wantsRemote }

    var body: some View {
        Section("Where ctrl Works") {
            Picker("Controls the apps on", selection: Binding(
                get: { showsRemote },
                set: { remote in
                    wantsRemote = remote
                    if !remote || controller.pairedCore != nil { controller.useRemoteCore(remote) }
                }
            )) {
                Text("This Mac").tag(false)
                Text("Another machine").tag(true)
            }
            .pickerStyle(.segmented)

            if showsRemote {
                if let paired = controller.pairedCore {
                    connection(to: paired)
                } else {
                    pairingForm
                }
                if let error = controller.pairingError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
            }
        }
    }

    @ViewBuilder
    private func connection(to paired: PairedCore) -> some View {
        LabeledContent(paired.name) {
            HStack(spacing: 6) {
                Circle().fill(dot).frame(width: 8, height: 8)
                Text(status)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
        }
        LabeledContent("Address") {
            HStack(spacing: 8) {
                addressField.onSubmit { controller.moveCore(to: address) }
                Button("Apply") { controller.moveCore(to: address) }
                    .disabled(address.trimmingCharacters(in: .whitespaces) == paired.address.text)
            }
        }
        .onAppear { address = paired.address.text }
        .onChange(of: paired.address) { _, next in address = next.text }
        HStack {
            Spacer()
            if !controller.isCoreConnected { Button("Connect Now") { controller.reconnect() } }
            Button("Forget", role: .destructive) {
                wantsRemote = true
                controller.forgetPairing()
            }
        }
    }

    @ViewBuilder
    private var pairingForm: some View {
        Text("Open ctrl core on the other machine, choose Pair a Client there, and enter what it shows. Until then ctrl works on this Mac.")
            .font(.caption)
            .foregroundStyle(.secondary)
        LabeledContent("Address") { addressField }
        LabeledContent("Pairing Code") {
            HStack(spacing: 8) {
                TextField("", text: $code, prompt: Text("7K3M-9QXR"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .onSubmit(pair)
                Button("Pair", action: pair)
                    .disabled(controller.isPairing || address.isEmpty || code.isEmpty)
                if controller.isPairing { ProgressView().controlSize(.small) }
            }
        }
    }

    private var addressField: some View {
        TextField("", text: $address, prompt: Text("192.168.64.2"))
            .labelsHidden()
            .textFieldStyle(.roundedBorder)
    }

    private func pair() {
        guard !controller.isPairing else { return }
        Task {
            if await controller.pair(address: address, code: code) { code = "" }
        }
    }

    private var dot: Color {
        switch controller.linkState {
        case .connected: .green
        case .connecting: .secondary
        case .retrying: .orange
        case .stopped: .red
        case nil: .secondary
        }
    }

    private var status: String {
        switch controller.linkState {
        case .connected: "Connected"
        case .connecting: "Connecting…"
        case .retrying(let reason): "\(reason) Trying again…"
        case .stopped(let problem): problem.localizedDescription
        case nil: "Not in use"
        }
    }
}
