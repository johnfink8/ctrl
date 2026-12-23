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

public enum CLIParseError: Error, Equatable, CustomStringConvertible, Sendable {
    case missingValue(String)
    case unknownFlag(String)

    public var description: String {
        switch self {
        case .missingValue(let flag): return "Missing value for option '\(flag)'"
        case .unknownFlag(let flag): return "Unknown option '\(flag)'"
        }
    }
}
