import CtrlCore
import Foundation

/// Exact application name matching across installed `.app` bundles (including localized names).
public enum ApplicationNames {
    public enum Match: Equatable, Sendable { case identity, localized }

    public static func match(_ query: String, url: URL) -> Match? {
        func equal(_ candidate: String?) -> Bool {
            candidate?.caseInsensitiveCompare(query) == .orderedSame
        }
        if equal(url.lastPathComponent) || equal(url.deletingPathExtension().lastPathComponent) {
            return .identity
        }
        guard let bundle = Bundle(url: url) else { return nil }
        if equal(bundle.bundleIdentifier) { return .identity }
        let keys = ["CFBundleDisplayName", "CFBundleName"]
        if keys.contains(where: { equal(bundle.infoDictionary?[$0] as? String) }) { return .identity }
        for key in keys {
            for tag in bundle.localizations where tag != "Base" {
                let value = bundle.localizedString(
                    forKey: key,
                    value: nil,
                    table: "InfoPlist",
                    localizations: [Locale.Language(identifier: tag)]
                )
                if value != key, equal(value) { return .localized }
            }
        }
        return nil
    }

    public static func installed(
        _ name: String,
        directories: [String] = OpenTarget.appDirectories(
            home: FileManager.default.homeDirectoryForCurrentUser.path
        )
    ) -> OpenTarget? {
        let fm = FileManager.default
        let query = name.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty, !query.contains("/"), !query.hasPrefix("~") else { return nil }
        var identity: [URL] = []
        var localized: [URL] = []
        for dir in directories {
            let urls = (try? fm.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: nil)) ?? []
            for url in urls where url.pathExtension.lowercased() == "app" {
                switch match(query, url: url) {
                case .identity?: identity.append(url)
                case .localized?: localized.append(url)
                case nil: break
                }
            }
        }
        let hits = identity.isEmpty ? localized : identity
        guard hits.count == 1, let url = hits.first else { return nil }
        return .app(path: url.path)
    }
}
