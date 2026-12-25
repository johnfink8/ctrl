import AppKit
import CtrlAgent
import CtrlCore
import CtrlInference
import CtrlLink
import CtrlSystem
import Foundation

/// The keyboard and mouse of the machine being controlled.
public protocol UserPresence: AnyObject, Sendable {
    /// How long ago the user last typed, clicked, dragged or scrolled.
    var idleSeconds: Double { get }
}

/// What the core needs from the machine it runs on.
public struct HostServices {
    public var openStore: () throws -> CtrlStore
    public var skillStore: SkillStore
    public var builtInSkills: URL?
    public var replyLog: ReplyLogWriter
    public var secretStore: any SecretStore
    public var inventory: SystemInventory
    public var engines: [TTSBackendChoice: any SpeechEngine]
    public var presence: any UserPresence
    public var systemPrompt: () throws -> String
    public var makeModel: (HostSettings, _ apiKey: String?) -> any InferenceClient & InferenceBackend
    public var makeDesktop: (_ onSessionControl: @escaping @Sendable (SessionControlAction, String?) -> Void) -> any DesktopEnvironment
    public var frontmostApp: () -> FrontmostAppInfo?
    public var permissions: () -> (accessibility: Bool, screenRecording: Bool)
    public var askForScreenRecording: () -> Void
    public var openFile: (URL) -> Void
    public var saveSettings: (HostSettings) throws -> Void
    public var now: () -> Date
    /// How often a waiting watch follow-up checks whether ctrl is free.
    public var followUpPollSeconds: Double
    public var idleCompactionSeconds: Double
    /// How long a tool may take before it carries on in the background.
    public var toolWaitSeconds: Double

    public init(
        openStore: @escaping () throws -> CtrlStore,
        skillStore: SkillStore,
        builtInSkills: URL?,
        replyLog: ReplyLogWriter,
        secretStore: any SecretStore,
        inventory: SystemInventory,
        engines: [TTSBackendChoice: any SpeechEngine],
        presence: any UserPresence,
        systemPrompt: @escaping () throws -> String,
        makeModel: @escaping (HostSettings, String?) -> any InferenceClient & InferenceBackend,
        makeDesktop: @escaping (@escaping @Sendable (SessionControlAction, String?) -> Void) -> any DesktopEnvironment,
        frontmostApp: @escaping () -> FrontmostAppInfo?,
        permissions: @escaping () -> (accessibility: Bool, screenRecording: Bool),
        askForScreenRecording: @escaping () -> Void,
        openFile: @escaping (URL) -> Void,
        saveSettings: @escaping (HostSettings) throws -> Void,
        now: @escaping () -> Date = { Date() },
        followUpPollSeconds: Double = 0.5,
        idleCompactionSeconds: Double = 180,
        toolWaitSeconds: Double = 1
    ) {
        self.openStore = openStore
        self.skillStore = skillStore
        self.builtInSkills = builtInSkills
        self.replyLog = replyLog
        self.secretStore = secretStore
        self.inventory = inventory
        self.engines = engines
        self.presence = presence
        self.systemPrompt = systemPrompt
        self.makeModel = makeModel
        self.makeDesktop = makeDesktop
        self.frontmostApp = frontmostApp
        self.permissions = permissions
        self.askForScreenRecording = askForScreenRecording
        self.openFile = openFile
        self.saveSettings = saveSettings
        self.now = now
        self.followUpPollSeconds = followUpPollSeconds
        self.idleCompactionSeconds = idleCompactionSeconds
        self.toolWaitSeconds = toolWaitSeconds
    }

    /// The real thing: this Mac's apps, files and user.
    public static func live(
        presence: any UserPresence,
        secretStore: any SecretStore,
        engines: [TTSBackendChoice: any SpeechEngine],
        saveSettings: @escaping (HostSettings) throws -> Void
    ) -> HostServices {
        HostServices(
            openStore: { try CtrlStore() },
            skillStore: SkillStore(),
            builtInSkills: PromptLoader.skillsDirectory(),
            replyLog: ReplyLogWriter(),
            secretStore: secretStore,
            inventory: SystemInventory.capture(),
            engines: engines,
            presence: presence,
            systemPrompt: { try PromptLoader.load("system.md") },
            makeModel: { config, apiKey in
                switch config.apiProtocol {
                case .openAICompatible:
                    return OpenAIClient(
                        baseURL: config.serverBaseURL,
                        apiKey: apiKey,
                        thinkingParameterStyle: config.thinkingParameterStyle
                    )
                case .anthropic:
                    return AnthropicClient(baseURL: config.serverBaseURL, apiKey: apiKey)
                }
            },
            makeDesktop: { LiveDesktopEnvironment(dryRun: false, onSessionControl: $0) },
            frontmostApp: {
                Apps.frontmost.map {
                    FrontmostAppInfo(name: $0.localizedName, bundleID: $0.bundleIdentifier, pid: $0.processIdentifier)
                }
            },
            permissions: { (AXPermission.trusted, ScreenCapturer.hasPermission) },
            askForScreenRecording: { _ = ScreenCapturer.requestPermission() },
            openFile: { NSWorkspace.shared.open($0) },
            saveSettings: saveSettings
        )
    }
}
