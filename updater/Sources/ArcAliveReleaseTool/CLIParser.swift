import Foundation

public struct CLIOptions {
    public var positional: [String] = []
    public var values: [String: [String]] = [:]
    public var flags: Set<String> = []

    public func value(_ name: String) -> String? {
        values[name]?.last
    }

    public func allValues(_ name: String) -> [String] {
        values[name] ?? []
    }

    public func required(_ name: String) throws -> String {
        guard let value = value(name) else {
            throw ReleaseToolError.usage("missing required option --\(name)")
        }
        return value
    }

    public func requiredURL(_ name: String) throws -> URL {
        URL(fileURLWithPath: try required(name))
    }

    public func url(_ name: String) -> URL? {
        value(name).map { URL(fileURLWithPath: $0) }
    }

    public func uint64(_ name: String) throws -> UInt64? {
        guard let text = value(name) else { return nil }
        guard let value = UInt64(text), value > 0 else {
            throw ReleaseToolError.invalidInput("--\(name) must be a positive integer")
        }
        return value
    }

    public func requiredUInt64(_ name: String) throws -> UInt64 {
        guard let value = try uint64(name) else {
            throw ReleaseToolError.usage("missing required option --\(name)")
        }
        return value
    }

    public func int(_ name: String) throws -> Int? {
        guard let text = value(name) else { return nil }
        guard let value = Int(text) else {
            throw ReleaseToolError.invalidInput("--\(name) must be an integer")
        }
        return value
    }

    public func uint64List(_ name: String) throws -> [UInt64] {
        var result: [UInt64] = []
        for item in allValues(name) {
            for part in item.split(separator: ",") {
                guard let value = UInt64(part), value > 0 else {
                    throw ReleaseToolError.invalidInput("--\(name) must contain positive integers")
                }
                result.append(value)
            }
        }
        return result
    }

    public func stringList(_ name: String) -> [String] {
        allValues(name).flatMap { item in
            item.split(separator: ",").map { String($0) }.filter { !$0.isEmpty }
        }
    }
}

public enum CLIParser {
    public static func parse(
        _ arguments: [String],
        valueOptions: Set<String>,
        flagOptions: Set<String> = []
    ) throws -> CLIOptions {
        var result = CLIOptions()
        var index = 0
        while index < arguments.count {
            let argument = arguments[index]
            guard argument.hasPrefix("--") else {
                result.positional.append(argument)
                index += 1
                continue
            }
            let stripped = String(argument.dropFirst(2))
            let parts = stripped.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = String(parts[0])
            if flagOptions.contains(name) {
                guard parts.count == 1 else {
                    throw ReleaseToolError.usage("--\(name) does not take a value")
                }
                result.flags.insert(name)
                index += 1
                continue
            }
            guard valueOptions.contains(name) else {
                throw ReleaseToolError.usage("unknown option --\(name)")
            }
            let value: String
            if parts.count == 2 {
                value = String(parts[1])
                index += 1
            } else {
                guard index + 1 < arguments.count else {
                    throw ReleaseToolError.usage("missing value for --\(name)")
                }
                value = arguments[index + 1]
                index += 2
            }
            result.values[name, default: []].append(value)
        }
        return result
    }

    public static func requireNoPositional(_ options: CLIOptions) throws {
        guard options.positional.isEmpty else {
            throw ReleaseToolError.usage("unexpected positional arguments: \(options.positional.joined(separator: " "))")
        }
    }
}
