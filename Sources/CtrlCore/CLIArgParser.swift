import Foundation

/// Safe, prefix-only CLI option parser.
/// Stops parsing flags at `--` OR at the first positional argument, so flags appearing inside
/// user prompt text (e.g. `ctrl ask "check --live status"`) are NEVER misinterpreted as CLI flags.
public struct ParsedCLIArgs: Equatable, Sendable {
    public var flags: Set<String>
    public var options: [String: String]
    public var positionals: [String]

    public init(flags: Set<String> = [], options: [String: String] = [:], positionals: [String] = []) {
        self.flags = flags
        self.options = options
        self.positionals = positionals
    }

    public func hasFlag(_ name: String) -> Bool { flags.contains(name) }
    public func option(_ name: String) -> String? { options[name] }

    public static func parse(
        _ args: [String],
        booleanFlags: Set<String>,
        valueFlags: Set<String>
    ) throws -> ParsedCLIArgs {
        var flags = Set<String>()
        var options: [String: String] = [:]
        var positionals: [String] = []

        var i = 0
        var parsingOptions = true
        while i < args.count {
            let arg = args[i]
            if parsingOptions {
                if arg == "--" {
                    parsingOptions = false
                    i += 1
                    continue
                }
                if booleanFlags.contains(arg) {
                    flags.insert(arg)
                    i += 1
                    continue
                }
                if valueFlags.contains(arg) {
                    guard i + 1 < args.count else {
                        throw CLIParseError.missingValue(arg)
                    }
                    options[arg] = args[i + 1]
                    i += 2
                    continue
                }
                if arg.hasPrefix("-") {
                    throw CLIParseError.unknownFlag(arg)
                }
                // First non-flag token ends option parsing so later tokens stay positional text!
                parsingOptions = false
            }
            positionals.append(arg)
            i += 1
        }
        return ParsedCLIArgs(flags: flags, options: options, positionals: positionals)
    }

    /// Safely parses and clamps an integer limit so huge values can never overflow downstream arithmetic.
    public static func clampedLimit(_ raw: String?, default defaultValue: Int, min minVal: Int = 1, max maxVal: Int = 150) -> Int {
        guard let raw, let parsed = Int(raw) else { return defaultValue }
        return Swift.min(Swift.max(parsed, minVal), maxVal)
    }
}

public extension HostSettings {
    /// Points at another server. The protocol and thinking style follow a known provider; when they came with the
    /// provider being left, they return to the defaults instead of being applied to a server they do not fit.
    mutating func connect(to url: URL) {
        let previous = APIProviderPreset.matching(serverBaseURL)
        serverBaseURL = url
        let next = APIProviderPreset.matching(url)
        guard next != previous else { return }
        if let next {
            apiProtocol = next.apiProtocol
            thinkingParameterStyle = next.thinkingParameterStyle
        } else if let previous {
            if apiProtocol == previous.apiProtocol { apiProtocol = .openAICompatible }
            if thinkingParameterStyle == previous.thinkingParameterStyle { thinkingParameterStyle = .auto }
        }
    }

    /// Applies the `--url`, `--protocol` and `--model` options shared by the commands that talk to a model.
    mutating func apply(url rawURL: String?, apiProtocol chosen: APIProtocol?, model: String?) throws {
        if let rawURL {
            guard let url = URL(string: rawURL), APIEndpointAuth.origin(url) != nil else {
                throw CLIParseError.invalidURL(rawURL)
            }
            connect(to: url)
        }
        if let chosen, chosen != apiProtocol {
            if rawURL == nil {
                guard serverBaseURL == Ctrl.defaultServerURL, let provider = APIProviderPreset.all.first(where: { $0.apiProtocol == chosen }) else {
                    throw CLIParseError.protocolNeedsURL(chosen, saved: serverBaseURL)
                }
                serverBaseURL = provider.baseURL
            }
            apiProtocol = chosen
        }
        if let model { modelID = model }
    }
}

public enum CLIParseError: Error, Equatable, CustomStringConvertible, Sendable {
    case missingValue(String)
    case unknownFlag(String)
    case unexpectedArgument(String)
    case invalidURL(String)
    case protocolNeedsURL(APIProtocol, saved: URL)

    public var description: String {
        switch self {
        case .missingValue(let flag): return "Missing value for option '\(flag)'"
        case .unknownFlag(let flag): return "Unknown option '\(flag)'"
        case .unexpectedArgument(let arg): return "Unexpected argument '\(arg)'"
        case .invalidURL(let raw): return "'\(raw)' is not an http:// or https:// URL"
        case .protocolNeedsURL(let proto, let saved):
            return "--protocol \(proto.rawValue) needs --url: the saved server \(saved.absoluteString) uses another protocol"
        }
    }
}
