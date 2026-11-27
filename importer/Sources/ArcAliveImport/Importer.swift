import Foundation

/// One per source browser. Dia is the first; other Arc-like browsers add a
/// reader and reuse the Arc writer unchanged.
public protocol SourceReader: AnyObject {
    var displayName: String { get }
    /// The browser's app bundle name, to find its running processes.
    var appBundleName: String { get }
    func read() throws -> MigrationSnapshot
    /// The source's Chromium Safe Storage secret, available after `read`.
    var sourceSecret: Data? { get }
}

public struct ImportOutcome {
    public var snapshot: MigrationSnapshot
    public var result: ArcWriter.Result
}

public final class Importer {
    public typealias Notice = (String) -> Void

    private let reader: SourceReader
    private let writer: ArcWriter
    private let processes: ProcessChecker
    private let log: ImportLog
    private let notice: Notice
    private let helperGrace: TimeInterval

    public init(reader: SourceReader, writer: ArcWriter, processes: ProcessChecker, log: ImportLog,
                helperGrace: TimeInterval = 30, notice: @escaping Notice) {
        self.reader = reader
        self.writer = writer
        self.processes = processes
        self.log = log
        self.helperGrace = helperGrace
        self.notice = notice
    }

    public func run(workDirectory: URL) throws -> ImportOutcome {
        let still = processes.waitUntilGone(app: reader.appBundleName, timeout: helperGrace)
        guard still.isEmpty else { throw ImportError.sourceRunning(still.joined(separator: ", ")) }
        try writer.recoverInterrupted()

        notice("If macOS asks for your password, it is to read \(reader.displayName)'s saved logins: enter it and choose Allow.")
        let snapshot = try reader.read()
        log.log("read \(snapshot.profiles.count) profiles, \(snapshot.workspaceCount) spaces, \(snapshot.tabCount) tabs")
        for line in snapshot.skipped.summaryLines() { log.log(line) }
        for item in snapshot.skipped {
            log.log("skipped \(item.kind.rawValue)\(item.profile.map { " in \($0)" } ?? "")\(item.workspace.map { "/\($0)" } ?? ""): \(item.detail)")
        }
        guard var secret = reader.sourceSecret else { throw ImportError.sourceMissing("no Safe Storage secret") }
        defer { KeyDerivation.wipe(&secret) }

        let again = processes.running(app: reader.appBundleName)
        guard again.isEmpty else { throw ImportError.sourceRunning(again.joined(separator: ", ")) }
        notice("If macOS asks again, it is to give those logins to Arc: enter your password and choose Allow.")
        let result = try writer.write(snapshot, sourceSecret: secret, workDirectory: workDirectory)
        for line in result.skipped.summaryLines() { log.log(line) }
        for item in result.skipped { log.log("skipped \(item.kind.rawValue) in \(item.profile ?? "?"): \(item.detail)") }
        log.log("import complete; earlier Arc profile kept at \(result.record.aside ?? "none") until Arc opens with the imported data")
        return ImportOutcome(snapshot: snapshot, result: result)
    }
}
