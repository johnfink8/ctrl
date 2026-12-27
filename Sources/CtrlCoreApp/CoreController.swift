import AppKit
import CtrlAgent
import CtrlCore
import CtrlHost
import CtrlLink
import CtrlSystem
import CtrlTTS
import Foundation
import Observation
import SystemConfiguration

/// Where everything the core remembers is kept.
struct CoreStorage {
    var settings: HostSettingsStore
    var secrets: any SecretStore
    var vault: any LinkVault
    /// Nil for the usual places in this user's home folder.
    var folder: URL?

    static var home: CoreStorage {
        CoreStorage(settings: HostSettingsStore(), secrets: KeychainSecretStore(), vault: KeychainLinkVault())
    }

    /// Everything in one folder, so a core under development leaves the real one alone. API keys are not kept.
    static func folder(_ folder: URL) throws -> CoreStorage {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return CoreStorage(
            settings: HostSettingsStore(backing: FileConfigBacking(folder: folder)),
            secrets: InMemorySecretStore(),
            vault: FileLinkVault(folder: folder.appendingPathComponent("link")),
            folder: folder
        )
    }
}

private struct FileConfigBacking: ConfigBacking {
    let folder: URL

    private func file(_ key: String) -> URL { folder.appendingPathComponent("\(key).json") }

    func readData(forKey key: String) -> Data? {
        let file = file(key)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        do {
            return try Data(contentsOf: file)
        } catch {
            fatalError("Cannot read \(file.path): \(error)")
        }
    }

    func writeData(_ data: Data?, forKey key: String) {
        let file = file(key)
        do {
            if let data {
                try data.write(to: file, options: .atomic)
            } else if FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
            }
        } catch {
            fatalError("Cannot write \(file.path): \(error)")
        }
    }
}

/// The core on its own: the agent, and the link its clients reach it through.
@MainActor
@Observable
final class CoreController {
    private(set) var state = HostState()
    let link: LinkServer

    @ObservationIgnored private let host: AgentHost
    @ObservationIgnored private let desktop = DesktopPresence()
    @ObservationIgnored private let port: UInt16
    @ObservationIgnored private var permissionCheck: Task<Void, Never>?
    @ObservationIgnored private var activity: (any NSObjectProtocol)?

    init(storage: CoreStorage, port: UInt16) {
        self.port = port
        var services = HostServices.live(
            presence: desktop.presence,
            secretStore: CachingSecretStore(storage.secrets),
            engines: [.paradee: ParadeeEngine()],
            saveSettings: { try storage.settings.save($0) }
        )
        if storage.folder == nil { services.startAtLogin = LoginItem.set }
        if let folder = storage.folder {
            services.openStore = { try CtrlStore(path: folder.appendingPathComponent("ctrl.sqlite").path) }
            services.skillStore = SkillStore(rootDirectory: folder.appendingPathComponent("skills"))
            services.replyLog = ReplyLogWriter(fileURL: folder.appendingPathComponent("replies.md"))
        }
        host = AgentHost(settings: storage.settings.load(), services: services)
        link = LinkServer(name: Self.machineName, vault: storage.vault)
        state = host.state
        host.onStateChange = { [weak self] in self?.state = $0 }
        link.serve(host)
        desktop.onKillSwitch = { [host] in
            CtrlLogger.shared.info("app", "Esc Esc on the machine being controlled")
            host.receive(.request(id: UUID(), .killSwitch))
        }
    }

    func start() {
        // Nobody sits at this machine, so macOS would let its screen lock, and ctrl cannot use apps behind a lock screen.
        // It would also slow down an app that has no windows.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleDisplaySleepDisabled], reason: "Answering ctrl clients"
        )
        link.start(port: port)
        if link.pairedClients.isEmpty { link.startPairing() }
        permissionCheck = Task { [weak self] in
            while !Task.isCancelled {
                self?.checkPermissions()
                try? await Task.sleep(for: .seconds(2))
            }
        }
        Task { await host.start() }
    }

    func shutdown() {
        permissionCheck?.cancel()
        // The core goes first, so its last words still have a client to go to.
        host.shutdown()
        link.stop()
        desktop.stop()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
    }

    private func checkPermissions() {
        host.receive(.refreshPermissions)
        if host.state.hasAccessibility { desktop.start() }
    }

    func restartLink() {
        link.stop()
        link.start(port: port)
    }

    func stopTask() { host.receive(.stopTask) }
    func openRepliesLog() { host.receive(.open(.repliesLog)) }
    func askForAccessibility() { _ = AXPermission.check(prompt: true) }
    func askForScreenRecording() { host.receive(.askForScreenRecording) }

    func forget(_ client: PairedClient) {
        do {
            try link.forget(client.id)
        } catch {
            CtrlLogger.shared.error("link", "Could not forget \(client.name): \(error)")
            NSAlert(error: error).runModal()
        }
    }

    // MARK: - Where Clients Find This Machine

    static var machineName: String {
        SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "ctrl core"
    }

    /// What to type into a client, best first. The name keeps working when the address changes.
    static var addresses: [String] {
        let name = (SCDynamicStoreCopyLocalHostName(nil) as String?).map { "\($0).local" }
        return ipv4Addresses + [name].compactMap { $0 }
    }

    private static var ipv4Addresses: [String] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        return sequence(first: first, next: { $0.pointee.ifa_next }).compactMap { interface in
            let flags = Int32(interface.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, let address = interface.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_INET), String(cString: interface.pointee.ifa_name).hasPrefix("en")
            else { return nil }
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0
            else { return nil }
            return String(decoding: text.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        }
    }
}
