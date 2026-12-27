import CtrlLink
import SwiftUI

/// The core ctrl works through, on the machine whose apps it controls.
struct CoreSettingsSection: View {
    let controller: AppController
    @State private var address = ""
    @State private var code = ""

    var body: some View {
        Section("Where ctrl Works") {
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
        if let core = controller.coreSettings {
            VStack(alignment: .leading, spacing: 2) {
                Toggle("Start ctrl core at Login", isOn: Binding(
                    get: { core.startsAtLogin },
                    set: { on in controller.changeCoreSettings { $0.startsAtLogin = on } }
                ))
                if let problem = controller.core.loginItemProblem {
                    Text("On \(paired.name): \(problem)").font(.caption).foregroundStyle(.red)
                }
            }
        }
        HStack {
            Spacer()
            if !controller.isCoreConnected { Button("Connect Now") { controller.reconnect() } }
            Button("Forget", role: .destructive) { controller.forgetPairing() }
        }
    }

    @ViewBuilder
    private var pairingForm: some View {
        Text("Open ctrl core on the machine ctrl should work on, choose Pair a Client there, and enter what it shows.")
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
        case nil: "Not paired"
        }
    }
}
