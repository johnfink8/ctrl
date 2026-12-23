import Foundation

public enum SkillCategory: String, Codable, CaseIterable, Sendable {
    case app
    case preference
    case workflow
}

public struct SkillMetadata: Codable, Equatable, Sendable {
    public var name: String
    public var description: String
    public var category: SkillCategory
    public var bundleIDs: [String]
    public var updatedAt: String?
    public var filePath: String

    public init(
        name: String,
        description: String,
        category: SkillCategory,
        bundleIDs: [String] = [],
        updatedAt: String? = nil,
        filePath: String = ""
    ) {
        self.name = name
        self.description = description
        self.category = category
        self.bundleIDs = bundleIDs
        self.updatedAt = updatedAt
        self.filePath = filePath
    }
}

public struct SkillDocument: Codable, Equatable, Sendable {
    public var metadata: SkillMetadata
    public var body: String

    public init(metadata: SkillMetadata, body: String) {
        self.metadata = metadata
        self.body = body
    }
}

public struct SkillScanResult: Equatable, Sendable {
    public var skills: [SkillMetadata]
    public var diagnostics: [String]

    public init(skills: [SkillMetadata], diagnostics: [String] = []) {
        self.skills = skills
        self.diagnostics = diagnostics
    }
}

public enum SkillError: Error, CustomStringConvertible, Equatable, Sendable {
    case invalidName(String)
    case invalidDescription(String)
    case emptyBody
    case bodyTooLong(length: Int, max: Int)
    case notFound(String)
    case malformedFrontmatter(path: String, reason: String)
    case excludedApp(String)
    case ioFailed(String)

    public var description: String {
        switch self {
        case .invalidName(let detail):
            return "Invalid skill name: \(detail)"
        case .invalidDescription(let detail):
            return "Invalid skill description: \(detail)"
        case .emptyBody:
            return "Skill content cannot be empty."
        case .bodyTooLong(let length, let max):
            return "Skill content is too long (\(length) chars; max \(max)). Consolidate and trim before saving."
        case .notFound(let name):
            return "Skill '\(name)' not found."
        case .malformedFrontmatter(let path, let reason):
            return "Malformed skill '\(path)': \(reason)"
        case .excludedApp(let bid):
            return "Refused skill targeting Excluded App '\(bid)'."
        case .ioFailed(let detail):
            return "Skill filesystem error: \(detail)"
        }
    }
}

/// Filesystem-backed markdown skill store (`~/.ctrl/skills/`).
///
/// Design invariants:
/// - Human-editable `.md` files with simple YAML frontmatter (`name`, `description`, `category`, optional `bundle_ids`, `updated`).
/// - Zone 1 loads ONLY the lightweight index (`name`, `category`, `bundle_ids`, 1-line `description`); full bodies are fetched on demand.
/// - Every overwrite or delete snapshots the previous file into `.history/` before mutating (keeping the latest 10 backups per skill).
/// - Malformed `.md` files are NEVER silently ignored — `listIndex()` surfaces them in `diagnostics`.
public final class SkillStore: Sendable {
    public static let maxNameLength = 64
    public static let maxDescriptionLength = 160
    public static let maxBodyLength = 3_200
    public static let maxBackupsPerSkill = 10

