import CtrlCore
import Foundation

/// Everything the client tells the core.
public enum ClientMessage: Codable, Equatable, Sendable {
    /// Something the user said or typed. They began `startedAgo` seconds before this was sent.
    case submit(text: String, source: TurnInputSource, startedAgo: Double = 0)
    /// Stops the running task and forgets everything waiting behind it.
    case stopTask
    /// Stops the running task and the requests waiting behind it, but keeps watch follow-ups for later.
    case haltTask(reason: String)
    /// The user started or stopped talking. The core starts nothing of its own while they are talking.
    case capturingVoice(Bool)
    /// The user finished without a new request, so anything waiting can go ahead.
    case resumeQueue
    /// Nothing up to `through` is left to play. `heard` is the last sentence that played to its end.
    case speechEnded(through: Int, heard: Int)
    case testVoice
    case changeSettings(HostSettings)
    case refreshPermissions
    case askForScreenRecording
    case edit(MemoryEdit)
    case open(HostFile)
    /// Answered by `HostMessage.reply` with the same `id`.
    case request(id: UUID, HostRequest)
}

extension ClientMessage {
    /// The user counts on these, so losing one with the connection has to be noticed. A `request` notices by itself.
    var mustArrive: Bool {
        switch self {
        case .submit, .stopTask, .haltTask: true
        default: false
        }
    }
}

/// Requests whose outcome the client waits for.
public enum HostRequest: Codable, Equatable, Sendable {
    /// Saves a key for the server it is used with, or clears it when `value` is nil. Replies `done`.
    case setKey(HostKey, value: String?)
    /// Uses this server, model and, if given, key. Replies `done`.
    case connect(url: URL, modelID: String, newKey: String?)
    /// Replies `done` once the new thread is ready or has failed.
    case newThread
    /// Esc Esc. Stops everything the core is doing on its own. Replies with how many watches it cancelled.
    case killSwitch
    /// Replies with how many watches it cancelled.
    case cancelAllWatches
    /// Replies with how many watches it cancelled, which is none if that one had already ended.
    case cancelWatch(id: String)
}

public enum HostReply: Codable, Equatable, Sendable {
    case done(Bool)
    case count(Int)
}

/// The API keys the core uses. They can be set from the client but are never sent back.
public enum HostKey: String, Codable, Equatable, Sendable {
    case inference
    case speech
}

/// Changes to what the core remembers, each answered by `HostMessage.memory` updates.
public enum MemoryEdit: Codable, Equatable, Sendable {
    case reload
    case reloadSkills
    case reloadTraces
    case searchHistory(String)
    case saveProfile(String)
    case addHotword(String, pinned: Bool)
    case pinHotword(String, pinned: Bool)
    case deleteHotword(String)
    case approveSkill(String)
    case rejectSkill(String)
    case deleteSkill(String)
    case retryRuleMigration
    case deleteRule(Int64)
}

/// Files the core opens on its own screen.
public enum HostFile: Codable, Equatable, Sendable {
    case skillsFolder
    case skill(name: String, pending: Bool)
    case repliesLog
}
