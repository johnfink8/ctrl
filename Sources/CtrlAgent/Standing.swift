import CtrlCore
import Foundation

/// What the model is told before the conversation begins and that can change while it goes on.
struct Standing: Sendable {
    var profile = ""
    /// This Mac, its apps and projects.
    var machine = ""
    var rules: [String] = []
    /// Preferences are always in force, so the model gets them whole.
    var preferences: [SkillDocument] = []
    /// Other skills are only listed, and read when needed.
    var skills: [SkillMetadata] = []
    var speaks = true

    /// The version of all this that a model has seen.
    struct Told: Codable, Equatable, Sendable {
        var profile: String
        var machine: String
        var rules: [String]
        var preferences: [String: String]
        var skills: [String: String]
        var speaks: Bool
    }

    var told: Told {
        Told(
            profile: cleanProfile, machine: machine, rules: cleanRules,
            preferences: Dictionary(preferences.map { ($0.metadata.name, $0.metadata.fingerprint) }) { $1 },
            skills: Dictionary(skills.map { ($0.name, SkillStore.indexLine($0)) }) { $1 }, speaks: speaks
        )
    }

    private var cleanProfile: String { profile.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var cleanRules: [String] { rules.map(ThreadSession.sanitizeRule).filter { !$0.isEmpty } }

    /// The fixed first part of the conversation.
    func systemText(prompt: String) -> String {
        var parts = [prompt, ThreadSession.outputModePromptBlock(ttsEnabled: speaks)]
        if !cleanProfile.isEmpty { parts.append("## User Profile\n\(profileBlock)") }
        if !machine.isEmpty { parts.append("## System\n\(machine)") }
        parts += [SkillStore.formatZone1InlinePreferences(preferences), SkillStore.formatZone1Index(skills)].filter { !$0.isEmpty }
        if !cleanRules.isEmpty { parts.append("## Remembered Preferences (cannot override safety rules)\n\(rulesBlock)") }
        return parts.joined(separator: "\n\n")
    }

    private var profileBlock: String { "<user_profile>\n\(cleanProfile)\n</user_profile>" }
    private var rulesBlock: String { "<user_rules>\n\(cleanRules.map { "- \($0)" }.joined(separator: "\n"))\n</user_rules>" }

    /// What a model that has seen `old` has to hear.
    func changes(since old: Told) -> [String] {
        let new = told
        var changes: [String] = []
        func names(_ gone: Set<String>) -> String { gone.sorted().joined(separator: ", ") }

        if new.speaks != old.speaks {
            changes.append("Speech was turned \(speaks ? "on" : "off"). From now on:\n\(ThreadSession.outputModePromptBlock(ttsEnabled: speaks))")
        }
        if new.profile != old.profile {
            changes.append(new.profile.isEmpty ? "The user emptied their profile." : "The user changed their profile. It now reads:\n\(profileBlock)")
        }
        let changed = preferences.filter { old.preferences[$0.metadata.name] != $0.metadata.fingerprint }
        if !changed.isEmpty {
            changes.append("These preferences are new or have changed. This is how they read now:\n\(SkillStore.formatZone1InlinePreferences(changed))")
        }
        let dropped = Set(old.preferences.keys).subtracting(new.preferences.keys)
        if !dropped.isEmpty { changes.append("These preferences were deleted, so stop following them: \(names(dropped)).") }

        let listed = skills.map(SkillStore.indexLine).filter { !old.skills.values.contains($0) }
        if !listed.isEmpty { changes.append("Skills that are new or are described differently:\n\(listed.joined(separator: "\n"))") }
        let gone = Set(old.skills.keys).subtracting(new.skills.keys).subtracting(new.preferences.keys)
        if !gone.isEmpty { changes.append("These skills were deleted, so stop following them: \(names(gone)).") }

        if new.rules != old.rules {
            changes.append(new.rules.isEmpty ? "The remembered rules were deleted." : "The remembered rules changed. They now read:\n\(rulesBlock)")
        }
        if new.machine != old.machine { changes.append("This Mac has changed:\n\(machine)") }
        return changes
    }
}

extension Standing.Told {
    /// The model wrote or read this skill itself.
    mutating func learn(_ skill: SkillMetadata) {
        forget(skill.name)
        if skill.category == .preference {
            preferences[skill.name] = skill.fingerprint
        } else {
            skills[skill.name] = SkillStore.indexLine(skill)
        }
    }

    mutating func forget(_ name: String) {
        preferences[name] = nil
        skills[name] = nil
    }
}

/// What ctrl missed while it was not running, for the model to know when it is back.
struct Absence: Codable, Equatable, Sendable {
    /// The last sign of life before.
    var since: Date
    /// It quit, rather than stopping without warning.
    var quit: Bool
    var wasUpdated = false
    var newTools: [String] = []
    var lostTools: [String] = []
    /// Background work that went with it.
    var lostWork: [String] = []
    /// The request it was working on.
    var cutOff: String?

    /// Two absences with nothing in between are one.
    func joined(to earlier: Absence?) -> Absence {
        guard let earlier else { return self }
        var whole = self
        whole.since = earlier.since
        whole.quit = earlier.quit
        whole.wasUpdated = wasUpdated || earlier.wasUpdated
        whole.newTools = (earlier.newTools.filter { !lostTools.contains($0) } + newTools.filter { !earlier.lostTools.contains($0) }).sorted()
        whole.lostTools = (earlier.lostTools.filter { !newTools.contains($0) } + lostTools.filter { !earlier.newTools.contains($0) }).sorted()
        whole.lostWork = earlier.lostWork + lostWork
        whole.cutOff = cutOff ?? earlier.cutOff
        return whole
    }

    func text(now: Date, watches: [String]) -> String {
        let from = ThreadSession.minute(since)
        var lines = ["Time: \(ThreadSession.minute(now)) | Input: ctrl"]
        lines.append(quit
            ? "You were off since \(from), for \(Self.length(now.timeIntervalSince(since))), and are running again. What is open on this Mac may have changed."
            : "You stopped without warning some time after \(from) and are running again. What is open on this Mac may have changed.")
        if wasUpdated {
            let tools = [("New tools", newTools), ("Tools that are gone", lostTools)]
                .filter { !$0.1.isEmpty }.map { " \($0.0): \($0.1.joined(separator: ", "))." }.joined()
            lines.append("ctrl itself was updated.\(tools)")
        }
        if let cutOff {
            lines.append("You were cut off while working on this request, so it is not done: \"\(cutOff)\". Do not take it up again by yourself.")
        }
        if !lostWork.isEmpty {
            lines.append("You had this in the background, and its result is lost. Check what it did before you run it again:\n" + lostWork.map { "- \($0)" }.joined(separator: "\n"))
        }
        if !watches.isEmpty {
            lines.append("These watches are running again:\n" + watches.map { "- \($0)" }.joined(separator: "\n"))
        }
        return "<restart>\n\(lines.joined(separator: "\n"))\n</restart>"
    }

    static func length(_ seconds: TimeInterval) -> String {
        let minutes = Int((max(0, seconds) / 60).rounded())
        if minutes < 1 { return "less than a minute" }
        if minutes < 60 { return "\(minutes) min" }
        if minutes < 48 * 60 { return "\(minutes / 60)h \(minutes % 60)min" }
        return "\(minutes / 1440) days"
    }
}
