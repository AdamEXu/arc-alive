import Foundation

public enum ImportError: Error, CustomStringConvertible, Equatable {
    case keyDerivation(String)
    case database(String)
    case wrongKey(String)
    case sourceMissing(String)
    case sourceRunning(String)
    case targetRunning(String)
    case keychain(String, OSStatus)
    case keychainDenied(String)
    case labelKeyNotFound(String)
    case invalidSource(String)
    case validation(String)
    case fileSystem(String)
    case restoreFailed(String)
    case busy(String)
    case usage(String)

    public var description: String {
        switch self {
        case .keyDerivation(let m): return "key derivation: \(m)"
        case .database(let m): return "database: \(m)"
        case .wrongKey(let p): return "the derived key does not open \(p)"
        case .sourceMissing(let m): return "source missing: \(m)"
        case .sourceRunning(let m): return "source browser still running: \(m)"
        case .targetRunning(let m): return "Arc still running: \(m)"
        case .keychain(let m, let s): return "keychain: \(m) (\(s))"
        case .keychainDenied(let m): return "keychain access denied: \(m)"
        case .labelKeyNotFound(let m): return "database label key not found: \(m)"
        case .invalidSource(let m): return "unexpected source data: \(m)"
        case .validation(let m): return "validation failed: \(m)"
        case .fileSystem(let m): return "file system: \(m)"
        case .restoreFailed(let m): return "the earlier Arc profile could not be put back yet: \(m)"
        case .busy(let m): return m
        case .usage(let m): return m
        }
    }

    /// Exit status for the command line tool.
    public var exitCode: Int32 {
        switch self {
        case .usage: return 2
        case .sourceRunning, .targetRunning: return 3
        case .keychainDenied: return 4
        case .sourceMissing, .labelKeyNotFound, .wrongKey, .invalidSource: return 5
        case .restoreFailed: return 6
        default: return 1
        }
    }
}
