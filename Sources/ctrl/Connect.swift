import CtrlCore
import CtrlLink
import Foundation

/// `ctrl connect`: a client without voice or windows, for trying a core from a terminal.
@MainActor
final class ConnectCommand {
    private let link: LinkClient
    private let connection: HostConnection
    private let audioFolder: URL?
    private var lastProblem = ""
    private var state = HostState()
    private var outcome: ((Bool) -> Void)?
    private var opened: (() -> Void)?

    nonisolated static let usage = "ctrl connect <address> [--pair <code>] [--save-speech <folder>] [\"<request>\"]"

    static func run(_ args: [String]) async throws {
        do {
            try await start(args)
        } catch let problem as LinkProblem {
            throw Failure(problem.localizedDescription)
        }
    }

    private static func start(_ args: [String]) async throws {
        guard let typed = args.first, let address = LinkAddress(typed) else { throw Failure("USAGE: \(usage)") }
        let parsed = try ParsedCLIArgs.parse(
            Array(args.dropFirst()), booleanFlags: [], valueFlags: ["--pair", "--save-speech"]
        )
        let vault = FileLinkVault(folder: FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ctrl/command-line"))
        let pairings = Pairings(vault: vault)

        if let typed = parsed.option("--pair") {
            guard let code = PairingCode(typed) else { throw Failure("A pairing code looks like 7K3M-9QXR.") }
            let core = try await LinkClient.pair(with: address, code: code, clientName: "Terminal")
            try pairings.save(core)
            print("Paired with \(core.name).")
        }
        guard let core = try pairings.core(at: address) else {
            throw Failure("Not paired with \(address.text) yet. Add --pair <code> with the code the core is showing.")
        }
        let folder = parsed.option("--save-speech").map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let folder { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

        let command = ConnectCommand(core: core, audioFolder: folder)
        try await command.connect()
        let request = parsed.positionals.joined(separator: " ")
        if request.isEmpty {
            await command.converse()
        } else {
            let succeeded = await command.ask(request)
            await command.disconnect()
            if !succeeded { exit(1) }
        }
    }

    struct Failure: LocalizedError, CustomStringConvertible {
        let description: String
        var errorDescription: String? { description }
        init(_ description: String) { self.description = description }
    }

    private init(core: PairedCore, audioFolder: URL?) {
        let link = LinkClient(core: core)
        self.link = link
        self.audioFolder = audioFolder
        connection = HostConnection { link.send($0) }
        connection.onMessage = { [weak self] in self?.show($0) }
        link.onMessage = { [connection] in connection.receive($0) }
        link.onState = { [weak self] in self?.changed(to: $0) }
        link.onUnconfirmed = { messages in
            for message in messages {
                switch message {
                case .submit(let text, _, _): note("The connection dropped, so this may not have arrived: \(text)")
                default: note("The connection dropped, so the core may not have stopped.")
                }
            }
        }
    }

    private func connect() async throws {
        link.start()
        for _ in 0..<100 {
            switch link.state {
            case .connected: return
            case .stopped(let problem): throw problem
            default: try await Task.sleep(for: .milliseconds(100))
            }
        }
        throw Failure("Could not connect. \(lastProblem)")
    }

    private func changed(to state: LinkClient.State) {
        switch state {
        case .connecting: break
        case .connected: note("Connected to \(link.core.name).")
        case .retrying(let reason):
            if reason != lastProblem { note(reason) }
            lastProblem = reason
            dropped()
        case .stopped(let problem):
            note(problem.localizedDescription)
            dropped()
        }
    }

    private func dropped() {
        connection.dropped()
        outcome?(false)
        outcome = nil
    }

    private func ask(_ text: String) async -> Bool {
        await withCheckedContinuation { continuation in
            outcome = { continuation.resume(returning: $0) }
            if !connection.send(.submit(text: text, source: .commandBar)) { dropped() }
        }
    }

    private func converse() async {
        note("Type a request. /stop, /status and /quit do what they say.")
        do {
            for try await line in FileHandle.standardInput.bytes.lines {
                let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
                switch text {
                case "": continue
                case "/quit":
                    return await disconnect()
                case "/stop": connection.send(.stopTask)
                case "/status": describeState()
                default: if !connection.send(.submit(text: text, source: .commandBar)) { note("Not sent: there is no connection.") }
                }
            }
        } catch {
            note("Could not read from the terminal: \(error.localizedDescription)")
        }
        await disconnect()
    }

    private func disconnect() async {
        await withCheckedContinuation { continuation in link.stop { continuation.resume() } }
    }

    private func describeState() {
        guard link.state == .connected else { return note("Not connected. \(lastProblem)") }
        note(state.connectionText)
        note("Accessibility \(state.hasAccessibility ? "granted" : "missing"), Screen Recording \(state.hasScreenRecording ? "granted" : "missing")")
        if state.isTurnRunning { note("Working.") }
        if !state.queuedPreview.isEmpty { note("Waiting: \(state.queuedPreview)") }
        for watch in state.watches { note("\(watch.isWork ? "Running" : "Watching"): \(watch.label). \(watch.detail())") }
    }

    private func show(_ message: HostMessage) {
        switch message {
        case .state(let next): state = next
        case .turnStarted: note("Working…")
        case .turnProgress(.acting(let status)): note(status)
        case .turnEnded(let result): show(result)
        case .notice(let notice):
            print("[\(notice.title)] \(notice.text)")
            // Nothing is played here, so as far as the core is concerned it has been heard.
            heard(notice.speech)
        case .speak(let lines): heard(lines)
        case .contextAdded(let text): note("Added to the running task: \(text)")
        case .flash(let flash): note(flash.text)
        case .speechAudio(let id, let audio): save(audio, id: id)
        case .stopSpeaking(let id): connection.send(.speechEnded(through: id, heard: 0))
        default: break
        }
        fflush(stdout)
    }

    private func show(_ result: TurnOutcome) {
        var succeeded = true
        switch result {
        case .answered(let answer):
            print(answer.printText.isEmpty ? answer.speakText : answer.printText)
            if let speech = answer.speech, audioFolder != nil {
                expected = speech.last?.id
                return
            }
            heard(answer.speech)
        case .instant(let status): print(status)
        case .ignored: note("Ignored.")
        case .cancelled(let reason):
            note("Stopped (\(reason.rawValue)).")
            succeeded = false
        case .failed(let reason):
            note("Failed: \(reason)")
            succeeded = false
        }
        finish(succeeded)
    }

    private func finish(_ succeeded: Bool) {
        let waiting = outcome
        outcome = nil
        waiting?(succeeded)
    }

    /// The last sentence of an answer whose speech is being saved.
    private var expected: Int?

    private func heard(_ lines: [SpokenLine]?) {
        if let last = lines?.last { connection.send(.speechEnded(through: last.id, heard: Double(last.id))) }
    }

    private func save(_ audio: SpeechAudio, id: Int) {
        guard let audioFolder else { return }
        switch audio {
        case .clip(let wav, let rate):
            let file = audioFolder.appendingPathComponent("\(id).wav")
            do {
                try wav.write(to: file)
                note("Saved \(file.path) (\(wav.count) bytes, played at \(rate)×)")
            } catch {
                note("Could not save \(file.path): \(error.localizedDescription)")
            }
        case .deviceVoice: note("Sentence \(id) uses the client's own voice.")
        case .failed(let reason): note("No speech for sentence \(id): \(reason)")
        }
        connection.send(.speechEnded(through: id, heard: Double(id)))
        if id == expected {
            expected = nil
            finish(true)
        }
    }

    /// One saved pairing per address.
    private struct Pairings {
        let vault: FileLinkVault

        private func name(_ address: LinkAddress) -> String {
            String(address.text.map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" ? $0 : "_" })
        }

        func core(at address: LinkAddress) throws -> PairedCore? {
            try vault.read(name(address)).map { try JSONDecoder().decode(PairedCore.self, from: $0) }
        }

        func save(_ core: PairedCore) throws {
            try vault.write(JSONEncoder().encode(core), name(core.address))
        }
    }
}

/// Everything but answers goes to stderr, so answers can be piped.
private func note(_ text: String) {
    fputs("  \(text)\n", stderr)
}