    public static var defaultRootDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ctrl/skills", isDirectory: true)
    }

    public let rootDirectory: URL

    public init(rootDirectory: URL = SkillStore.defaultRootDirectory) {
        self.rootDirectory = rootDirectory.standardizedFileURL
    }

    // MARK: - Validation & Sanitization

    /// Validates a lowercase skill slug (`[a-z0-9][a-z0-9-]{0,63}`, no path separators or traversal).
    public static func validateSlug(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= maxNameLength else {
            throw SkillError.invalidName("'\(trimmed)' must be 1..\(maxNameLength) characters (lowercase letters, digits, hyphens).")
        }
        guard let first = trimmed.unicodeScalars.first,
              (first >= "a" && first <= "z") || (first >= "0" && first <= "9") else {
            throw SkillError.invalidName("'\(trimmed)' must start with a lowercase letter or digit.")
        }
        for scalar in trimmed.unicodeScalars {
            let ok = (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9") || scalar == "-"
            if !ok {
                throw SkillError.invalidName("'\(trimmed)' contains invalid character '\(scalar)'; use only a-z, 0-9, and '-'.")
            }
        }
        if trimmed.contains("--") || trimmed.hasSuffix("-") {
            throw SkillError.invalidName("'\(trimmed)' cannot end with '-' or contain '--'.")
        }
        return trimmed
    }

    /// Converts an arbitrary string (such as a bundle ID or app name) into a valid skill slug.
    public static func slugify(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var out = ""
        var lastWasDash = false
        for scalar in lower.unicodeScalars {
            if (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9") {
                out.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !out.isEmpty && !lastWasDash {
                out.append("-")
                lastWasDash = true
            }
            if out.count >= maxNameLength { break }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return out.isEmpty ? "skill" : out
    }

    /// Sanitizes a single-line description for safe inclusion in frozen Zone 1 `<skills_index>`.
    public static func validateDescription(_ raw: String) throws -> String {
        let cleaned = sanitizeSingleLine(raw)
        guard !cleaned.isEmpty else {
            throw SkillError.invalidDescription("description cannot be empty.")
        }
        guard cleaned.count <= maxDescriptionLength else {
            throw SkillError.invalidDescription("description is \(cleaned.count) chars (max \(maxDescriptionLength)). Keep it to one concise line.")
        }
        return cleaned
    }

    private static func sanitizeSingleLine(_ raw: String) -> String {
        let mapped = raw.unicodeScalars.map { s -> UnicodeScalar in
            if s == "\u{000A}" || s == "\u{000D}" || s == "\u{0085}" || s == "\u{2028}" || s == "\u{2029}" {
                return " "
            }
            if s == "<" { return "(" }
            if s == ">" { return ")" }
            return s
        }
        return String(String.UnicodeScalarView(mapped))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .drop(while: { $0 == "#" || $0 == "-" || $0 == "*" || $0 == " " })
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func normalizeBundleIDs(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for item in raw {
            let cleaned = sanitizeSingleLine(item)
            guard !cleaned.isEmpty else { continue }
            if seen.insert(cleaned.lowercased()).inserted {
                out.append(cleaned)
            }
        }
        return out.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    // MARK: - Discovery & Reading

    /// Scans `~/.ctrl/skills/` (top-level `.md` plus category subfolders `apps/`, `preferences/`, `workflows/`,
    /// skipping hidden directories like `.history/`). Returns deterministically sorted metadata + any parse diagnostics.
    public func listIndex() -> SkillScanResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: rootDirectory.path) else {
            return SkillScanResult(skills: [], diagnostics: [])
        }
        let files = discoverMarkdownFiles()
        var byName: [String: SkillMetadata] = [:]
        var diagnostics: [String] = []

        for url in files {
            do {
                let doc = try parseFile(at: url)
                let key = doc.metadata.name
                if let existing = byName[key] {
                    diagnostics.append("Duplicate skill name '\(key)' at \(url.path) (keeping \(existing.filePath)).")
                    continue
                }
                byName[key] = doc.metadata
            } catch {
                diagnostics.append("\(error)")
            }
        }

        let sorted = byName.values.sorted { $0.name < $1.name }
        return SkillScanResult(skills: sorted, diagnostics: diagnostics)
    }

    /// Reads the full parsed skill document for `name`.
    public func readSkill(name rawName: String) throws -> SkillDocument {
        let slug = try Self.validateSlug(rawName)
        let scan = listIndex()
        guard let meta = scan.skills.first(where: { $0.name == slug }) else {
            throw SkillError.notFound(slug)
        }
        return try parseFile(at: URL(fileURLWithPath: meta.filePath))
    }

    /// Returns indexed skills whose `bundleIDs` match the given macOS bundle identifier.
    public static func matchingSkills(forBundleID bundleID: String?, in index: [SkillMetadata]) -> [SkillMetadata] {
        guard let bid = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !bid.isEmpty else {
            return []
        }
        let lower = bid.lowercased()
        return index.filter { meta in
            meta.bundleIDs.contains { $0.lowercased() == lower }
        }
    }

    /// Formats the compact Zone 1 skills index (names, categories/bundle_ids, 1-line descriptions ONLY).
    public static func formatZone1Index(_ skills: [SkillMetadata]) -> String {
        guard !skills.isEmpty else { return "" }
        let lines = skills.map { meta -> String in
            let tag: String
            if !meta.bundleIDs.isEmpty {
                tag = "\(meta.category.rawValue): \(meta.bundleIDs.joined(separator: ", "))"
            } else {
                tag = meta.category.rawValue
            }
            return "- `\(meta.name)` [\(tag)] — \(meta.description)"
        }
        return """
        ## Available Skills (Read on Demand)
        Call `skill(action="read", name="...")` when a skill matches the active app, preference domain, or workflow. Never guess a skill's contents without reading it.
        <skills_index>
        \(lines.joined(separator: "\n"))
        </skills_index>
        """
    }

    // MARK: - Writing, Backups, Deleting

    /// Creates or atomically updates a skill file on disk (backing up any existing version into `.history/`).
    @discardableResult
    public func writeSkill(
        name rawName: String,
        description rawDescription: String,
        category explicitCategory: SkillCategory? = nil,
        bundleIDs rawBundleIDs: [String] = [],
        body rawBody: String,
        excludedBundleIDs: [String] = []
    ) throws -> SkillDocument {
        let slug = try Self.validateSlug(rawName)
        let description = try Self.validateDescription(rawDescription)
        let bundleIDs = Self.normalizeBundleIDs(rawBundleIDs)
        for bid in bundleIDs {
            if SafetyGate.isExcluded(bundleID: bid, appName: nil, excludedBundleIDs: excludedBundleIDs) {
                throw SkillError.excludedApp(bid)
            }
        }

        let body = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { throw SkillError.emptyBody }
        guard body.count <= Self.maxBodyLength else {
            throw SkillError.bodyTooLong(length: body.count, max: Self.maxBodyLength)
        }

        let existingMeta = listIndex().skills.first(where: { $0.name == slug })
        let category: SkillCategory = explicitCategory
            ?? existingMeta?.category
            ?? (!bundleIDs.isEmpty ? .app : .preference)
        let targetURL: URL
        if let existingPath = existingMeta?.filePath, !existingPath.isEmpty {
            targetURL = URL(fileURLWithPath: existingPath)
        } else {
            targetURL = defaultFileURL(for: slug, category: category)
        }

        let fm = FileManager.default
        do {
            try fm.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: targetURL.path) {
                try backupExistingFile(at: targetURL, slug: slug)
            }
            let updated = Self.isoDateString(Date())
            let meta = SkillMetadata(
                name: slug,
                description: description,
                category: category,
                bundleIDs: bundleIDs,
                updatedAt: updated,
                filePath: targetURL.path
            )
            let serialized = Self.serialize(metadata: meta, body: body)
            try serialized.write(to: targetURL, atomically: true, encoding: .utf8)
            return SkillDocument(metadata: meta, body: body)
        } catch let err as SkillError {
            throw err
        } catch {
            throw SkillError.ioFailed("writing '\(targetURL.path)': \(error)")
        }
    }

    /// Merges durable reflection notes into a skill (creating it if absent, or appending non-duplicate
    /// notes under `## Learned Notes` without clobbering an existing hand-edited or learned playbook).
    @discardableResult
    public func mergeCompactionNotes(
        name rawName: String,
        description rawDescription: String,
        category explicitCategory: SkillCategory? = nil,
        bundleIDs rawBundleIDs: [String] = [],
        notes rawNotes: [String],
        excludedBundleIDs: [String] = []
    ) throws -> SkillDocument? {
        let slug = try Self.validateSlug(rawName)
        let cleanNotes = rawNotes
            .map(Self.sanitizeSingleLine)
            .filter { !$0.isEmpty }
        guard !cleanNotes.isEmpty else { return nil }

        let normalizedBundles = Self.normalizeBundleIDs(rawBundleIDs)
        for bid in normalizedBundles {
            if SafetyGate.isExcluded(bundleID: bid, appName: nil, excludedBundleIDs: excludedBundleIDs) {
                throw SkillError.excludedApp(bid)
            }
        }

        if let existing = try? readSkill(name: slug) {
            let existingLower = existing.body.lowercased()
            let fresh = cleanNotes.filter { !existingLower.contains($0.lowercased()) }
            guard !fresh.isEmpty else { return nil }

            let mergedBundles = Self.normalizeBundleIDs(existing.metadata.bundleIDs + normalizedBundles)
            let bullets = fresh.map { "- \($0)" }.joined(separator: "\n")
            let updatedBody: String
            if existing.body.contains("## Learned Notes") {
                updatedBody = existing.body + "\n" + bullets
            } else {
                updatedBody = existing.body + "\n\n## Learned Notes\n" + bullets
            }
            guard updatedBody.count <= Self.maxBodyLength else {
                throw SkillError.bodyTooLong(length: updatedBody.count, max: Self.maxBodyLength)
            }
            return try writeSkill(
                name: slug,
                description: existing.metadata.description,
                category: existing.metadata.category,
                bundleIDs: mergedBundles,
                body: updatedBody,
                excludedBundleIDs: excludedBundleIDs
            )
        } else {
            let desc = try Self.validateDescription(rawDescription)
            let bullets = cleanNotes.map { "- \($0)" }.joined(separator: "\n")
            let body = "## Learned Notes\n\(bullets)"
            return try writeSkill(
                name: slug,
                description: desc,
                category: explicitCategory ?? (!normalizedBundles.isEmpty ? .app : .preference),
                bundleIDs: normalizedBundles,
                body: body,
                excludedBundleIDs: excludedBundleIDs
            )
        }
    }

    /// Backs up and removes a skill file from disk.
    public func deleteSkill(name rawName: String) throws {
        let slug = try Self.validateSlug(rawName)
        let scan = listIndex()
        guard let meta = scan.skills.first(where: { $0.name == slug }) else {
            throw SkillError.notFound(slug)
        }
        let url = URL(fileURLWithPath: meta.filePath)
        do {
            try backupExistingFile(at: url, slug: slug)
            try FileManager.default.removeItem(at: url)
        } catch let err as SkillError {
            throw err
        } catch {
            throw SkillError.ioFailed("deleting '\(url.path)': \(error)")
        }
    }

    // MARK: - Seeding & Legacy SQLite Migration

    /// Seeds bundled default skills (such as `learn-app.md`) into `rootDirectory` ONLY when a skill
    /// with the same slug does not already exist, so user edits are never overwritten.
    @discardableResult
    public func seedBuiltInSkills(from directory: URL) throws -> [String] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return [] }
        let items = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .filter { $0.pathExtension.lowercased() == "md" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        let existingNames = Set(listIndex().skills.map(\.name))
        var seeded: [String] = []
        for src in items {
            let doc = try parseFile(at: src)
            guard !existingNames.contains(doc.metadata.name) else { continue }
            let dst = defaultFileURL(for: doc.metadata.name, category: doc.metadata.category)
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            let raw = try String(contentsOf: src, encoding: .utf8)
            try raw.write(to: dst, atomically: true, encoding: .utf8)
            seeded.append(doc.metadata.name)
        }
        return seeded
    }

    /// One-time clean migration from legacy SQLite `app_rules` rows into markdown skills under `rootDirectory`.
    /// Deletes each migrated row from SQLite ONLY AFTER its markdown skill file has been atomically written.
    @discardableResult
    public func migrateLegacyAppRules(from store: CtrlStore, excludedBundleIDs: [String] = []) throws -> Int {
        let rows = try store.listAppRules()
        guard !rows.isEmpty else { return 0 }

        var globalRules: [AppRuleRecord] = []
        var byBundle: [String: [AppRuleRecord]] = [:]
        for r in rows {
            if let bid = r.bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !bid.isEmpty {
                byBundle[bid, default: []].append(r)
            } else {
                globalRules.append(r)
            }
        }

        var migratedCount = 0

        if !globalRules.isEmpty {
            let notes = globalRules.map(\.ruleText)
            _ = try mergeCompactionNotes(
                name: "user-preferences",
                description: "Global user preferences and habits migrated from ctrl memory.",
                category: .preference,
                bundleIDs: [],
                notes: notes,
                excludedBundleIDs: excludedBundleIDs
            )
            for r in globalRules {
                try store.deleteAppRule(id: r.id)
                migratedCount += 1
            }
        }

        for (bid, group) in byBundle.sorted(by: { $0.key < $1.key }) {
            if SafetyGate.isExcluded(bundleID: bid, appName: nil, excludedBundleIDs: excludedBundleIDs) {
                continue
            }
            let slug = Self.slugForBundleID(bid)
            let notes = group.map(\.ruleText)
            _ = try mergeCompactionNotes(
                name: slug,
                description: "App-specific rules and mechanics for \(bid).",
                category: .app,
                bundleIDs: [bid],
                notes: notes,
                excludedBundleIDs: excludedBundleIDs
            )
            for r in group {
                try store.deleteAppRule(id: r.id)
                migratedCount += 1
            }
        }

        return migratedCount
    }

    public static func slugForBundleID(_ bundleID: String) -> String {
        let parts = bundleID.split(separator: ".").map(String.init)
        let candidate = parts.last ?? bundleID
        return slugify(candidate)
    }

    // MARK: - Parsing & Serialization

    public func parseFile(at url: URL) throws -> SkillDocument {
        let raw: String
        do {
            raw = try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw SkillError.ioFailed("reading '\(url.path)': \(error)")
        }
        return try Self.parse(markdown: raw, filePath: url.path)
    }

    public static func parse(markdown raw: String, filePath: String = "") throws -> SkillDocument {
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else {
            throw SkillError.malformedFrontmatter(path: filePath, reason: "missing opening '---' YAML frontmatter delimiter")
        }
        guard let closingIdx = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) else {
            throw SkillError.malformedFrontmatter(path: filePath, reason: "missing closing '---' YAML frontmatter delimiter")
        }

        let frontLines = Array(lines[1..<closingIdx])
        let body = lines[(closingIdx + 1)...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)

        var rawName: String?
        var rawDescription: String?
        var rawCategory: String?
        var rawUpdated: String?
        var bundleIDs: [String] = []
        var collectingBundleList = false

        for line in frontLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            if collectingBundleList {
                if trimmed.hasPrefix("- ") {
                    let item = unquoteYAML(String(trimmed.dropFirst(2)))
                    if !item.isEmpty { bundleIDs.append(item) }
                    continue
                } else {
                    collectingBundleList = false
                }
            }

            guard let colon = trimmed.firstIndex(of: ":") else {
                throw SkillError.malformedFrontmatter(path: filePath, reason: "unexpected frontmatter line '\(trimmed)'")
            }
            let key = trimmed[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = trimmed[trimmed.index(after: colon)...].trimmingCharacters(in: .whitespaces)

            switch key {
            case "name":
                rawName = unquoteYAML(val)
            case "description":
                rawDescription = unquoteYAML(val)
            case "category":
                rawCategory = unquoteYAML(val).lowercased()
            case "updated":
                rawUpdated = unquoteYAML(val)
            case "bundle_ids":
                if val.isEmpty {
                    collectingBundleList = true
                } else if val.hasPrefix("[") && val.hasSuffix("]") {
                    let inner = String(val.dropFirst().dropLast())
                    let items = inner.split(separator: ",").map { unquoteYAML(String($0)) }.filter { !$0.isEmpty }
                    bundleIDs.append(contentsOf: items)
                } else {
                    let single = unquoteYAML(val)
                    if !single.isEmpty { bundleIDs.append(single) }
                }
            default:
                break
            }
        }

        guard let nameVal = rawName else {
            throw SkillError.malformedFrontmatter(path: filePath, reason: "missing required 'name' field")
        }
        let slug: String
        do {
            slug = try validateSlug(nameVal)
        } catch {
            throw SkillError.malformedFrontmatter(path: filePath, reason: "\(error)")
        }

        guard let descVal = rawDescription else {
            throw SkillError.malformedFrontmatter(path: filePath, reason: "missing required 'description' field")
        }
        let description: String
        do {
            description = try validateDescription(descVal)
        } catch {
            throw SkillError.malformedFrontmatter(path: filePath, reason: "\(error)")
        }

        let normalizedBundles = normalizeBundleIDs(bundleIDs)
        let category: SkillCategory
        if let catStr = rawCategory, !catStr.isEmpty {
            guard let parsedCat = SkillCategory(rawValue: catStr) else {
                throw SkillError.malformedFrontmatter(path: filePath, reason: "unknown category '\(catStr)' (expected app, preference, or workflow)")
            }
            category = parsedCat
        } else {
            category = !normalizedBundles.isEmpty ? .app : .preference
        }

        guard !body.isEmpty else {
            throw SkillError.malformedFrontmatter(path: filePath, reason: "skill body is empty")
        }

        let meta = SkillMetadata(
            name: slug,
            description: description,
            category: category,
            bundleIDs: normalizedBundles,
            updatedAt: (rawUpdated?.isEmpty == false) ? rawUpdated : nil,
            filePath: filePath
        )
        return SkillDocument(metadata: meta, body: body)
    }

    public static func serialize(metadata: SkillMetadata, body: String) -> String {
        var lines: [String] = [
            "---",
            "name: \(metadata.name)",
            "description: \(quoteYAML(metadata.description))",
            "category: \(metadata.category.rawValue)",
        ]
        if !metadata.bundleIDs.isEmpty {
            lines.append("bundle_ids:")
            for bid in metadata.bundleIDs {
                lines.append("  - \(quoteYAML(bid))")
            }
        }
        if let updated = metadata.updatedAt, !updated.isEmpty {
            lines.append("updated: \(updated)")
        }
        lines.append("---")
        lines.append("")
        lines.append(body.trimmingCharacters(in: .whitespacesAndNewlines))
        lines.append("")
        return lines.joined(separator: "\n")
    }

    // MARK: - Filesystem Internals

    private func defaultFileURL(for slug: String, category: SkillCategory) -> URL {
        let subdir: String
        switch category {
        case .app: subdir = "apps"
        case .preference: subdir = "preferences"
        case .workflow: subdir = "workflows"
        }
        return rootDirectory
            .appendingPathComponent(subdir, isDirectory: true)
            .appendingPathComponent("\(slug).md")
    }

    private func discoverMarkdownFiles() -> [URL] {
        let fm = FileManager.default
        var found: [URL] = []

        func scanDir(_ dir: URL, depth: Int) {
            guard depth <= 2 else { return }
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { return }
            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = item.lastPathComponent
                if name.hasPrefix(".") { continue }
                let isDir = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                if isDir {
                    scanDir(item, depth: depth + 1)
                } else if item.pathExtension.lowercased() == "md" {
                    found.append(item)
                }
            }
        }

        scanDir(rootDirectory, depth: 0)
        return found
    }

    private func backupExistingFile(at url: URL, slug: String) throws {
        let fm = FileManager.default
        let historyDir = rootDirectory.appendingPathComponent(".history", isDirectory: true)
        try fm.createDirectory(at: historyDir, withIntermediateDirectories: true)

        let stamp = Self.backupTimestampString(Date())
        let backupURL = historyDir.appendingPathComponent("\(slug)-\(stamp).md")
        let data = try Data(contentsOf: url)
        try data.write(to: backupURL, options: .atomic)

        // Prune old backups beyond maxBackupsPerSkill for this slug.
        let prefix = "\(slug)-"
        if let all = try? fm.contentsOfDirectory(at: historyDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            let matching = all
                .filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension.lowercased() == "md" }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            if matching.count > Self.maxBackupsPerSkill {
                for old in matching.prefix(matching.count - Self.maxBackupsPerSkill) {
                    try? fm.removeItem(at: old)
                }
            }
        }
    }

    private static func unquoteYAML(_ raw: String) -> String {
        let t = raw.trimmingCharacters(in: .whitespaces)
        if t.count >= 2 && t.hasPrefix("\"") && t.hasSuffix("\"") {
            let inner = String(t.dropFirst().dropLast())
            return inner
                .replacingOccurrences(of: "\\\"", with: "\"")
                .replacingOccurrences(of: "\\\\", with: "\\")
        }
        if t.count >= 2 && t.hasPrefix("'") && t.hasSuffix("'") {
            return String(t.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
        }
        return t
    }

    private static func quoteYAML(_ raw: String) -> String {
        let needsQuotes = raw.contains(":") || raw.contains("#") || raw.contains("\"")
            || raw.contains("'") || raw.contains("[") || raw.contains("]")
            || raw.hasPrefix(" ") || raw.hasSuffix(" ")
        guard needsQuotes else { return raw }
        let escaped = raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private static func isoDateString(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f.string(from: date)
    }

    private static func backupTimestampString(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return f.string(from: date)
    }
}
