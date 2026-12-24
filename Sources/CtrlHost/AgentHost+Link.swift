import CtrlLink

public extension LinkServer {
    /// Puts whichever client is connected in touch with this core.
    func serve(_ host: AgentHost) {
        onConnect = { host.attach($0) }
        onMessage = { host.receive($0) }
        onDisconnect = { host.detach(undelivered: $0) }
    }
}
