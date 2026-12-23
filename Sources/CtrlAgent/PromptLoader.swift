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

/// Loads editable `.md` prompt files strictly from trusted locations:
/// 1. Explicit caller-provided `promptsDirectory` (tests / evals only)
/// 2. Signed app bundle (`Bundle.main.resourceURL/prompts/`)
/// 3. Ancestor `prompts/` directory of the resolved executable binary path.
///
/// SECURITY: NEVER searches `FileManager.default.currentDirectoryPath`, so running `ctrl` inside
/// an untrusted working directory containing `prompts/system.md` cannot hijack the system prompt.
public enum PromptLoader {
    public static func load(_ filename: String, promptsDirectory: URL? = nil, executableURL: URL? = nil) throws -> String {
        var candidates: [URL] = []
        if let dir = promptsDirectory {
            candidates.append(dir.appendingPathComponent(filename))
        }
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("prompts").appendingPathComponent(filename))
        }

        // Resolve the real binary location (never cwd!)
        let execURL = (executableURL ?? Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments.first ?? ""))
            .resolvingSymlinksInPath()
        var probe = execURL.deletingLastPathComponent()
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

    /// Resolves the trusted bundled `skills/` directory (never searches CWD).
    /// Used on startup to seed built-in workflow skills like `learn-app.md` into `~/.ctrl/skills/`.
    public static func skillsDirectory(explicit: URL? = nil, executableURL: URL? = nil) -> URL? {
        var candidates: [URL] = []
        if let dir = explicit {
            candidates.append(dir)
        }
        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("skills", isDirectory: true))
        }
        let execURL = (executableURL ?? Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments.first ?? ""))
            .resolvingSymlinksInPath()
        var probe = execURL.deletingLastPathComponent()
        for _ in 0..<6 {
            candidates.append(probe.appendingPathComponent("skills", isDirectory: true))
            candidates.append(probe.appendingPathComponent("Resources/skills", isDirectory: true))
            let parent = probe.deletingLastPathComponent()
            if parent.path == probe.path { break }
            probe = parent
        }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        for url in candidates {
            let std = url.standardizedFileURL
            if fm.fileExists(atPath: std.path, isDirectory: &isDir), isDir.boolValue {
                return std
            }
        }
        return nil
    }
}
