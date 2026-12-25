import Foundation

/// Resolves app names, files, plain folders, and validated web/mailto links.
/// Pure and testable without touching the real filesystem.
public enum OpenTarget: Equatable, Sendable, CustomStringConvertible {
    case folder(path: String)
    case app(path: String)
    case file(path: String, app: String)
    case link(url: URL)

    public var description: String {
        switch self {
        case .folder(let path), .app(let path): path
        case .file(let path, let app): "\(path) in \((app as NSString).lastPathComponent)"
        case .link(let url): url.absoluteString
        }
    }

    public enum LinkError: String, Error, Sendable {
        case scheme = "open_scheme_refused"
        case invalid = "open_invalid_url"
    }

    /// Validates a URL string (`http`, `https`, `mailto` only). Returns `nil` if input has no URL scheme.
    public static func linkURL(_ name: String) throws -> URL? {
        let text = name.trimmingCharacters(in: .whitespaces)
        guard text.range(of: #"^[a-zA-Z][a-zA-Z0-9+.-]*:"#, options: .regularExpression) != nil else { return nil }
        let scheme = text.prefix { $0 != ":" }.lowercased()
        guard ["http", "https", "mailto"].contains(scheme) else { throw LinkError.scheme }
        guard text.count <= 2048, !text.contains("\\"),
              let decoded = text.removingPercentEncoding,
              decoded.rangeOfCharacter(from: .controlCharacters) == nil,
              let url = URL(string: text, encodingInvalidCharacters: false),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil else { throw LinkError.invalid }
        if scheme == "mailto" {
            guard parts.host == nil, parts.fragment == nil,
                  parts.percentEncodedPath.range(of: #"^[^@/:,;?&%]+@[\w.-]+$"#, options: .regularExpression) != nil,
                  (parts.queryItems ?? []).allSatisfy({ ["subject", "body"].contains($0.name.lowercased()) && $0.value != nil })
            else { throw LinkError.invalid }
        } else {
            guard let host = parts.percentEncodedHost, !host.isEmpty, !host.contains("%"),
                  parts.port.map({ (1...65535).contains($0) }) ?? true else { throw LinkError.invalid }
        }
        return url
    }

    public static let folders: [String: String] = [
        "home": "", "home folder": "", "desktop": "Desktop", "documents": "Documents", "downloads": "Downloads",
        "pictures": "Pictures", "music": "Music", "movies": "Movies", "public": "Public",
        "applications": "/Applications",
    ]

    public static func appDirectories(home: String) -> [String] {
        [
            "/Applications",
            "/Applications/Utilities",
            "/System/Applications",
            "/System/Applications/Utilities",
            home + "/Applications",
        ]
    }

    public static func resolve(
        _ name: String,
        home: String,
        isFolder: (String) -> Bool,
        list: (String) -> [String]
    ) -> OpenTarget? {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, !n.contains("\0") else { return nil }
        if n.hasPrefix("/") || n == "~" || n.hasPrefix("~/") {
            let raw = n.hasPrefix("~") ? home + n.dropFirst() : n
            let path = (raw as NSString).standardizingPath
            return isFolder(path) ? .folder(path: path) : nil
        }
        let low = n.lowercased()
        if let sub = folders[low] {
            let path = sub.hasPrefix("/") ? sub : sub.isEmpty ? home : home + "/" + sub
            if isFolder(path) { return .folder(path: path) }
        }
        guard !n.contains("/") else { return nil }
        let want = low.hasSuffix(".app") ? low : low + ".app"
        for dir in appDirectories(home: home) {
            if let hit = list(dir).first(where: { $0.lowercased() == want }) {
                return .app(path: dir + "/" + hit)
            }
        }
        return nil
    }
}
