import CryptoKit
import Foundation
import Testing
import ArcAliveUpdateCore
@testable import ArcAliveUpdater

struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

func requireTrue(_ condition: @autoclosure () -> Bool, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    if !condition() {
        Issue.record("\(message()) file \(file) line \(line)")
    }
}

func requireEqual<T: Equatable>(_ lhs: @autoclosure () -> T, _ rhs: @autoclosure () -> T, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    let left = lhs()
    let right = rhs()
    if left != right {
        Issue.record("expected equality, got \(left) and \(right). \(message()) file \(file) line \(line)")
    }
}

func requireNoThrow<T>(_ expression: @autoclosure () throws -> T, _ message: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
    do {
        _ = try expression()
    } catch {
        Issue.record("unexpected error \(error). \(message()) file \(file) line \(line)")
    }
}

func requireThrows<T>(_ expression: @autoclosure () throws -> T, file: StaticString = #filePath, line: UInt = #line, errorHandler: (Error) -> Void = { _ in }) {
    do {
        _ = try expression()
        Issue.record("expected an error file \(file) line \(line)")
    } catch {
        errorHandler(error)
    }
}

func makeTempDirectory(_ name: String) throws -> URL {
    let base = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
    let root = base.appendingPathComponent("u4-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

func testUpdaterExecutable() -> URL {
    Bundle.module.bundleURL.deletingLastPathComponent().appendingPathComponent("arc-alive-update")
}

func runProcess(_ executable: String, _ arguments: [String], environment: [String: String]? = nil) throws -> (status: Int32, stdout: String, stderr: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    var base = ProcessInfo.processInfo.environment
    if let environment {
        base.merge(environment) { _, new in new }
    }
    process.environment = base
    let stdout = Pipe()
    let stderr = Pipe()
    process.standardOutput = stdout
    process.standardError = stderr
    try process.run()
    process.waitUntilExit()
    return (
        process.terminationStatus,
        String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
        String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    )
}

func requireProcess(_ executable: String, _ arguments: [String], environment: [String: String]? = nil) throws {
    let result = try runProcess(executable, arguments, environment: environment)
    guard result.status == 0 else {
        throw TestFailure(description: "\(executable) failed \(result.status): \(result.stderr)")
    }
}

struct UpdaterTestKeys {
    let root1: Curve25519.Signing.PrivateKey
    let root2: Curve25519.Signing.PrivateKey
    let release: Curve25519.Signing.PrivateKey
    let releaseKeyID: String
    let rootAnchors: [Ed25519PublicKey]

    static func load() throws -> UpdaterTestKeys {
        guard let url = Bundle.module.url(forResource: "test-only-ed25519-keys", withExtension: "json", subdirectory: "Fixtures") else {
            throw TestFailure(description: "missing test key fixture")
        }
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        guard let keys = object?["keys"] as? [String: Any] else {
            throw TestFailure(description: "malformed test key fixture")
        }
        func privateKey(_ name: String) throws -> Curve25519.Signing.PrivateKey {
            guard let entry = keys[name] as? [String: String],
                  let privateBase64 = entry["private"],
                  let data = Data(base64Encoded: privateBase64) else {
                throw TestFailure(description: "missing private key \(name)")
            }
            return try Curve25519.Signing.PrivateKey(rawRepresentation: data)
        }
        let root1 = try privateKey("root1")
        let root2 = try privateKey("root2")
        let release = try privateKey("release")
        let releasePublic = try Ed25519PublicKey(rawRepresentation: release.publicKey.rawRepresentation)
        return UpdaterTestKeys(
            root1: root1,
            root2: root2,
            release: release,
            releaseKeyID: releasePublic.suggestedKeyID,
            rootAnchors: [
                try Ed25519PublicKey(rawRepresentation: root1.publicKey.rawRepresentation),
                try Ed25519PublicKey(rawRepresentation: root2.publicKey.rawRepresentation)
            ]
        )
    }
}

enum ManifestFactory {
    static func date(_ offset: TimeInterval) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss'Z'"
        return formatter.string(from: Date().addingTimeInterval(offset))
    }

    static func asset(urls: [String], size: UInt64, sha256: String, unpackedSize: UInt64, treeSHA256: String, certificateSHA1: String) -> [String: Any] {
        [
            "urls": urls,
            "format": "zip",
            "size": size,
            "sha256": sha256,
            "unpacked_size": unpackedSize,
            "tree_sha256": treeSHA256,
            "signer": ["kind": "self-signed", "cert_sha1": certificateSHA1]
        ]
    }

    static func engine(serial: UInt64, chromium: String, asset: [String: Any]) -> [String: Any] {
        [
            "serial": serial,
            "name": "\(chromium)-r2",
            "chromium": chromium,
            "arch": [hostArchitecture()],
            "min_macos": "12.0",
            "requires": [
                "runtime_min": 1,
                "shell_formats": [2],
                "arc_builds": [91_540]
            ],
            "same_profile_as": [1_000],
            "asset": asset
        ]
    }

    static func runtime(serial: UInt64, asset: [String: Any]) -> [String: Any] {
        [
            "serial": serial,
            "version": "1.4.0",
            "requires": ["shell_formats": [2]],
            "asset": asset
        ]
    }

    static func signedEnvelope(keys: UpdaterTestKeys, manifest: [String: Any], expiresOffset: TimeInterval = 60 * 86400) throws -> Data {
        let delegation: [String: Any] = [
            "version": 1,
            "issued": date(-3600),
            "expires": date(90 * 86400),
            "release_keys": [[
                "keyid": keys.releaseKeyID,
                "ed25519": keys.release.publicKey.rawRepresentation.base64EncodedString()
            ]],
            "revoked": []
        ]
        let delegationData = try CanonicalJSON.encode(delegation)
        let payloadData = try CanonicalJSON.encode(manifest)
        let delegationSignature = try keys.root1.signature(for: delegationData)
        let manifestSignature = try keys.release.signature(for: payloadData)
        return try CanonicalJSON.encode([
            "arc_alive_update": 1,
            "delegation": [
                "payload": delegationData.base64EncodedString(),
                "sig": delegationSignature.base64EncodedString()
            ],
            "payload": payloadData.base64EncodedString(),
            "signatures": [[
                "keyid": keys.releaseKeyID,
                "sig": manifestSignature.base64EncodedString()
            ]]
        ])
    }

    static func manifest(serial: UInt64, engineSerial: UInt64, runtimeSerial: UInt64, engines: [[String: Any]], runtimes: [[String: Any]], expiresOffset: TimeInterval = 60 * 86400, issuedOffset: TimeInterval = -3600, holds: [UInt64] = [], rollback: [String: Any]? = nil) -> [String: Any] {
        [
            "schema": 1,
            "channel": "stable",
            "serial": serial,
            "issued": date(issuedOffset),
            "expires": date(expiresOffset),
            "manifest_urls": ["http://localhost/stable.json"],
            "info_url": "https://example.invalid/info",
            "installer_url": "https://example.invalid/installer",
            "release": [
                "id": "test-\(serial)",
                "build": engineSerial,
                "title": "Arc Alive test-\(serial)",
                "notes_html": "<h2>Test notes</h2><p>Signed fixture notes.</p>",
                "notes_url": "https://arc.axu.dev/release-notes/test/",
                "engine": engineSerial,
                "runtime": runtimeSerial,
                "rollout_percent": 100,
                "critical": false
            ],
            "engines": engines,
            "runtimes": runtimes,
            "holds": holds,
            "rollback": rollback ?? NSNull()
        ]
    }

    static func hostArchitecture() -> String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }
}

