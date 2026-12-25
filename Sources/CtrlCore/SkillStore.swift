import CryptoKit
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
    /// SHA-256 hex digest of the raw file contents on disk (for detecting mid-session edits).
    public var fingerprint: String

    public init(
        name: String,
        description: String,
        category: SkillCategory,
        bundleIDs: [String] = [],
        updatedAt: String? = nil,
        filePath: String = "",
        fingerprint: String = ""
    ) {
        self.name = name
        self.description = description
        self.category = category
        self.bundleIDs = bundleIDs
        self.updatedAt = updatedAt
        self.filePath = filePath
        self.fingerprint = fingerprint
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

public struct PendingSkillDocument: Codable, Equatable, Sendable {
    public var document: SkillDocument
    public var reason: String

    public init(document: SkillDocument, reason: String) {
        self.document = document
        self.reason = reason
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

public struct Zone1SkillContext: Equatable, Sendable {
    /// Full bodies of `category == .preference` skills inlined directly into Zone 1 .
    public var inlinePreferences: [SkillDocument]
    /// Lightweight index entries for `app` and `workflow` skills (plus any overflow preference skills).
    public var indexedSkills: [SkillMetadata]
    /// All valid skills across both sets (for Zone 3 matching & version tracking).
    public var allSkills: [SkillMetadata]
    public var diagnostics: [String]

    public init(
        inlinePreferences: [SkillDocument] = [],
        indexedSkills: [SkillMetadata] = [],
        allSkills: [SkillMetadata] = [],
        diagnostics: [String] = []
    ) {
        self.inlinePreferences = inlinePreferences
        self.indexedSkills = indexedSkills
        self.allSkills = allSkills
        self.diagnostics = diagnostics
    }
}

public struct SkillMigrationResult: Equatable, Sendable {
    public var migratedCount: Int
    public var failures: [String]

    public init(migratedCount: Int = 0, failures: [String] = []) {
        self.migratedCount = migratedCount
        self.failures = failures
    }
}

public enum SkillError: Error, CustomStringConvertible, Equatable, Sendable {
    case invalidName(String)
    case invalidDescription(String)
    case invalidBundleID(String)
    case emptyBody
    case replacedUnseen(String)
    case notFound(String)
    case pendingNotFound(String)
    case malformedFrontmatter(path: String, reason: String)
    case unparseableExistingFile(path: String, reason: String)
    case excludedApp(String)
    case ioFailed(String)

    public var description: String {
        switch self {
        case .invalidName(let detail):
            return "Invalid skill name: \(detail)"
        case .invalidDescription(let detail):
            return "Invalid skill description: \(detail)"
        case .invalidBundleID(let detail):
            return "Invalid bundle_id: \(detail)"
        case .emptyBody:
            return "Skill content cannot be empty."
        case .replacedUnseen(let name):
            return "Refused to replace skill '\(name)', whose current text was not shown."
        case .notFound(let name):
            return "Skill '\(name)' not found."
        case .pendingNotFound(let name):
            return "No pending skill draft named '\(name)'."
        case .malformedFrontmatter(let path, let reason):
            return "Malformed skill '\(path)': \(reason)"
        case .unparseableExistingFile(let path, let reason):
            return "Refused to overwrite unparseable skill file '\(path)': \(reason). Fix or delete the file manually first."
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
/// - `category: preference` skills inline their bodies in frozen Zone 1;
///   `app` and `workflow` skills stay lightweight index-only in Zone 1 and load on demand via `skill(read)`.
/// - Skills authored after reading untrusted screen/app text stage in `.pending/<slug>.md` until the user approves them.
/// - Every overwrite or delete snapshots the previous file into `.history/<slug>/<timestamp>.md` (keeping 10 backups per slug).
/// - Symlinks on the root directory, category subdirectories, and individual skill files are resolved cleanly.
/// - Malformed or unreadable files/directories are NEVER silently swallowed — `listIndex()` surfaces them in `diagnostics`.
public final class SkillStore: Sendable {
    public static let maxNameLength = 64
    public static let maxBackupsPerSkill = 10

    public static var defaultRootDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".ctrl/skills", isDirectory: true)
    }

    public let rootDirectory: URL

    public init(rootDirectory: URL = SkillStore.defaultRootDirectory) {
        self.rootDirectory = rootDirectory.standardizedFileURL
    }

    /// Real on-disk root directory with symlinks resolved (handles dotfiles symlinks cleanly).
    public var resolvedRootDirectory: URL {
        rootDirectory.resolvingSymlinksInPath().standardizedFileURL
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

    /// Converts an arbitrary string (such as a bundle ID, display name, or underscored slug) into a valid skill slug.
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
    /// Preserves menu breadcrumb arrows like `File > Export To > PDF` while neutralizing XML/HTML tag markers.
    public static func validateDescription(_ raw: String) throws -> String {
        let cleaned = sanitizeMetadataLine(raw)
        guard !cleaned.isEmpty else {
            throw SkillError.invalidDescription("description cannot be empty.")
        }
        return cleaned
    }

    /// The description on one line, or the fallback if there is none, so that a missing one never drops a note.
    public static func description(_ raw: String?, fallback: String) -> String {
        let candidate = sanitizeMetadataLine(raw ?? "")
        let chosen = candidate.isEmpty ? sanitizeMetadataLine(fallback) : candidate
        return chosen.isEmpty ? "Learned notes." : chosen
    }

    /// Strips newlines, control chars, leading heading/list syntax, and XML/HTML-style tag brackets (`<tag>` / `</tag>`)
    /// while leaving standalone `>` (like macOS menu paths `File > Export To > PDF`) completely intact.
    public static func sanitizeMetadataLine(_ raw: String) -> String {
        let singleLine = collapseWhitespaceAndNewlines(raw)
        let neutralized = stripXMLTagBrackets(singleLine)
        return neutralized
            .drop(while: { $0 == "#" || $0 == "-" || $0 == "*" || $0 == " " })
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Sanitizes a single bullet note for storage inside a markdown file body (preserves `>` menu paths verbatim!).
    public static func sanitizeBodyNote(_ raw: String) -> String {
        let singleLine = collapseWhitespaceAndNewlines(raw)
        return stripLeadingBulletPrefix(singleLine)
    }

    /// Normalizes a bullet line for exact whole-bullet duplicate detection (never substring matching!).
    public static func normalizeBulletForComparison(_ raw: String) -> String {
        let cleaned = stripLeadingBulletPrefix(collapseWhitespaceAndNewlines(raw))
        let trimmedPunct = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: " .;:"))
        return trimmedPunct.lowercased()
    }

    /// Parses and strictly validates macOS reverse-DNS bundle identifiers (e.g. `com.apple.Safari`).
    /// Accepts stringified JSON arrays (`"[\"com.a.b\"]"`) and comma-separated lists (`"com.a.b, com.c.d"`),
    /// and rejects bare app names like `"Slack"` loudly.
    public static func parseAndValidateBundleIDs(_ rawItems: [String]) throws -> [String] {
        var expanded: [String] = []
        for raw in rawItems {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if trimmed.hasPrefix("[") && trimmed.hasSuffix("]"),
               let data = trimmed.data(using: .utf8),
               let parsed = try? JSONDecoder().decode([String].self, from: data) {
                expanded.append(contentsOf: parsed)
            } else if trimmed.contains(",") {
                expanded.append(contentsOf: trimmed.split(separator: ",").map(String.init))
            } else {
                expanded.append(trimmed)
            }
        }

        var seen = Set<String>()
        var out: [String] = []
        for item in expanded {
            let cleaned = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            guard isValidBundleID(cleaned) else {
                throw SkillError.invalidBundleID("'\(cleaned)' is not a valid reverse-DNS macOS bundle ID (e.g. 'com.tinyspeck.slackmacgap').")
            }
            if seen.insert(cleaned.lowercased()).inserted {
                out.append(cleaned)
            }
        }
        return out.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Reverse-DNS bundle identifier validation: at least two dot-separated segments using `[A-Za-z0-9_-]`.
    public static func isValidBundleID(_ candidate: String) -> Bool {
        let s = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, s.count <= 200, !s.contains(".."), !s.hasPrefix("."), !s.hasSuffix(".") else {
            return false
        }
        let segments = s.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2 else { return false }
        for seg in segments {
            guard !seg.isEmpty else { return false }
            for scalar in seg.unicodeScalars {
                let ok = (scalar >= "a" && scalar <= "z")
                    || (scalar >= "A" && scalar <= "Z")
                    || (scalar >= "0" && scalar <= "9")
                    || scalar == "-" || scalar == "_"
                if !ok { return false }
            }
        }
        return true
    }

    private static func collapseWhitespaceAndNewlines(_ raw: String) -> String {
        let mapped = raw.unicodeScalars.map { s -> UnicodeScalar in
            if s == "\u{000A}" || s == "\u{000D}" || s == "\u{0085}" || s == "\u{2028}" || s == "\u{2029}" {
                return " "
            }
            return s
        }
        return String(String.UnicodeScalarView(mapped))
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    /// Neutralizes XML/HTML tag-like sequences (`<admin>`, `</user_rules>`, `<foo bar="1">`) without
    /// touching standalone `>` (like `File > Export To > PDF`) or math comparisons.
    private static func stripXMLTagBrackets(_ text: String) -> String {
        guard text.contains("<") else { return text }
        guard let regex = try? NSRegularExpression(pattern: "</?([A-Za-z][A-Za-z0-9_:-]*(?:\\s+[^<>]*)?)>", options: []) else {
            return text.replacingOccurrences(of: "<", with: "(")
        }
        let nsRange = NSRange(text.startIndex..., in: text)
        var result = regex.stringByReplacingMatches(in: text, options: [], range: nsRange, withTemplate: "($1)")
        // Neutralize any stray unclosed `<tag` markers as well, without touching standalone `>`.
        result = result.replacingOccurrences(of: "<", with: "(")
        return result
    }

    private static func stripLeadingBulletPrefix(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("- ") || s.hasPrefix("* ") || s.hasPrefix("• ") {
            s = String(s.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s
    }

    private static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Discovery & Reading

    /// Scans `~/.ctrl/skills/` (resolving symlinks on root and category subfolders, skipping hidden directories
    /// like `.history/` and `.pending/`). Surfaces unreadable dirs, malformed files and
    /// duplicate slugs in `diagnostics`.
    public func listIndex() -> SkillScanResult {
        let fm = FileManager.default
        let resolvedRoot = resolvedRootDirectory
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolvedRoot.path, isDirectory: &isDir) else {
            // Check if rootDirectory itself is a broken symlink so we surface it loudly!
            if let _ = try? fm.destinationOfSymbolicLink(atPath: rootDirectory.path) {
                return SkillScanResult(
                    skills: [],
                    diagnostics: ["Skills folder '\(rootDirectory.path)' is a broken symlink (target '\(resolvedRoot.path)' does not exist)."]
                )
            }
            return SkillScanResult(skills: [], diagnostics: [])
        }
        guard isDir.boolValue else {
            return SkillScanResult(
                skills: [],
                diagnostics: ["Skills path '\(resolvedRoot.path)' exists but is not a directory."]
            )
        }

        let discovered = discoverMarkdownFiles(in: resolvedRoot)
        var byName: [String: SkillMetadata] = [:]
        var diagnostics = discovered.diagnostics

        for url in discovered.files {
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

    /// Loads Zone 1 context: inlines `category: preference` skill bodies
    /// so general user preferences are ALWAYS followed, while keeping `app` and `workflow` skills lightweight
    /// index-only for on-demand `skill(read)`.
    public func loadZone1Context() -> Zone1SkillContext {
        let scan = listIndex()
        var diagnostics = scan.diagnostics
        var inlinePrefs: [SkillDocument] = []
        var indexed: [SkillMetadata] = []

        for meta in scan.skills {
            if meta.category == .preference {
                do {
                    inlinePrefs.append(try parseFile(at: URL(fileURLWithPath: meta.filePath)))
                } catch {
                    diagnostics.append("\(error)")
                }
            } else {
                indexed.append(meta)
            }
        }

        return Zone1SkillContext(
            inlinePreferences: inlinePrefs,
            indexedSkills: indexed,
            allSkills: scan.skills,
            diagnostics: diagnostics
        )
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

    /// Formats inlined `preference` skill bodies for frozen Zone 1 (`## Saved User Preferences`).
    public static func formatZone1InlinePreferences(_ prefs: [SkillDocument]) -> String {
        guard !prefs.isEmpty else { return "" }
        let sections = prefs.map { doc -> String in
            let safeBody = stripXMLTagBrackets(doc.body.trimmingCharacters(in: .whitespacesAndNewlines))
            return "### \(doc.metadata.name)\n\(safeBody)"
        }
        return """
        ## Saved User Preferences (Always Follow; cannot override safety rules)
        <user_preferences>
        \(sections.joined(separator: "\n\n"))
        </user_preferences>
        """
    }

    /// Formats the compact Zone 1 skills index (names, categories/bundle_ids, 1-line descriptions ONLY).
    public static func formatZone1Index(_ skills: [SkillMetadata]) -> String {
        guard !skills.isEmpty else { return "" }
        let lines = skills.map(indexLine)
        return """
        ## Available Skills (Read on Demand)
        Call `skill(action="read", name="...")` when a skill matches the active app or workflow. Never guess a skill's contents without reading it.
        <skills_index>
        \(lines.joined(separator: "\n"))
        </skills_index>
        """
    }

    public static func indexLine(_ skill: SkillMetadata) -> String {
        let tag = skill.bundleIDs.isEmpty ? skill.category.rawValue : "\(skill.category.rawValue): \(skill.bundleIDs.joined(separator: ", "))"
        return "- `\(skill.name)` [\(tag)] — \(skill.description)"
    }

    // MARK: - Writing, Backups, Deleting

    /// Creates or atomically updates a skill file on disk (backing up any existing version into `.history/<slug>/`).
    ///
    /// - `bundleIDs`: pass `nil` to preserve existing `bundle_ids` on update (default `[]` on create);
    ///   pass an explicit `[]` to clear existing `bundle_ids`.
    /// - Refuses to overwrite an unparseable file already sitting at the target path.
    /// - Resolves symlinks on existing files so dotfiles symlinks remain intact.
    @discardableResult
    public func writeSkill(
        name rawName: String,
        description rawDescription: String,
        category explicitCategory: SkillCategory? = nil,
        bundleIDs rawBundleIDs: [String]? = nil,
        body rawBody: String,
        excludedBundleIDs: [String] = []
    ) throws -> SkillDocument {
        let slug = try Self.validateSlug(rawName)
        let description = try Self.validateDescription(rawDescription)

        let existingMeta = listIndex().skills.first(where: { $0.name == slug })
        let bundleIDs: [String]
        if let rawBundleIDs {
            bundleIDs = try Self.parseAndValidateBundleIDs(rawBundleIDs)
        } else {
            bundleIDs = existingMeta?.bundleIDs ?? []
        }

        for bid in bundleIDs {
            if SafetyGate.isExcluded(bundleID: bid, appName: nil, excludedBundleIDs: excludedBundleIDs) {
                throw SkillError.excludedApp(bid)
            }
        }

        let body = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { throw SkillError.emptyBody }

        let category: SkillCategory = explicitCategory
            ?? existingMeta?.category
            ?? (!bundleIDs.isEmpty ? .app : .preference)

        let logicalURL: URL
        if let existingPath = existingMeta?.filePath, !existingPath.isEmpty {
            logicalURL = URL(fileURLWithPath: existingPath)
        } else {
            logicalURL = defaultFileURL(for: slug, category: category)
            // #3: Never silently overwrite an unparseable or renamed file sitting at the default path!
            if existingMeta == nil {
                try ensurePathNotOccupiedByUnparseableFile(at: logicalURL)
            }
        }

        // #15: Resolve symlink on the existing file so atomic write updates the symlink target, not replacing the link!
        let fm = FileManager.default
        let writeTargetURL: URL
        if fm.fileExists(atPath: logicalURL.path) {
            writeTargetURL = logicalURL.resolvingSymlinksInPath().standardizedFileURL
        } else {
            writeTargetURL = logicalURL
        }

        do {
            try fm.createDirectory(at: writeTargetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: writeTargetURL.path) {
                try backupExistingFile(at: writeTargetURL, slug: slug)
            }
            let updated = Self.isoDateString(Date())
            var meta = SkillMetadata(
                name: slug,
                description: description,
                category: category,
                bundleIDs: bundleIDs,
                updatedAt: updated,
                filePath: logicalURL.path
            )
            let serialized = Self.serialize(metadata: meta, body: body)
            meta.fingerprint = Self.sha256Hex(serialized)
            try serialized.write(to: writeTargetURL, atomically: true, encoding: .utf8)
            return SkillDocument(metadata: meta, body: body)
        } catch let err as SkillError {
            throw err
        } catch {
            throw SkillError.ioFailed("writing '\(writeTargetURL.path)': \(error)")
        }
    }

    /// Merges durable reflection notes into a skill (creating it if absent, or appending non-duplicate
    /// notes under `## Learned Notes` using whole-bullet deduplication without clobbering existing playbooks).
    @discardableResult
    public func mergeNotes(
        name rawName: String,
        description rawDescription: String,
        category explicitCategory: SkillCategory? = nil,
        bundleIDs rawBundleIDs: [String] = [],
        notes rawNotes: [String],
        excludedBundleIDs: [String] = []
    ) throws -> SkillDocument? {
        let slug = try Self.validateSlug(rawName)
        let cleanNotes = rawNotes
            .map(Self.sanitizeBodyNote)
            .filter { !$0.isEmpty }
        guard !cleanNotes.isEmpty else { return nil }

        let normalizedBundles = try Self.parseAndValidateBundleIDs(rawBundleIDs)
        for bid in normalizedBundles {
            if SafetyGate.isExcluded(bundleID: bid, appName: nil, excludedBundleIDs: excludedBundleIDs) {
                throw SkillError.excludedApp(bid)
            }
        }

        let scan = listIndex()
        if let existingMeta = scan.skills.first(where: { $0.name == slug }) {
            let existing = try parseFile(at: URL(fileURLWithPath: existingMeta.filePath))

            // #10: Whole-bullet deduplication (both against existing bullets and within this batch).
            var seenBullets = Self.extractNormalizedBullets(from: existing.body)
            var fresh: [String] = []
            for note in cleanNotes {
                let norm = Self.normalizeBulletForComparison(note)
                guard !norm.isEmpty, seenBullets.insert(norm).inserted else { continue }
                fresh.append(note)
            }
            guard !fresh.isEmpty else { return nil }

            let mergedBundles = try Self.parseAndValidateBundleIDs(existing.metadata.bundleIDs + normalizedBundles)
            let updatedBody = Self.insertBulletsUnderLearnedNotes(fresh, into: existing.body)
            return try writeSkill(
                name: slug,
                description: existing.metadata.description,
                category: existing.metadata.category,
                bundleIDs: mergedBundles,
                body: updatedBody,
                excludedBundleIDs: excludedBundleIDs
            )
        } else {
            // #3: Refuse to overwrite an unparseable existing file at the default target path!
            let inferredCat = explicitCategory ?? (!normalizedBundles.isEmpty ? .app : .preference)
            try ensurePathNotOccupiedByUnparseableFile(at: defaultFileURL(for: slug, category: inferredCat))
            // Also check any category folder for an unparseable `<slug>.md` file.
            for cat in SkillCategory.allCases where cat != inferredCat {
                try ensurePathNotOccupiedByUnparseableFile(at: defaultFileURL(for: slug, category: cat))
            }

            // #10: Deduplicate within the incoming batch as well!
            var seen = Set<String>()
            var uniqueNotes: [String] = []
            for note in cleanNotes {
                let norm = Self.normalizeBulletForComparison(note)
                guard !norm.isEmpty, seen.insert(norm).inserted else { continue }
                uniqueNotes.append(note)
            }
            guard !uniqueNotes.isEmpty else { return nil }

            let desc = try Self.validateDescription(rawDescription)
            let bullets = uniqueNotes.map { "- \($0)" }.joined(separator: "\n")
            let body = "## Learned Notes\n\(bullets)"
            return try writeSkill(
                name: slug,
                description: desc,
                category: inferredCat,
                bundleIDs: normalizedBundles,
                body: body,
                excludedBundleIDs: excludedBundleIDs
            )
        }
    }

    /// Backs up to `.history/<slug>/` and removes a skill file from disk.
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

    // MARK: - Pending Approval Staging (#1)

    private var pendingDirectory: URL {
        resolvedRootDirectory.appendingPathComponent(".pending", isDirectory: true)
    }

    /// Stages a skill drafted after reading untrusted screen/app content in `.pending/<slug>.md`.
    /// Pending skills are NEVER included in Zone 1 or obeyed until the user explicitly approves them.
    @discardableResult
    public func stagePendingSkill(
        name rawName: String,
        description rawDescription: String,
        category explicitCategory: SkillCategory? = nil,
        bundleIDs rawBundleIDs: [String]? = nil,
        body rawBody: String,
        reason rawReason: String,
        excludedBundleIDs: [String] = []
    ) throws -> PendingSkillDocument {
        let slug = try Self.validateSlug(rawName)
        let description = try Self.validateDescription(rawDescription)

        let existingMeta = listIndex().skills.first(where: { $0.name == slug })
        let bundleIDs: [String]
        if let rawBundleIDs {
            bundleIDs = try Self.parseAndValidateBundleIDs(rawBundleIDs)
        } else {
            bundleIDs = existingMeta?.bundleIDs ?? []
        }
        for bid in bundleIDs {
            if SafetyGate.isExcluded(bundleID: bid, appName: nil, excludedBundleIDs: excludedBundleIDs) {
                throw SkillError.excludedApp(bid)
            }
        }

        let body = rawBody.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { throw SkillError.emptyBody }

        let category: SkillCategory = explicitCategory
            ?? existingMeta?.category
            ?? (!bundleIDs.isEmpty ? .app : .preference)
        let cleanReason = Self.sanitizeMetadataLine(rawReason)
        let targetURL = pendingDirectory.appendingPathComponent("\(slug).md")

        let fm = FileManager.default
        do {
            try fm.createDirectory(at: pendingDirectory, withIntermediateDirectories: true)
            let updated = Self.isoDateString(Date())
            var meta = SkillMetadata(
                name: slug,
                description: description,
                category: category,
                bundleIDs: bundleIDs,
                updatedAt: updated,
                filePath: targetURL.path
            )
            let serialized = Self.serialize(metadata: meta, body: body, pendingReason: cleanReason)
            meta.fingerprint = Self.sha256Hex(serialized)
            try serialized.write(to: targetURL, atomically: true, encoding: .utf8)
            return PendingSkillDocument(document: SkillDocument(metadata: meta, body: body), reason: cleanReason)
        } catch let err as SkillError {
            throw err
        } catch {
            throw SkillError.ioFailed("staging pending skill '\(slug)': \(error)")
        }
    }

    public func listPendingSkills() -> [PendingSkillDocument] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: pendingDirectory.path) else { return [] }
        guard let items = try? fm.contentsOfDirectory(
            at: pendingDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var out: [PendingSkillDocument] = []
        for url in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) where url.pathExtension.lowercased() == "md" {
            if let raw = try? String(contentsOf: url, encoding: .utf8),
               let parsed = try? Self.parsePending(markdown: raw, filePath: url.path) {
                out.append(parsed)
            }
        }
        return out.sorted { $0.document.metadata.name < $1.document.metadata.name }
    }

    public func readPendingSkill(name rawName: String) throws -> PendingSkillDocument {
        let slug = try Self.validateSlug(rawName)
        let url = pendingDirectory.appendingPathComponent("\(slug).md")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw SkillError.pendingNotFound(slug)
        }
        let raw = try String(contentsOf: url, encoding: .utf8)
        return try Self.parsePending(markdown: raw, filePath: url.path)
    }

    @discardableResult
    public func approvePendingSkill(name rawName: String, excludedBundleIDs: [String] = []) throws -> SkillDocument {
        let pending = try readPendingSkill(name: rawName)
        let saved = try writeSkill(
            name: pending.document.metadata.name,
            description: pending.document.metadata.description,
            category: pending.document.metadata.category,
            bundleIDs: pending.document.metadata.bundleIDs,
            body: pending.document.body,
            excludedBundleIDs: excludedBundleIDs
        )
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: pending.document.metadata.filePath))
        return saved
    }

    public func rejectPendingSkill(name rawName: String) throws {
        let slug = try Self.validateSlug(rawName)
        let url = pendingDirectory.appendingPathComponent("\(slug).md")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw SkillError.pendingNotFound(slug)
        }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            throw SkillError.ioFailed("removing pending skill '\(slug)': \(error)")
        }
    }

    // MARK: - Seeding & Resilient Legacy SQLite Migration (#3, #16)

    /// `learn-app` as it was put into skill folders before ctrl kept a copy of what it put there.
    private static let shippedWithoutCopy: Set<String> = [
        "d6435bfc3c50641516997254c8352609fe064e732928a23e22bd770cef2eeb9d",
        "84ddfed06db027e9532520e4e1edf644c7c075e13be10e7237eefc3834ea8cd9",
        "0ef813147adad83091bdb0b6194ef6121ef54946e4c1300831c6f2f68783934a",
    ]

    /// Adds the built-in skills that are missing, and updates those that are still exactly as ctrl put them there.
    /// One that the user or ctrl has changed stays as it is, and so does anything else in its place, even a file that cannot be parsed.
    @discardableResult
    public func seedBuiltInSkills(from directory: URL) throws -> [String] {
        let fm = FileManager.default
        let source = directory.resolvingSymlinksInPath()
        guard fm.fileExists(atPath: source.path) else { return [] }
        let builtIns = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .filter { $0.pathExtension.lowercased() == "md" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        let names = Set(listIndex().skills.map(\.name))
        let files = discoverMarkdownFiles(in: resolvedRootDirectory).files
        let copies = resolvedRootDirectory.appendingPathComponent(".built-in", isDirectory: true)
        var seeded: [String] = []
        for builtIn in builtIns {
            let metadata = try parseFile(at: builtIn).metadata, slug = metadata.name
            let new = try Data(contentsOf: builtIn)
            let copy = copies.appendingPathComponent("\(slug).md")
            var target = defaultFileURL(for: slug, category: metadata.category)
            if let installed = files.first(where: { $0.lastPathComponent.lowercased() == "\(slug).md" }) {
                let now = try Data(contentsOf: installed)
                if now != new {
                    let untouched = fm.fileExists(atPath: copy.path)
                        ? try Data(contentsOf: copy) == now
                        : Self.shippedWithoutCopy.contains(SHA256.hash(data: now).map { String(format: "%02x", $0) }.joined())
                    guard untouched else { continue }
                    try backupExistingFile(at: installed, slug: slug)
                    seeded.append(slug)
                }
                target = installed.resolvingSymlinksInPath()
            } else {
                guard !names.contains(slug), !fm.fileExists(atPath: target.path) else { continue }
                seeded.append(slug)
            }
            for (url, folder) in [(target, target.deletingLastPathComponent()), (copy, copies)] where fm.contents(atPath: url.path) != new {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                try new.write(to: url, options: .atomic)
            }
        }
        return seeded
    }

    /// One-time resilient migration from legacy SQLite `app_rules` rows into markdown skills under `rootDirectory`.
    /// - Migrates each app group independently so one failing group never blocks others.
    /// - Deletes each SQLite row ONLY AFTER its markdown skill file has been atomically written.
    @discardableResult
    public func migrateLegacyAppRules(from store: CtrlStore, excludedBundleIDs: [String] = []) throws -> SkillMigrationResult {
        let rows = try store.listAppRules()
        guard !rows.isEmpty else { return SkillMigrationResult() }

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
        var failures: [String] = []

        if !globalRules.isEmpty {
            let res = migrateRuleGroup(
                baseSlug: "user-preferences",
                baseDescription: "Global user preferences and habits migrated from ctrl memory.",
                category: .preference,
                bundleIDs: [],
                records: globalRules,
                store: store,
                excludedBundleIDs: excludedBundleIDs
            )
            migratedCount += res.migratedCount
            failures.append(contentsOf: res.failures)
        }

        for (bid, group) in byBundle.sorted(by: { $0.key < $1.key }) {
            if SafetyGate.isExcluded(bundleID: bid, appName: nil, excludedBundleIDs: excludedBundleIDs) {
                continue
            }
            if !Self.isValidBundleID(bid) {
                failures.append("Skipped legacy rules for invalid bundle ID '\(bid)' (\(group.count) rule(s)).")
                continue
            }
            let slug = Self.slugForBundleID(bid)
            let res = migrateRuleGroup(
                baseSlug: slug,
                baseDescription: "App-specific rules and mechanics for \(bid).",
                category: .app,
                bundleIDs: [bid],
                records: group,
                store: store,
                excludedBundleIDs: excludedBundleIDs
            )
            migratedCount += res.migratedCount
            failures.append(contentsOf: res.failures)
        }

        return SkillMigrationResult(migratedCount: migratedCount, failures: failures)
    }

    private func migrateRuleGroup(
        baseSlug: String,
        baseDescription: String,
        category: SkillCategory,
        bundleIDs: [String],
        records: [AppRuleRecord],
        store: CtrlStore,
        excludedBundleIDs: [String]
    ) -> SkillMigrationResult {
        do {
            _ = try mergeNotes(
                name: baseSlug,
                description: baseDescription,
                category: category,
                bundleIDs: bundleIDs,
                notes: records.map(\.ruleText),
                excludedBundleIDs: excludedBundleIDs
            )
            for record in records { try store.deleteAppRule(id: record.id) }
            return SkillMigrationResult(migratedCount: records.count)
        } catch {
            return SkillMigrationResult(failures: ["Failed to migrate \(records.count) legacy rule(s) for '\(baseSlug)': \(error)"])
        }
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
        try parseInternal(markdown: raw, filePath: filePath).document
    }

    private static func parsePending(markdown raw: String, filePath: String = "") throws -> PendingSkillDocument {
        let parsed = try parseInternal(markdown: raw, filePath: filePath)
        return PendingSkillDocument(document: parsed.document, reason: parsed.pendingReason ?? "Drafted after reading screen/app content.")
    }

    private static func parseInternal(markdown raw: String, filePath: String = "") throws -> (document: SkillDocument, pendingReason: String?) {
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
        var rawPendingReason: String?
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
            case "pending_reason":
                rawPendingReason = unquoteYAML(val)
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

        let normalizedBundles: [String]
        do {
            normalizedBundles = try parseAndValidateBundleIDs(bundleIDs)
        } catch {
            throw SkillError.malformedFrontmatter(path: filePath, reason: "\(error)")
        }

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
            filePath: filePath,
            fingerprint: sha256Hex(raw)
        )
        return (SkillDocument(metadata: meta, body: body), rawPendingReason)
    }

    public static func serialize(metadata: SkillMetadata, body: String, pendingReason: String? = nil) -> String {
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
        if let reason = pendingReason, !reason.isEmpty {
            lines.append("pending_reason: \(quoteYAML(reason))")
        }
        lines.append("---")
        lines.append("")
        lines.append(body.trimmingCharacters(in: .whitespacesAndNewlines))
        lines.append("")
        return lines.joined(separator: "\n")
    }

    // MARK: - Section & Bullet Helpers (#9, #10)

    private static func extractNormalizedBullets(from body: String) -> Set<String> {
        var out = Set<String>()
        for line in body.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let norm = normalizeBulletForComparison(trimmed)
            if !norm.isEmpty { out.insert(norm) }
        }
        return out
    }

    /// Inserts new bullets cleanly inside an existing `## Learned Notes` section (stopping before the next
    /// `## ` heading so notes never spill into a later section like `## Pitfalls to Avoid`), or appends a new
    /// `## Learned Notes` section at the end if none exists yet.
    private static func insertBulletsUnderLearnedNotes(_ notes: [String], into body: String) -> String {
        let bullets = notes.map { "- \($0)" }
        let lines = body.components(separatedBy: "\n")
        if let headingIdx = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces).lowercased() == "## learned notes" }) {
            var insertIdx = lines.count
            for i in (headingIdx + 1)..<lines.count {
                if lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("## ") {
                    insertIdx = i
                    break
                }
            }
            // Trim trailing blank lines right before the insertion point inside `## Learned Notes`.
            var cursor = insertIdx
            while cursor > headingIdx + 1 && lines[cursor - 1].trimmingCharacters(in: .whitespaces).isEmpty {
                cursor -= 1
            }
            var updated = Array(lines[..<cursor])
            updated.append(contentsOf: bullets)
            if insertIdx < lines.count {
                updated.append("")
                updated.append(contentsOf: lines[insertIdx...])
            }
            return updated.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (body.trimmingCharacters(in: .whitespacesAndNewlines) + "\n\n## Learned Notes\n" + bullets.joined(separator: "\n"))
    }

    // MARK: - Filesystem Internals (#3, #5, #11, #15)

    private func defaultFileURL(for slug: String, category: SkillCategory) -> URL {
        let subdir: String
        switch category {
        case .app: subdir = "apps"
        case .preference: subdir = "preferences"
        case .workflow: subdir = "workflows"
        }
        return resolvedRootDirectory
            .appendingPathComponent(subdir, isDirectory: true)
            .appendingPathComponent("\(slug).md")
    }

    private func ensurePathNotOccupiedByUnparseableFile(at url: URL) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        do {
            _ = try parseFile(at: url)
        } catch {
            throw SkillError.unparseableExistingFile(path: url.path, reason: "\(error)")
        }
    }

    private func discoverMarkdownFiles(in root: URL) -> (files: [URL], diagnostics: [String]) {
        let fm = FileManager.default
        var found: [URL] = []
        var diagnostics: [String] = []
        var visitedRealDirs = Set<String>()

        func scanDir(_ dir: URL, depth: Int) {
            guard depth <= 2 else { return }
            let realDir = dir.resolvingSymlinksInPath().standardizedFileURL
            guard visitedRealDirs.insert(realDir.path).inserted else { return }

            let items: [URL]
            do {
                items = try fm.contentsOfDirectory(
                    at: realDir,
                    includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                    options: [.skipsHiddenFiles]
                )
            } catch {
                diagnostics.append("Could not read skills directory '\(realDir.path)': \(error.localizedDescription)")
                return
            }

            for item in items.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                let name = item.lastPathComponent
                if name.hasPrefix(".") { continue }
                let resolvedItem = item.resolvingSymlinksInPath().standardizedFileURL
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: resolvedItem.path, isDirectory: &isDir) else {
                    diagnostics.append("Broken symlink in skills folder: '\(item.path)' -> '\(resolvedItem.path)'.")
                    continue
                }
                if isDir.boolValue {
                    scanDir(resolvedItem, depth: depth + 1)
                } else if item.pathExtension.lowercased() == "md" {
                    found.append(item)
                }
            }
        }

        scanDir(root, depth: 0)
        return (found, diagnostics)
    }

    /// #5: Per-skill backup directory `.history/<slug>/<timestamp>.md` so sibling slugs
    /// (`claude` vs `claude-review-workflow`) NEVER collide or prune each other's backups.
    private func backupExistingFile(at url: URL, slug: String) throws {
        let fm = FileManager.default
        let slugHistoryDir = resolvedRootDirectory
            .appendingPathComponent(".history", isDirectory: true)
            .appendingPathComponent(slug, isDirectory: true)
        try fm.createDirectory(at: slugHistoryDir, withIntermediateDirectories: true)

        let stamp = Self.backupTimestampString(Date())
        var backupURL = slugHistoryDir.appendingPathComponent("\(stamp).md")
        var counter = 1
        while fm.fileExists(atPath: backupURL.path) {
            backupURL = slugHistoryDir.appendingPathComponent("\(stamp)-\(counter).md")
            counter += 1
        }
        let data = try Data(contentsOf: url)
        try data.write(to: backupURL, options: .atomic)

        // Prune old backups inside this slug's own folder ONLY.
        if let all = try? fm.contentsOfDirectory(at: slugHistoryDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            let matching = all
                .filter { $0.pathExtension.lowercased() == "md" }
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
