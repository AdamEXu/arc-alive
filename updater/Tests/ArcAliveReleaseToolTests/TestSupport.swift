import Foundation
import Testing

enum ReleaseTestSupportError: Error {
    case missingValue(String)
}

func releaseTemporaryDirectory(_ name: String) throws -> URL {
    let base = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
    let url = base.appendingPathComponent("arc-alive-release-tests-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

func releaseSymlinkedWorkspace(_ root: URL) throws -> URL {
    let real = root.appendingPathComponent("real", isDirectory: true)
    let link = root.appendingPathComponent("link", isDirectory: true)
    try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
    return link
}

func releaseExpectEqual<T: Equatable>(_ lhs: @autoclosure () -> T, _ rhs: @autoclosure () -> T, file: StaticString = #filePath, line: UInt = #line) {
    if lhs() != rhs() {
        Issue.record("expected equality, got \(lhs()) and \(rhs()) file \(file) line \(line)")
    }
}

func releaseExpectTrue(_ value: @autoclosure () -> Bool, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    if !value() {
        Issue.record("expected true. \(message()) file \(file) line \(line)")
    }
}

func releaseExpectThrows<T>(_ expression: @autoclosure () throws -> T, file: StaticString = #filePath, line: UInt = #line, errorHandler: (Error) -> Void = { _ in }) {
    do {
        _ = try expression()
        Issue.record("expected an error file \(file) line \(line)")
    } catch {
        errorHandler(error)
    }
}

func releaseRequire<T>(_ expression: @autoclosure () throws -> T?, file: StaticString = #filePath, line: UInt = #line) throws -> T {
    guard let value = try expression() else {
        throw ReleaseTestSupportError.missingValue("unexpected nil file \(file) line \(line)")
    }
    return value
}

func jsonObject(at url: URL) throws -> [String: Any] {
    try releaseRequire(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
}
