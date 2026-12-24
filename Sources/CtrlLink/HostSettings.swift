import CtrlCore
import Foundation

/// The settings the core owns and stores. Everything else in `CtrlConfig` belongs to the client.
public struct HostSettings: Codable, Equatable, Sendable {
    public var apiProtocol: APIProtocol
    public var serverBaseURL: URL
    public var modelID: String
    public var thinkingMode: ThinkingMode
    public var thinkingParameterStyle: ThinkingParameterStyle
    public var coordinateSpace: CoordinateSpace
    public var pointerTolerance: PointerTolerance
    public var excludedBundleIDs: [String]
    public var actionTimeoutSeconds: TimeInterval
    public var visionTimeoutSeconds: TimeInterval
    public var maxScreenshotEdge: Int
    public var jpegQuality: Double
    public var ttsEnabled: Bool
    public var ttsBackend: TTSBackendChoice
    public var ttsParadeeVoice: String
    public var ttsRate: Double
    public var ttsServerURL: URL?
    public var ttsServerModel: String
    public var ttsServerVoice: String
}

public extension CtrlConfig {
    /// The core's share of these settings.
    var host: HostSettings {
        get {
            HostSettings(
                apiProtocol: apiProtocol,
                serverBaseURL: serverBaseURL,
                modelID: modelID,
                thinkingMode: thinkingMode,
                thinkingParameterStyle: thinkingParameterStyle,
                coordinateSpace: coordinateSpace,
                pointerTolerance: pointerTolerance,
                excludedBundleIDs: excludedBundleIDs,
                actionTimeoutSeconds: actionTimeoutSeconds,
                visionTimeoutSeconds: visionTimeoutSeconds,
                maxScreenshotEdge: maxScreenshotEdge,
                jpegQuality: jpegQuality,
                ttsEnabled: ttsEnabled,
                ttsBackend: ttsBackend,
                ttsParadeeVoice: ttsParadeeVoice,
                ttsRate: ttsRate,
                ttsServerURL: ttsServerURL,
                ttsServerModel: ttsServerModel,
                ttsServerVoice: ttsServerVoice
            )
        }
        set {
            apiProtocol = newValue.apiProtocol
            serverBaseURL = newValue.serverBaseURL
            modelID = newValue.modelID
            thinkingMode = newValue.thinkingMode
            thinkingParameterStyle = newValue.thinkingParameterStyle
            coordinateSpace = newValue.coordinateSpace
            pointerTolerance = newValue.pointerTolerance
            excludedBundleIDs = newValue.excludedBundleIDs
            actionTimeoutSeconds = newValue.actionTimeoutSeconds
            visionTimeoutSeconds = newValue.visionTimeoutSeconds
            maxScreenshotEdge = newValue.maxScreenshotEdge
            jpegQuality = newValue.jpegQuality
            ttsEnabled = newValue.ttsEnabled
            ttsBackend = newValue.ttsBackend
            ttsParadeeVoice = newValue.ttsParadeeVoice
            ttsRate = newValue.ttsRate
            ttsServerURL = newValue.ttsServerURL
            ttsServerModel = newValue.ttsServerModel
            ttsServerVoice = newValue.ttsServerVoice
        }
    }
}
