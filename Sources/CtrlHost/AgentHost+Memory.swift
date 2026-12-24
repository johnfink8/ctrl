import CtrlAgent
import CtrlCore
import CtrlLink
import Foundation

extension AgentHost {
    func prepareSkills(migratingFrom store: CtrlStore) {
        let skills = services.skillStore
        if let directory = services.builtInSkills {
            do {
                let seeded = try skills.seedBuiltInSkills(from: directory)
                if !seeded.isEmpty {
                    CtrlLogger.shared.info("skills", "Seeded built-in skill(s): \(seeded.joined(separator: ", "))")
                }
            } catch {
                CtrlLogger.shared.warn("skills", "Failed to seed built-in skills from \(directory.path): \(error)")
            }
        }
        migrateRules(from: store)
    }

    private func migrateRules(from store: CtrlStore) {
        do {
            let result = try services.skillStore.migrateLegacyAppRules(from: store, excludedBundleIDs: config.excludedBundleIDs)
            if result.migratedCount > 0 {
                CtrlLogger.shared.info("skills", "Migrated \(result.migratedCount) legacy SQLite app_rule(s) into \(services.skillStore.rootDirectory.path)")
            }
            migrationDiagnostics = result.failures
        } catch {
            migrationDiagnostics = ["Legacy app_rules migration failed: \(error)"]
        }
        for issue in migrationDiagnostics { CtrlLogger.shared.warn("skills", "Legacy rule migration issue: \(issue)") }
    }

    // MARK: - Telling the Client

    func reloadMemory() {
        sendSkills()
        loadProfile()
        send(.memory(.profile(profileText)))
        read("legacy app rules") { send(.memory(.rules(try $0.listAppRules()))) }
        read("hotwords") { send(.memory(.hotwords(try $0.rankedHotwords(limit: 200)))) }
        sendTraces()
        searchHistory(lastHistoryQuery)
        sendVocabulary()
    }

    func loadProfile() {
        read("profile") { profileText = try $0.loadProfile() }
    }

    func sendSkills(problems: [String] = []) {
        let context = services.skillStore.loadZone1Context()
        send(.memory(.skills(SkillsReport(
            active: context.allSkills,
            pending: services.skillStore.listPendingSkills(),
            diagnostics: migrationDiagnostics + context.diagnostics + problems
        ))))
    }

    func sendTraces() {
        read("traces") { send(.memory(.traces(try $0.listTraces(limit: 50)))) }
    }

    private func searchHistory(_ query: String) {
        lastHistoryQuery = query
        read("history") { send(.memory(.history(try $0.searchHistory(query: query, limit: 25)))) }
    }

    private func sendVocabulary() {
        let words = HotwordBuilder.build(store: store, inventory: services.inventory, profileText: profileText)
        guard words != sentVocabulary else { return }
        sentVocabulary = words
        send(.vocabulary(words))
    }

    private func read(_ what: String, _ body: (CtrlStore) throws -> Void) {
        guard let store else { return }
        do {
            try body(store)
        } catch {
            CtrlLogger.shared.error("db", "Failed to load \(what): \(error)")
        }
    }

    // MARK: - Edits

    func apply(_ edit: MemoryEdit) {
        switch edit {
        case .reload: reloadMemory()
        case .reloadSkills: sendSkills()
        case .reloadTraces:
            sendTraces()
            searchHistory(lastHistoryQuery)
        case .searchHistory(let query): searchHistory(query)
        case .saveProfile(let text):
            profileText = text
            write("profile") { try $0.saveProfile(text) }
            sendVocabulary()
        case .addHotword(let term, let pinned):
            write("hotword") { try $0.upsertHotword(term: term, source: "user", pinned: pinned) }
            reloadMemory()
        case .pinHotword(let term, let pinned):
            write("hotword") { try $0.setHotwordPinned(term: term, pinned: pinned) }
            reloadMemory()
        case .deleteHotword(let term):
            write("hotword") { try $0.deleteHotword(term: term) }
            reloadMemory()
        case .approveSkill(let name):
            changeSkill("approve pending skill", name) {
                _ = try $0.approvePendingSkill(name: name, excludedBundleIDs: config.excludedBundleIDs)
            }
        case .rejectSkill(let name):
            changeSkill("discard pending skill", name) { try $0.rejectPendingSkill(name: name) }
        case .deleteSkill(let name):
            changeSkill("delete skill", name) { try $0.deleteSkill(name: name) }
        case .retryRuleMigration:
            if let store { migrateRules(from: store) }
            reloadMemory()
        case .deleteRule(let id):
            write("app rule") { try $0.deleteAppRule(id: id) }
            reloadMemory()
        }
    }

    private func write(_ what: String, _ body: (CtrlStore) throws -> Void) {
        guard let store else { return }
        do {
            try body(store)
        } catch {
            CtrlLogger.shared.error("db", "Failed to save \(what): \(error)")
        }
    }

    private func changeSkill(_ action: String, _ name: String, _ body: (SkillStore) throws -> Void) {
        do {
            try body(services.skillStore)
            sendSkills()
        } catch {
            CtrlLogger.shared.error("skills", "Failed to \(action) '\(name)': \(error)")
            sendSkills(problems: ["Failed to \(action) '\(name)': \(error)"])
        }
    }

    // MARK: - Files

    func open(_ file: HostFile) {
        let skills = services.skillStore
        switch file {
        case .skillsFolder:
            let folder = skills.resolvedRootDirectory
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            } catch {
                CtrlLogger.shared.error("skills", "Failed to create \(folder.path): \(error)")
            }
            services.openFile(folder)
        case .skill(let name, let pending):
            let known = pending ? skills.listPendingSkills().map(\.document.metadata) : skills.loadZone1Context().allSkills
            guard let path = known.first(where: { $0.name == name })?.filePath, !path.isEmpty else {
                CtrlLogger.shared.warn("skills", "No file for skill '\(name)'")
                return
            }
            services.openFile(URL(fileURLWithPath: path))
        case .repliesLog:
            let url = services.replyLog.fileURL
            if !FileManager.default.fileExists(atPath: url.path) {
                do {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data("# ctrl Replies Log\n\n".utf8).write(to: url)
                } catch {
                    CtrlLogger.shared.error("replies", "Failed to create \(url.path): \(error)")
                }
            }
            services.openFile(url)
        }
    }
}
