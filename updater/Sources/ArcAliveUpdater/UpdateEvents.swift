import Foundation

public final class UpdateEventEmitter {
    private let writeLine: (String) -> Void

    public init(writeLine: @escaping (String) -> Void) {
        self.writeLine = writeLine
    }

    public func emit(_ event: String, fields: [String: Any] = [:]) {
        var object = fields
        object["schema"] = 1
        object["event"] = event
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else { return }
        writeLine(line)
    }
}

final class DownloadProgressReporter {
    private let lock = NSLock()
    private let emitter: UpdateEventEmitter?
    private let totalBytes: UInt64
    private var bytesByAsset: [Int: UInt64]
    private var lastEmission = Date.distantPast

    init(emitter: UpdateEventEmitter?, totalBytes: UInt64, initialBytes: [Int: UInt64]) {
        self.emitter = emitter
        self.totalBytes = totalBytes
        bytesByAsset = initialBytes
    }

    var resumedBytes: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return bytesByAsset.values.reduce(0, +)
    }

    func update(assetIndex: Int, bytes: UInt64) {
        lock.lock()
        bytesByAsset[assetIndex] = bytes
        let received = bytesByAsset.values.reduce(0, +)
        let now = Date()
        let complete = received >= totalBytes
        guard complete || now.timeIntervalSince(lastEmission) >= 0.1 else {
            lock.unlock()
            return
        }
        lastEmission = now
        lock.unlock()
        emitter?.emit("download_progress", fields: ["received_bytes": received])
    }
}

public final class CancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    public init() {}

    public func cancel() {
        lock.lock()
        value = true
        lock.unlock()
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
