import Foundation

public enum ReleaseToolError: Error, Equatable, CustomStringConvertible {
    case usage(String)
    case invalidInput(String)
    case missingFile(String)
    case refusal(String)
    case processFailed(path: String, status: Int32, stderr: String)

    public var description: String {
        switch self {
        case .usage(let message): message
        case .invalidInput(let message): "invalid input: \(message)"
        case .missingFile(let path): "missing file: \(path)"
        case .refusal(let message): "refused: \(message)"
        case .processFailed(let path, let status, let stderr):
            "\(path) failed with status \(status): \(stderr)"
        }
    }
}
