import CryptoKit
import Foundation
import Darwin
import ArcAliveUpdateCore
@testable import ArcAliveUpdater

struct EngineBuildFixture {
    let directory: URL
    let framework: URL
    let arcBinary: URL
    let checkEngineScript: URL
    let certificateSHA1: String
    let isCodeSigned: Bool
}

struct AssetFixture {
    let zipFile: URL
    let size: UInt64
    let sha256: String
    let unpackedSize: UInt64
    let treeSHA256: String
    let certificateSHA1: String
}

final class KeychainSerialization {
    private let descriptor: Int32

    init() throws {
        let base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches", isDirectory: true)
        let path = base.appendingPathComponent("arc-alive-u4-keychain.lock").path
        descriptor = open(path, O_RDWR | O_CREAT, 0o600)
        guard descriptor >= 0 else { throw TestFailure(description: "cannot open keychain lock") }
        if flock(descriptor, LOCK_EX) != 0 {
            close(descriptor)
            throw TestFailure(description: "cannot take keychain lock")
        }
    }

    deinit {
        flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

enum FixtureFactory {
    static let unsignedCertificateSHA1 = String(repeating: "0", count: 40)

    static var keychainSearchListOptIn: Bool {
        ProcessInfo.processInfo.environment["ARC_ALIVE_UPDATE_TEST_ALLOW_KEYCHAIN_SEARCH_LIST"] == "1"
    }

    static func createEngineFixture(in root: URL, crashesOnLoad: Bool = false) throws -> EngineBuildFixture {
        let directory = root.appendingPathComponent("engine-fixture", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let framework = directory.appendingPathComponent("ArcCore.framework", isDirectory: true)
        try FileManager.default.createDirectory(at: framework.appendingPathComponent("Versions/A/Resources"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: framework.appendingPathComponent("Versions/A/Helpers"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: framework.appendingPathComponent("Versions/A/Libraries"), withIntermediateDirectories: true)

        let engineSource = directory.appendingPathComponent("Engine.m")
        let arcSource = directory.appendingPathComponent("Arc.m")
        let crashInitializer = crashesOnLoad
            ? "#include <stdlib.h>\n__attribute__((constructor)) static void ArcAliveCrashOnLoad(void) { abort(); }\n"
            : ""
        try """
        #import <Foundation/Foundation.h>
        \(crashInitializer)@interface ArcFakeEngine : NSObject
        + (int)answer;
        @end
        @implementation ArcFakeEngine
        + (int)answer { return 42; }
        @end
        """.write(to: engineSource, atomically: true, encoding: .utf8)
        try """
        #import <Foundation/Foundation.h>
        @interface ArcFakeEngine : NSObject
        + (int)answer;
        @end
        int main(void) { return [ArcFakeEngine answer] == 42 ? 0 : 1; }
        """.write(to: arcSource, atomically: true, encoding: .utf8)

        let arch = ManifestFactory.hostArchitecture()
        let binary = framework.appendingPathComponent("Versions/A/ArcCore")
        try requireProcess("/usr/bin/clang", [
            "-arch", arch,
            "-fobjc-arc",
            "-framework", "Foundation",
            "-dynamiclib",
            engineSource.path,
            "-o", binary.path,
            "-install_name", "@executable_path/../Frameworks/ArcCore.framework/Versions/A/ArcCore",
            "-compatibility_version", "1.0.0",
            "-current_version", "1.0.0"
        ])
        let arcBinary = directory.appendingPathComponent("Arc")
        try requireProcess("/usr/bin/clang", [
            "-arch", arch,
            "-fobjc-arc",
            "-framework", "Foundation",
            arcSource.path,
            "-o", arcBinary.path,
            binary.path
        ])

        try FileManager.default.createSymbolicLink(atPath: framework.appendingPathComponent("Versions/Current").path, withDestinationPath: "A")
        for name in ["ArcCore", "Helpers", "Libraries", "Resources"] {
            try FileManager.default.createSymbolicLink(
                atPath: framework.appendingPathComponent(name).path,
                withDestinationPath: "Versions/Current/\(name)"
            )
        }
        try """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>company.thebrowser.browser.framework</string>
        <key>CFBundleExecutable</key><string>ArcCore</string>
        <key>CFBundleShortVersionString</key><string>159.0.8154.34</string>
        <key>CFBundleVersion</key><string>1</string>
        <key>ArcAliveExternalFramework</key><true/>
        </dict></plist>
        """.write(to: framework.appendingPathComponent("Versions/A/Resources/Info.plist"), atomically: true, encoding: .utf8)
        let licenses = framework.appendingPathComponent("Versions/A/Resources/licenses", isDirectory: true)
        try FileManager.default.createDirectory(at: licenses, withIntermediateDirectories: true)
        for (name, text) in [
            ("LICENSE", "engine license\n"),
            ("NOTICE", "engine notice\n"),
            ("LICENSE.chromium", "chromium license\n"),
            ("about_credits.html", "<html><body>generated credits</body></html>\n")
        ] {
            try Data(text.utf8).write(to: licenses.appendingPathComponent(name))
        }

        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try requireProcess("/usr/bin/clang", [
            "-O2",
            "-mmacosx-version-min=13.0",
            repository.appendingPathComponent("tools/macho-scan.c").path,
            "-o", directory.appendingPathComponent("bin/macho-scan").path
        ])
        let checkScript = directory.appendingPathComponent("check-engine.sh")
        try FileManager.default.copyItem(at: repository.appendingPathComponent("check-engine.sh"), to: checkScript)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: checkScript.path)

        var certificateSHA1 = unsignedCertificateSHA1
        var isCodeSigned = false
        if keychainSearchListOptIn {
            certificateSHA1 = try signFramework(framework, in: directory)
            isCodeSigned = true
        }
        let result = try runProcess(checkScript.path, [framework.path, arcBinary.path])
        guard result.status == 0 else {
            throw TestFailure(description: "fixture engine does not pass check-engine.sh: \(result.stderr)")
        }
        return EngineBuildFixture(
            directory: directory,
            framework: framework,
            arcBinary: arcBinary,
            checkEngineScript: checkScript,
            certificateSHA1: certificateSHA1,
            isCodeSigned: isCodeSigned
        )
    }

    static func packageEngine(fixture: EngineBuildFixture, into serverRoot: URL, name: String = "engine.zip") throws -> AssetFixture {
        let payload = serverRoot.appendingPathComponent("engine-payload", isDirectory: true)
        try FileUtilities.removeItemIfExists(at: payload)
        try FileManager.default.copyItem(at: fixture.framework, to: payload)
        return try packagePayload(payload: payload, into: serverRoot, name: name, certificateSHA1: fixture.certificateSHA1)
    }

    static func createRuntimeAsset(into serverRoot: URL, name: String = "runtime.zip", certificateSHA1: String) throws -> AssetFixture {
        let payload = serverRoot.appendingPathComponent("runtime-payload", isDirectory: true)
        try FileUtilities.removeItemIfExists(at: payload)
        try FileManager.default.createDirectory(at: payload.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 0\n".write(to: payload.appendingPathComponent("bin/arc-alive-update"), atomically: true, encoding: .utf8)
        try "{\"test_runtime\":true}\n".write(to: payload.appendingPathComponent("runtime.json"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: payload.appendingPathComponent("bin/arc-alive-update").path)
        return try packagePayload(payload: payload, into: serverRoot, name: name, certificateSHA1: certificateSHA1)
    }

    static func packagePayload(payload: URL, into serverRoot: URL, name: String, certificateSHA1: String) throws -> AssetFixture {
        let zip = serverRoot.appendingPathComponent(name)
        try FileUtilities.removeItemIfExists(at: zip)
        try requireProcess("/usr/bin/ditto", ["-c", "-k", payload.path, zip.path])
        return AssetFixture(
            zipFile: zip,
            size: try FileUtilities.fileSize(at: zip),
            sha256: try FileUtilities.sha256File(at: zip),
            unpackedSize: try FileUtilities.directorySize(at: payload),
            treeSHA256: try FrameworkTreeHash.hash(rootAt: payload),
            certificateSHA1: certificateSHA1
        )
    }

    private static func signFramework(_ framework: URL, in directory: URL) throws -> String {
        let serialization = try KeychainSerialization()
        defer { _ = serialization }
        let keychain = directory.appendingPathComponent("fixture-signing.keychain-db")
        try? FileManager.default.removeItem(at: keychain)
        let password = "u4-test-pass"
        let config = directory.appendingPathComponent("signing.cnf")
        try """
        [req]
        distinguished_name = dn
        prompt = no
        x509_extensions = ext
        [dn]
        CN = Arc Alive U4 Test Signing
        [ext]
        basicConstraints = critical, CA:false
        keyUsage = critical, digitalSignature
        extendedKeyUsage = critical, codeSigning
        subjectKeyIdentifier = hash
        """.write(to: config, atomically: true, encoding: .utf8)
        let key = directory.appendingPathComponent("signing-key.pem")
        let certificate = directory.appendingPathComponent("signing-cert.pem")
        let p12 = directory.appendingPathComponent("signing-id.p12")
        try requireProcess("/usr/bin/openssl", [
            "req", "-x509", "-newkey", "rsa:3072", "-sha256", "-nodes", "-days", "2",
            "-config", config.path, "-keyout", key.path, "-out", certificate.path
        ])
        try requireProcess("/usr/bin/openssl", [
            "pkcs12", "-export", "-name", "Arc Alive U4 Test Signing",
            "-inkey", key.path, "-in", certificate.path,
            "-out", p12.path, "-passout", "pass:\(password)"
        ])
        try requireProcess("/usr/bin/security", ["create-keychain", "-p", password, keychain.path])
        try requireProcess("/usr/bin/security", ["unlock-keychain", "-p", password, keychain.path])
        try requireProcess("/usr/bin/security", ["import", p12.path, "-k", keychain.path, "-f", "pkcs12", "-P", password, "-T", "/usr/bin/codesign"])
        _ = try? runProcess("/usr/bin/security", ["set-key-partition-list", "-S", "apple-tool:,apple:,codesign:", "-k", password, keychain.path])

        // codesign only resolves identities in keychains on the user search list; --keychain only narrows the match.
        let list = try runProcess("/usr/bin/security", ["list-keychains", "-d", "user"])
        guard list.status == 0 else {
            throw TestFailure(description: "cannot read user keychain search list: \(list.stderr)")
        }
        let existing = list.stdout.split(separator: "\n").map { line in
            line.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }.filter { !$0.isEmpty }
        try requireProcess("/usr/bin/security", ["list-keychains", "-d", "user", "-s", keychain.path] + existing)
        defer {
            _ = try? runProcess("/usr/bin/security", ["list-keychains", "-d", "user", "-s"] + existing)
            _ = try? runProcess("/usr/bin/security", ["delete-keychain", keychain.path])
        }

        let der = directory.appendingPathComponent("signing-cert.der")
        try requireProcess("/usr/bin/openssl", ["x509", "-in", certificate.path, "-outform", "der", "-out", der.path])
        let digest = Insecure.SHA1.hash(data: try Data(contentsOf: der))
        let sha1 = digest.map { String(format: "%02x", $0) }.joined()
        try requireProcess("/usr/bin/codesign", [
            "--force", "--keychain", keychain.path, "--sign", sha1, "--timestamp=none", framework.path
        ])
        let requirement = "certificate leaf = H\"\(sha1)\""
        try requireProcess("/usr/bin/codesign", [
            "--verify", "--deep", "--strict", "-R=\(requirement)", framework.path
        ])
        return sha1
    }
}
