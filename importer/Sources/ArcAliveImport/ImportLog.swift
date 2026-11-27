import Foundation

/// Appends timestamped lines to the installer's log. Never given secrets.
public final class ImportLog {
    private let handle: FileHandle?
    private let formatter: DateFormatter
    public private(set) var lines: [String] = []

    public init(path: String?) {
        formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        if let path {
            if !FileManager.default.fileExists(atPath: path) {
                FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            handle = FileHandle(forWritingAtPath: path)
            _ = try? handle?.seekToEnd()
        } else {
            handle = nil
        }
    }

    public func log(_ message: String) {
        lines.append(message)
        let line = "\(formatter.string(from: Date())) import: \(message)\n"
        if let handle {
            handle.write(Data(line.utf8))
        } else {
            FileHandle.standardError.write(Data(line.utf8))
        }
    }
}
