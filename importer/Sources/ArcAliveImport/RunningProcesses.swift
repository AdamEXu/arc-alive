import Darwin
import Foundation

public protocol ProcessChecker {
    /// Executable paths of running processes started from the app bundle's
    /// own executables or frameworks (the browser and its Chromium helpers),
    /// not from login items or other agents shipped inside the bundle.
    func running(app bundleName: String) -> [String]
}

public struct SystemProcessChecker: ProcessChecker {
    public init() {}

    public func running(app bundleName: String) -> [String] {
        let markers = ["/\(bundleName)/Contents/MacOS/", "/\(bundleName)/Contents/Frameworks/"]
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(capacity) + 64)
        let count = pids.withUnsafeMutableBufferPointer { proc_listallpids($0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.size)) }
        guard count > 0 else { return [] }
        var matches: [String] = []
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        for pid in pids.prefix(Int(count)) where pid > 0 {
            let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            guard length > 0 else { continue }
            let path = String(cString: buffer)
            if markers.contains(where: path.contains) { matches.append(path) }
        }
        return matches
    }
}

public struct NoProcessChecker: ProcessChecker {
    public init() {}
    public func running(app bundleName: String) -> [String] { [] }
}

extension ProcessChecker {
    /// Helpers can outlive the main process by a few seconds after quitting.
    func waitUntilGone(app bundleName: String, timeout: TimeInterval) -> [String] {
        let deadline = Date().addingTimeInterval(timeout)
        var remaining = running(app: bundleName)
        while !remaining.isEmpty && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.5)
            remaining = running(app: bundleName)
        }
        return remaining
    }
}
