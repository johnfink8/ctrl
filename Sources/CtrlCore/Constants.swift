import Foundation

public enum Ctrl {
    /// Event tag placed in `kCGEventSourceUserData` on every synthetic CGEvent `ctrl` posts,
    /// so `UserInputTap` ignores our own input and never mistakes it for user takeover.
    public static let eventTag: Int64 = 0x05C7_D1C7
    public static let defaultServerURL = URL(string: "http://192.168.1.31:8080/v1")!
    public static let defaultModelID = "qwen4-35b-a3b"
}

public enum MouseButton: String, Codable, Equatable, Sendable {
    case left
    case right
    case middle
}

public enum CoordinateSpace: String, Codable, Equatable, Sendable {
    /// Normalized 0..1000 coordinates over the attached image (verified optimal for qwen4-35b-a3b).
    case norm1000
    /// Raw screenshot pixels.
    case pixels
}

public enum ThinkingMode: String, Codable, Equatable, Sendable {
    case off
    case escalate
    case on
}

/// Configurable Push-to-Talk trigger. Defaults to bare `Control` (`⌃`, our namesake),
/// with chord-safe modifier detection so normal shortcuts like `Ctrl+C` never misfire.
public enum PushToTalkTrigger: Codable, Equatable, Sendable {
    /// Hold either Control key alone (`⌃`).
    case controlKey
    /// Hold Left Control alone.
    case leftControl
    /// Hold Right Control alone.
    case rightControl
    /// Hold Right Option alone.
    case rightOption
    /// Hold Function/Globe key alone.
    case fnKey
    /// Custom modifier + key combo (e.g. `"option+space"`).
    case customCombo(String)
}

public struct CtrlConfig: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var serverBaseURL: URL
    public var modelID: String
    public var thinkingMode: ThinkingMode
    public var coordinateSpace: CoordinateSpace
    public var pushToTalkTrigger: PushToTalkTrigger
    /// Hold duration (ms) before bare modifier PTT engages, preventing misfires on `Ctrl+C` etc.
    public var modifierHoldThresholdMs: Int
    public var liveVADEnabled: Bool
    public var actionTimeoutSeconds: TimeInterval
    public var visionTimeoutSeconds: TimeInterval
    public var sttTimeoutSeconds: TimeInterval
    public var maxScreenshotEdge: Int
    public var jpegQuality: Double

    public init(
        schemaVersion: Int = CtrlConfig.currentSchemaVersion,
        serverBaseURL: URL = Ctrl.defaultServerURL,
        modelID: String = Ctrl.defaultModelID,
        thinkingMode: ThinkingMode = .off,
        coordinateSpace: CoordinateSpace = .norm1000,
        pushToTalkTrigger: PushToTalkTrigger = .controlKey,
        modifierHoldThresholdMs: Int = 180,
        liveVADEnabled: Bool = false,
        actionTimeoutSeconds: TimeInterval = 15,
        visionTimeoutSeconds: TimeInterval = 60,
        sttTimeoutSeconds: TimeInterval = 15,
        maxScreenshotEdge: Int = 1280,
        jpegQuality: Double = 0.78
    ) {
        self.schemaVersion = schemaVersion
        self.serverBaseURL = serverBaseURL
        self.modelID = modelID
        self.thinkingMode = thinkingMode
        self.coordinateSpace = coordinateSpace
        self.pushToTalkTrigger = pushToTalkTrigger
        self.modifierHoldThresholdMs = modifierHoldThresholdMs
        self.liveVADEnabled = liveVADEnabled
        self.actionTimeoutSeconds = actionTimeoutSeconds
        self.visionTimeoutSeconds = visionTimeoutSeconds
        self.sttTimeoutSeconds = sttTimeoutSeconds
        self.maxScreenshotEdge = maxScreenshotEdge
        self.jpegQuality = jpegQuality
    }

    enum CodingKeys: String, CodingKey {
        case schemaVersion, serverBaseURL, modelID, thinkingMode, coordinateSpace
        case pushToTalkTrigger, modifierHoldThresholdMs, liveVADEnabled
        case actionTimeoutSeconds, visionTimeoutSeconds, sttTimeoutSeconds
        case maxScreenshotEdge, jpegQuality
    }

    /// Forward/backward-compatible decoding: adding new fields in future versions preserves
    /// all previously saved user settings instead of resetting them to defaults.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = CtrlConfig()
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? d.schemaVersion
        self.serverBaseURL = try c.decodeIfPresent(URL.self, forKey: .serverBaseURL) ?? d.serverBaseURL
        self.modelID = try c.decodeIfPresent(String.self, forKey: .modelID) ?? d.modelID
        self.thinkingMode = try c.decodeIfPresent(ThinkingMode.self, forKey: .thinkingMode) ?? d.thinkingMode
        self.coordinateSpace = try c.decodeIfPresent(CoordinateSpace.self, forKey: .coordinateSpace) ?? d.coordinateSpace
        self.pushToTalkTrigger = try c.decodeIfPresent(PushToTalkTrigger.self, forKey: .pushToTalkTrigger) ?? d.pushToTalkTrigger
        self.modifierHoldThresholdMs = try c.decodeIfPresent(Int.self, forKey: .modifierHoldThresholdMs) ?? d.modifierHoldThresholdMs
        self.liveVADEnabled = try c.decodeIfPresent(Bool.self, forKey: .liveVADEnabled) ?? d.liveVADEnabled
        self.actionTimeoutSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .actionTimeoutSeconds) ?? d.actionTimeoutSeconds
        self.visionTimeoutSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .visionTimeoutSeconds) ?? d.visionTimeoutSeconds
        self.sttTimeoutSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .sttTimeoutSeconds) ?? d.sttTimeoutSeconds
        self.maxScreenshotEdge = try c.decodeIfPresent(Int.self, forKey: .maxScreenshotEdge) ?? d.maxScreenshotEdge
        self.jpegQuality = try c.decodeIfPresent(Double.self, forKey: .jpegQuality) ?? d.jpegQuality
    }
}