func seedStore(root: URL, engineSerial: UInt64 = 1_000, runtimeSerial: UInt64 = 13, chromium: String = "158.0.0.0") throws {
    let layout = StoreLayout(root: root)
    try FileManager.default.createDirectory(at: layout.enginesDirectory.appendingPathComponent(String(engineSerial)), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: layout.runtimesDirectory.appendingPathComponent(String(runtimeSerial)), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: layout.generationDirectory(1), withIntermediateDirectories: true)
    try FileUtilities.replaceSymlink(at: layout.generationDirectory(1).appendingPathComponent("ArcCore.framework"), target: "../../Engines.noindex/\(engineSerial)/ArcCore.framework")
    try FileUtilities.replaceSymlink(at: layout.generationDirectory(1).appendingPathComponent("Runtime"), target: "../../Runtimes/\(runtimeSerial)")
    try StateStore.saveGenerationMetadata(
        GenerationMetadata(
            engineSerial: engineSerial,
            engineName: "\(chromium)-r1",
            engineChromium: chromium,
            runtimeSerial: runtimeSerial,
            runtimeVersion: "1.3.0",
            createdAt: Date()
        ),
        at: layout.generationDirectory(1).appendingPathComponent("generation.json")
    )
    try FileUtilities.replaceSymlink(at: layout.activeLink, target: "Generations/1")
    try StateStore.saveMetadata(
        StoreMetadata(ownerUID: getuid(), installID: UUID().uuidString.lowercased(), shellFormat: 2, arcBuild: 91_540),
        layout: layout
    )
}

func makeCoordinator(store: URL, manifestURL: String, keys: UpdaterTestKeys, tools: VerificationTools, retryDelays: [TimeInterval] = []) -> UpdateCoordinator {
    makeCoordinator(store: store, manifestURLs: [manifestURL], keys: keys, tools: tools, retryDelays: retryDelays)
}

func makeCoordinator(store: URL, manifestURLs: [String], keys: UpdaterTestKeys, tools: VerificationTools, retryDelays: [TimeInterval] = []) -> UpdateCoordinator {
    var http = HTTPClientOptions(allowInsecureLocalhost: true, retryDelays: retryDelays)
    http.requestTimeout = 5
    http.resourceTimeout = 30
    return UpdateCoordinator(
        storeRoot: store,
        options: UpdaterOptions(
            channel: "stable",
            manifestURLs: manifestURLs,
            rootKeys: keys.rootAnchors,
            http: http,
            verificationTools: tools,
            backoffDelays: [0],
            logger: UpdateLogger(file: store.appendingPathComponent("test-update.log"))
        )
    )
}
