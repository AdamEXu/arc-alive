@testable import ArcAliveImport
import Foundation
import Testing

/// Runs the built `arc-alive-import` (TESTING build) against a fake home, a
/// fake Dia, and a temporary keychain reached only by its explicit path.
/// The login keychain and the keychain search list are never used.
@Suite(.serialized)
struct EndToEndTests {
    struct ProcessResult {
        var status: Int32
        var stdout: String
        var stderr: String
    }

    @discardableResult
    static func run(_ executable: String, _ arguments: [String]) throws -> ProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        let stdout = out.fileHandleForReading.readDataToEndOfFile()
        let stderr = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return ProcessResult(status: process.terminationStatus, stdout: String(decoding: stdout, as: UTF8.self), stderr: String(decoding: stderr, as: UTF8.self))
    }

    static var importer: String {
        Bundle.module.bundleURL.deletingLastPathComponent().appendingPathComponent("arc-alive-import").path
    }

    final class TemporaryKeychain {
        let path: String
        init(directory: URL) throws {
            path = directory.appendingPathComponent("import-test.keychain-db").path
            for arguments in [["create-keychain", "-p", "import-test", path], ["unlock-keychain", "-p", "import-test", path]] {
                let result = try EndToEndTests.run("/usr/bin/security", arguments)
                guard result.status == 0 else { throw TestFailure(description: "security \(arguments[0]): \(result.stderr)") }
            }
        }

        func add(service: String, account: String, secret: String) throws {
            let result = try EndToEndTests.run("/usr/bin/security", ["add-generic-password", "-A", "-s", service, "-a", account, "-w", secret, path])
            guard result.status == 0 else { throw TestFailure(description: "add \(service): \(result.stderr)") }
        }

        func read(service: String) throws -> String {
            let result = try EndToEndTests.run("/usr/bin/security", ["find-generic-password", "-s", service, "-w", path])
            guard result.status == 0 else { throw TestFailure(description: "find \(service): \(result.stderr)") }
            return result.stdout.trimmingCharacters(in: .newlines)
        }

        deinit { _ = try? EndToEndTests.run("/usr/bin/security", ["delete-keychain", path]) }
    }

    static func searchList() throws -> String {
        try run("/usr/bin/security", ["list-keychains", "-d", "user"]).stdout
    }

    @Test func importsIntoSandboxedHome() throws {
        #expect(FileManager.default.isExecutableFile(atPath: Self.importer), "build arc-alive-import with -DTESTING first")
        let searchListBefore = try Self.searchList()
        let dir = try TempDirectory("arc-alive-import-e2e")
        let home = dir.url.appendingPathComponent("home")
        _ = try SyntheticDia.makeUserData(home: home)
        let app = dir.url.appendingPathComponent("Dia.app")
        try SyntheticDia.makeApp(at: app)
        let paths = ArcWriter.Paths(home: home)
        try FileManager.default.createDirectory(at: paths.profile.appendingPathComponent("User Data/Default"), withIntermediateDirectories: true)
        try Data("old cookies".utf8).write(to: paths.profile.appendingPathComponent("User Data/Default/Cookies"))
        try Data(#"{"session":{"user":{"id":"local-uid"}}}"#.utf8).write(to: paths.profile.appendingPathComponent("StorableAuthState.json"))

        let keychain = try TemporaryKeychain(directory: dir.url)
        try keychain.add(service: "Dia Safe Storage", account: "Dia", secret: String(decoding: Fake.safeStorageSecret, as: UTF8.self))
        try keychain.add(service: "Arc Safe Storage", account: "Arc", secret: String(decoding: Fake.oldArcSecret, as: UTF8.self))
        let log = dir.url.appendingPathComponent("install.log")

        #expect(try Self.run(Self.importer, ["detect", "--home", home.path]).status == 0)
        let result = try Self.run(Self.importer, [
            "dia", "--home", home.path, "--log-file", log.path, "--dia-app", app.path, "--arc-app", dir.url.appendingPathComponent("none").path,
            "--test-keychain", keychain.path, "--test-skip-process-check", "--test-no-ui"
        ])
        let logText = (try? String(contentsOf: log, encoding: .utf8)) ?? ""
        #expect(result.status == 0, "importer failed: \(result.stderr)\n\(logText)")
        #expect(result.stdout.isEmpty)

        let sidebar = try String(contentsOf: paths.profile.appendingPathComponent("StorableSidebar.json"), encoding: .utf8)
        for url in ["https://github.com/", "https://example.com/docs", "https://left.example/", "https://side.example/", "https://grouped.example/"] {
            #expect(sidebar.contains(url.replacingOccurrences(of: "/", with: "\\/")) || sidebar.contains(url), "missing \(url)")
        }
        #expect(!sidebar.contains("deleted.example"))
        #expect(try String(contentsOf: paths.profile.appendingPathComponent("User Data/Default/Bookmarks"), encoding: .utf8) == "synthetic Bookmarks")
        #expect(!FileManager.default.fileExists(atPath: paths.profile.appendingPathComponent("User Data/Default/tabs.db").path))
        #expect(!FileManager.default.fileExists(atPath: paths.profile.appendingPathComponent("User Data/Default/Cookies").path))
        #expect(try String(contentsOf: paths.profile.appendingPathComponent("StorableAuthState.json"), encoding: .utf8).contains("local-uid"))
        #expect(try keychain.read(service: "Arc Safe Storage") == String(decoding: Fake.safeStorageSecret, as: UTF8.self))
        #expect(try keychain.read(service: "Dia Safe Storage") == String(decoding: Fake.safeStorageSecret, as: UTF8.self))

        let record = try #require(ImportRecord.load(from: paths.record))
        #expect(record.state == .imported)
        let aside = try #require(record.aside)
        #expect(FileManager.default.fileExists(atPath: aside + "/User Data/Default/Cookies"))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: paths.support.path).filter { $0.hasPrefix("import.") }
        #expect(leftovers.isEmpty, "work folder left behind: \(leftovers)")

        for expected in ["chats", "skipped 1 tasks", "skipped 1 AI sessions", "skipped 1 live folders", "skipped 1 link rules",
                         "skipped 1 temporary sign-in profiles", "database key source found in Dia", "import complete"] {
            #expect(logText.contains(expected), "log lacks \(expected)")
        }
        let rootKey = try KeyDerivation.oscryptKey(safeStorageSecret: Fake.safeStorageSecret)
        let tabsKey = try KeyDerivation.databaseKey(rootKey: rootKey, label: "profile/Default/tabs", labelKey: Fake.labelKey)
        for secret in [Fake.safeStorageSecret, Fake.labelKey.base64EncodedString().data(using: .utf8)!, rootKey.hexString.data(using: .utf8)!, tabsKey.hexString.data(using: .utf8)!] {
            #expect(!logText.contains(String(decoding: secret, as: UTF8.self)), "log contains secret material")
        }

        let status = try Self.run(Self.importer, ["status", "--home", home.path])
        #expect(status.stdout.contains("\"state\" : \"imported\""))
        let restored = try Self.run(Self.importer, ["restore", "--home", home.path, "--log-file", log.path, "--test-skip-process-check"])
        #expect(restored.status == 0)
        #expect(restored.stdout.contains("saved passwords and sign-ins may not work"))
        #expect(try String(contentsOf: paths.profile.appendingPathComponent("User Data/Default/Cookies"), encoding: .utf8) == "old cookies")
        #expect(!FileManager.default.fileExists(atPath: paths.record.path))
        #expect(try Self.searchList() == searchListBefore)
    }

    @Test func deniedKeychainLeavesArcUntouched() throws {
        let dir = try TempDirectory("arc-alive-import-e2e")
        let home = dir.url.appendingPathComponent("home")
        _ = try SyntheticDia.makeUserData(home: home)
        let paths = ArcWriter.Paths(home: home)
        try FileManager.default.createDirectory(at: paths.profile.appendingPathComponent("User Data/Default"), withIntermediateDirectories: true)
        try Data("old cookies".utf8).write(to: paths.profile.appendingPathComponent("User Data/Default/Cookies"))
        let keychain = try TemporaryKeychain(directory: dir.url)
        let restricted = try Self.run("/usr/bin/security", ["add-generic-password", "-T", "/usr/bin/true", "-s", "Dia Safe Storage", "-a", "Dia",
                                                            "-w", "fake-safe-storage-secret", keychain.path])
        #expect(restricted.status == 0)
        let log = dir.url.appendingPathComponent("install.log")
        let result = try Self.run(Self.importer, [
            "dia", "--home", home.path, "--log-file", log.path, "--test-label-key-hex", Fake.labelKey.hexString, "--dia-app", dir.url.appendingPathComponent("none").path,
            "--test-keychain", keychain.path, "--test-skip-process-check", "--test-no-ui"
        ])
        #expect(result.status == 4)
        #expect(try String(contentsOf: paths.profile.appendingPathComponent("User Data/Default/Cookies"), encoding: .utf8) == "old cookies")
        #expect(!FileManager.default.fileExists(atPath: paths.record.path))
    }
}

extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