/// One element listed in an AX table snapshot. Pure value type decoupled from macOS AXUIElement.
public struct AXElementInfo: Codable, Equatable, Sendable {
    public var role: String
    public var title: String?
    public var label: String?
    public var placeholder: String?
    public var id: String?
    public var value: String?
    public var x: Int
    public var y: Int
    public var w: Int
    public var h: Int
    /// 1-based element handle `#N` in the numbered table.
    public var n: Int?
    /// `false` when disabled; omitted (`nil`) when enabled to save prompt tokens.
    public var enabled: Bool?
    /// AX help text (tooltip).
    public var help: String?
    /// Nearest named non-window ancestor when this element has no name of its own.
    public var ancestor: String?
    /// Title and static text of the sheet/dialog/alert containing this element.
    public var dialog: String?
    /// Open transient container (`menu`, `popover`, `sheet`, `dialog`), listed first.
    public var layer: String?

    public init(
        role: String,
        title: String? = nil,
        label: String? = nil,
        placeholder: String? = nil,
        id: String? = nil,
        value: String? = nil,
        x: Int,
        y: Int,
        w: Int,
        h: Int,
        n: Int? = nil,
        enabled: Bool? = nil,
        help: String? = nil,
        ancestor: String? = nil,
        dialog: String? = nil,
        layer: String? = nil
    ) {
        self.role = role
        self.title = title
        self.label = label
        self.placeholder = placeholder
        self.id = id
        self.value = value
        self.x = x
        self.y = y
        self.w = w
        self.h = h
        self.n = n
        self.enabled = enabled
        self.help = help
        self.ancestor = ancestor
        self.dialog = dialog
        self.layer = layer
    }

    /// Best human-readable display name for this element.
    public var displayName: String {
        [title, label, placeholder, help, value, ancestor, id]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
    }
}
