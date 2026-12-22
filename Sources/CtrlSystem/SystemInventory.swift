import AppKit
import CtrlCore
import Foundation

/// Compact machine snapshot frozen into cached Zone 1 at session/thread start.
public struct SystemInventory: Codable, Equatable, Sendable {
    public var osVersion: String
    public var hostName: String
    public var displays: [DisplayGeometry]
    public var installedApps: [String]
    public var projects: [String]
    public var defaultBrowser: String?

    public init(
        osVersion: String,
        hostName: String,
        displays: [DisplayGeometry],
        installedApps: [String],
        projects: [String],
        defaultBrowser: String?
    ) {
        self.osVersion = osVersion
        self.hostName = hostName
        self.displays = displays
        self.installedApps = installedApps
        self.projects = projects
        self.defaultBrowser = defaultBrowser
    }

    /// Collects a fast, read-only local machine snapshot (~5 ms).
    public static func capture() -> SystemInventory {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let osVer = ProcessInfo.processInfo.operatingSystemVersionString
        let host = ProcessInfo.processInfo.hostName

        var appSet = Set<String>()
        for dir in ["/Applications", home + "/Applications"] {
            let entries = (try? fm.contentsOfDirectory(atPath: dir)) ?? []
            for name in entries where name.hasSuffix(".app") {
                appSet.insert(String(name.dropLast(4)))
            }
        }
        let installedApps = appSet.sorted()

        let projectsDir = home + "/projects"
        let projects = ((try? fm.contentsOfDirectory(atPath: projectsDir)) ?? [])
            .filter { !$0.hasPrefix(".") }
            .sorted()

        var browserName: String?
        if let probeURL = URL(string: "https://example.com"),
           let appURL = NSWorkspace.shared.urlForApplication(toOpen: probeURL) {
            browserName = appURL.deletingPathExtension().lastPathComponent
        }

        return SystemInventory(
            osVersion: osVer,
            hostName: host,
            displays: Displays.all(),
            installedApps: installedApps,
            projects: projects,
            defaultBrowser: browserName
        )
    }

    /// Concise prompt block for cached Zone 1 (~120–250 tokens).
    public func formattedPromptBlock() -> String {
        let dispDesc = displays.map {
            "\(Int($0.widthPt))x\(Int($0.heightPt))pt@\($0.scale)x"
        }.joined(separator: ", ")
        var lines: [String] = [
            "Machine inventory:",
            "- macOS: \(osVersion) (\(hostName))",
            "- Displays: \(dispDesc.isEmpty ? "unknown" : dispDesc)",
        ]
        if let browser = defaultBrowser {
            lines.append("- Default browser: \(browser)")
        }
        if !projects.isEmpty {
            lines.append("- ~/projects: \(projects.prefix(30).joined(separator: ", "))")
        }
        if !installedApps.isEmpty {
            lines.append("- Installed apps (/Applications): \(installedApps.prefix(40).joined(separator: ", "))")
        }
        return lines.joined(separator: "\n")
    }
}
