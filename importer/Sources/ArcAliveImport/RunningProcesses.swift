import Darwin
import Foundation

public protocol ProcessChecker {
    /// Executable paths of running processes that contain `marker`.
    func running(matching marker: String) -> [String]
}

public struct SystemProcessChecker: ProcessChecker {
    public init() {}

    public func running(matching marker: String) -> [String] {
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
            if path.contains(marker) { matches.append(path) }
        }
        return matches
    }
}

public struct NoProcessChecker: ProcessChecker {
    public init() {}
    public func running(matching marker: String) -> [String] { [] }
}

extension ProcessChecker {
    /// Helpers can outlive the main process by a few seconds after quitting.
    func waitUntilGone(_ marker: String, timeout: TimeInterval) -> [String] {
        let deadline = Date().addingTimeInterval(timeout)
        var remaining = running(matching: marker)
        while !remaining.isEmpty && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.5)
            remaining = running(matching: marker)
        }
        return remaining
    }
}
