import Foundation

public enum PromptError: Error, CustomStringConvertible, Sendable {
    case notFound(name: String, searched: [String])
    case emptyFile(String)

    public var description: String {
        switch self {
        case .notFound(let name, let searched):
            return "Prompt file 'prompts/\(name)' not found. Searched: \(searched.joined(separator: ", "))"
        case .emptyFile(let path):
            return "Prompt file is empty: \(path)"
        }
    }
}

/// Loads editable `.md` prompt files from disk (`Bundle.main.resourceURL/prompts`, explicit directory,
/// or repo `prompts/`). Fails loudly if missing — prompts are never embedded as multi-line Swift strings.
public enum PromptLoader {
    public static func load(_ filename: String, promptsDirectory: URL? = nil) throws -> String {
        var candidates: [URL] = []
        if let dir = promptsDirectory {
            candidates.append(dir.appendingPathComponent(filename))
        }
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("prompts").appendingPathComponent(filename))
        }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        candidates.append(cwd.appendingPathComponent("prompts").appendingPathComponent(filename))

        // Walk up from executable path (handles `.build/arm64-apple-macosx/debug/ctrl` or `Ctrl.app/Contents/MacOS/CtrlApp`).
        var probe = URL(fileURLWithPath: CommandLine.arguments.first ?? "").deletingLastPathComponent()
        for _ in 0..<6 {
            candidates.append(probe.appendingPathComponent("prompts").appendingPathComponent(filename))
            candidates.append(probe.appendingPathComponent("Resources/prompts").appendingPathComponent(filename))
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }

        let fm = FileManager.default
        var searched: [String] = []
        var seen = Set<String>()
        for url in candidates {
            let std = url.standardizedFileURL.path
            guard seen.insert(std).inserted else { continue }
            searched.append(std)
            if fm.fileExists(atPath: std) {
                let text = try String(contentsOfFile: std, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { throw PromptError.emptyFile(std) }
                return text
            }
        }
        throw PromptError.notFound(name: filename, searched: searched)
    }
}
