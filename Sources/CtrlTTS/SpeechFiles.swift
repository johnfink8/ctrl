import Foundation

public struct SpeechFilesMissing: LocalizedError {
    public let missing: [String]
    public let searched: [String]

    public var errorDescription: String? {
        "Voice files missing (\(missing.joined(separator: ", "))). Looked in: \(searched.joined(separator: ", "))"
    }
}

/// The voice models and dictionaries that ship with ctrl in `speech/`.
public struct SpeechFiles: Sendable {
    public let directory: URL

    /// FluidAudio downloads any model file it cannot find, so every file is checked before it is asked to load them.
    static let required: [String] = {
        let models = [("int8", "ParadeeText"), ("int8", "ParadeeAcoustic"), ("g2p", "ParadeeG2P")].flatMap { folder, name in
            ["coremldata.bin", "model.mil", "weights/weight.bin"].map {
                "paradee-8m-coreml/v1.3/\(folder)/\(name).mlmodelc/\($0)"
            }
        }
        return models + [
            "paradee-8m-coreml/v1.3/int8/vocab.json",
            "paradee-8m-coreml/v1.3/g2p/paradee_g2p.json",
            "misaki/us_gold.json",
            "misaki/us_silver.json",
        ]
    }()

    var guesserModel: URL { directory.appendingPathComponent("paradee-8m-coreml/v1.3/g2p/ParadeeG2P.mlmodelc") }
    var guesserWords: URL { directory.appendingPathComponent("paradee-8m-coreml/v1.3/g2p/paradee_g2p.json") }
    var dictionaries: URL { directory.appendingPathComponent("misaki") }

    public init(directory: URL) throws {
        let missing = Self.missingFiles(in: directory)
        guard missing.isEmpty else {
            throw SpeechFilesMissing(missing: missing, searched: [directory.path])
        }
        self.directory = directory
    }

    /// Finds `speech/` in the app bundle, or beside an ancestor of the executable for development builds.
    /// The working directory is never searched, so ctrl cannot be made to load models from an untrusted folder.
    public static func bundled(executableURL: URL? = Bundle.main.executableURL) throws -> SpeechFiles {
        var candidates: [URL] = []
        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent("speech", isDirectory: true))
        }
        if let executable = executableURL?.resolvingSymlinksInPath() {
            var folder = executable.deletingLastPathComponent()
            for _ in 0..<6 {
                candidates.append(folder.appendingPathComponent("speech", isDirectory: true))
                folder = folder.deletingLastPathComponent()
            }
        }
        guard let found = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }) else {
            throw SpeechFilesMissing(missing: ["speech"], searched: candidates.map(\.path))
        }
        return try SpeechFiles(directory: found)
    }

    private static func missingFiles(in directory: URL) -> [String] {
        required.filter { !FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path) }
    }
}
