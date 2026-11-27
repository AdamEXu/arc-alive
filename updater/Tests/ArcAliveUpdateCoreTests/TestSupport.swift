import Foundation
import Testing

enum TestSupportError: Error, CustomStringConvertible {
    case missingValue(String)

    var description: String {
        switch self {
        case .missingValue(let message): message
        }
    }
}

func expectEqual<T: Equatable>(
    _ lhs: @autoclosure () -> T,
    _ rhs: @autoclosure () -> T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    let left = lhs()
    let right = rhs()
    if left != right {
        Issue.record("expected equality, got \(left) and \(right). \(message()) file \(file) line \(line)")
    }
}

func expectNotEqual<T: Equatable>(
    _ lhs: @autoclosure () -> T,
    _ rhs: @autoclosure () -> T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    if lhs() == rhs() {
        Issue.record("expected inequality. \(message()) file \(file) line \(line)")
    }
}

func expectNoThrow<T>(
    _ expression: @autoclosure () throws -> T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line
) {
    do {
        _ = try expression()
    } catch {
        Issue.record("unexpected error \(error). \(message()) file \(file) line \(line)")
    }
}

func expectThrowsError<T>(
    _ expression: @autoclosure () throws -> T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    errorHandler: (Error) -> Void = { _ in }
) {
    do {
        _ = try expression()
        Issue.record("expected an error. \(message()) file \(file) line \(line)")
    } catch {
        errorHandler(error)
    }
}

func requireUnwrapped<T>(
    _ expression: @autoclosure () throws -> T?,
    _ message: @autoclosure () -> String = "unexpected nil",
    file: StaticString = #filePath,
    line: UInt = #line
) throws -> T {
    guard let value = try expression() else {
        throw TestSupportError.missingValue("\(message()) file \(file) line \(line)")
    }
    return value
}

func recordFailure(_ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    Issue.record("\(message) file \(file) line \(line)")
}

func manifestWithReleaseFields(_ manifest: [String: Any], _ fields: [String: Any]) throws -> [String: Any] {
    var copy = manifest
    var release = try requireUnwrapped(copy["release"] as? [String: Any])
    for (key, value) in fields {
        release[key] = value
    }
    copy["release"] = release
    return copy
}
