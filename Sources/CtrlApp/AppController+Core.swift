import CtrlCore
import CtrlLink
import Foundation
import SystemConfiguration

/// Pairing with a core, reaching it, and coping without it.
extension AppController {
    private static let pairingName = "core"

    var isCoreConnected: Bool { linkState == .connected }
    var coreName: String { pairedCore?.name ?? "the core" }

    /// One line on how the core is doing, for the menu.
    var statusText: String {
        isCoreConnected ? "\(coreName): \(core.connectionText)" : core.connectionText
    }

    // MARK: - Opening and Closing

    /// Prepares the link to the paired core, if there is one. `LinkClient.start` connects it.
    func openCore() {
        do {
            pairedCore = try vault.load(PairedCore.self, Self.pairingName)
        } catch {
            CtrlLogger.shared.error("link", "Could not read the pairing: \(error)")
            let problem = "The saved pairing could not be read: \(error.localizedDescription)"
            pairingError = problem
            linkChanged(to: .stopped(.unreachable(problem)))
            return
        }
        guard let pairedCore else {
            linkState = nil
            core = HostState()
            core.connection = .error
            core.connectionText = "Not paired with a core yet. Pair one in Settings."
            return
        }
        let link = LinkClient(core: pairedCore)
        self.link = link
        linkState = .connecting
        core = HostState()
        connection = HostConnection { [weak link] in link?.send($0) ?? false }
        connection.onMessage = { [weak self] in self?.handle($0) }
        link.onMessage = { [connection] in connection.receive($0) }
        link.onState = { [weak self] in self?.linkChanged(to: $0) }
        link.onUnconfirmed = { [weak self] in self?.recover($0) }
    }

    /// The connection dropped before the core confirmed these. Stopping twice does no harm, but asking twice might.
    private func recover(_ messages: [ClientMessage]) {
        var requests: [String] = []
        for message in messages {
            if case .submit(let text, _, _) = message { requests.append(text) } else { oweStop(message) }
        }
        if !requests.isEmpty {
            showInPanel(prompt: "The connection dropped, so this may not have arrived", requests.joined(separator: "\n\n"))
        }
        if stopOwed != nil { sayStopIsOwed() }
    }

    func closeCore() {
        connection.onMessage = nil
        link?.onState = { _ in }
        link?.stop()
        link = nil
        connection.dropped()
        connection = HostConnection { _ in false }
        stopOwed = nil
    }

    private func reopenCore() {
        closeCore()
        speaker.stop()
        _ = speaker.coreLeft()
        forgetWhatTheCoreRemembers()
        setHUD(.idle)
        openCore()
        refreshStatusGlyph()
        link?.start()
    }

    // MARK: - Pairing

    /// Pairs with the core at this address and connects to it.
    func pair(address typedAddress: String, code typedCode: String) async -> Bool {
        pairingError = nil
        guard let address = LinkAddress(typedAddress) else {
            pairingError = "Enter the address the core is showing, for example 192.168.64.2."
            return false
        }
        guard let code = PairingCode(typedCode) else {
            pairingError = "A pairing code looks like 7K3M-9QXR."
            return false
        }
        isPairing = true
        defer { isPairing = false }
        do {
            let name = SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac"
            let paired = try await LinkClient.pair(with: address, code: code, clientName: name)
            try vault.save(paired, Self.pairingName)
        } catch {
            pairingError = error.localizedDescription
            return false
        }
        reopenCore()
        return true
    }

    /// For when the paired machine got another address. Its certificate shows that it is still the same one.
    func moveCore(to typedAddress: String) {
        pairingError = nil
        guard let address = LinkAddress(typedAddress) else {
            pairingError = "Enter the address the core is showing, for example 192.168.64.2."
            return
        }
        guard var moved = pairedCore else { return }
        moved.address = address
        do {
            try vault.save(moved, Self.pairingName)
        } catch {
            pairingError = error.localizedDescription
            return
        }
        reopenCore()
    }

    func reconnect() {
        link?.start()
    }

    func forgetPairing() {
        pairingError = nil
        do {
            try vault.write(nil, Self.pairingName)
        } catch {
            pairingError = error.localizedDescription
            return
        }
        reopenCore()
    }

    // MARK: - The Connection

    func linkChanged(to next: LinkClient.State) {
        linkState = next
        switch next {
        case .connecting:
            core = HostState()
        case .connected:
            if isCapturingVoice { connection.send(.capturingVoice(true)) }
            if let stopOwed {
                self.stopOwed = nil
                connection.send(stopOwed)
                setHUD(.acting(status: "Stopped on \(coreName)"))
                scheduleAutoDismiss(after: 2.0)
            }
        case .retrying(let reason):
            lostCore(reason)
        case .stopped(let problem):
            lostCore(problem.localizedDescription)
        }
    }

    private func lostCore(_ reason: String) {
        let wasRunning = core.isTurnRunning
        var state = HostState()
        state.connection = .error
        state.connectionText = "No connection to \(coreName): \(reason)"
        core = state
        connection.dropped()
        let unheard = speaker.coreLeft()
        if !unheard.isEmpty { showInPanel(prompt: "Spoken reply (the connection dropped)", unheard) }
        if wasRunning {
            setHUD(.error("Lost the connection to \(coreName), which may still be working"))
            scheduleAutoDismiss(after: 4.0)
        }
        refreshStatusGlyph()
    }

    func sayUnreachable(_ consequence: String) {
        setHUD(.error("\(consequence): no connection to \(coreName)"))
        scheduleAutoDismiss(after: 3.0)
    }

    /// Remembers the request if the core cannot be reached, because a lost connection must not keep it working.
    @discardableResult
    func tellCoreToStop(_ message: ClientMessage) -> Bool {
        let reached = connection.send(message)
        if !reached { oweStop(message) }
        return reached
    }

    /// Keeps an Esc Esc that is already owed, since it stops more than anything else does.
    func oweStop(_ message: ClientMessage) {
        if case .request(_, .killSwitch) = stopOwed { return }
        stopOwed = message
    }

    func sayStopIsOwed() {
        setHUD(.error("No connection to \(coreName). It will be told to stop as soon as it is back."))
        scheduleAutoDismiss(after: 5.0)
    }
}
