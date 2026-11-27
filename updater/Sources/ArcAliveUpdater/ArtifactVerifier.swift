import Foundation
import ArcAliveUpdateCore

public struct VerificationTools: Sendable {
    public var checkEngineScript: URL?
    public var arcBinary: URL?
    public var verifyCodeSignatures: Bool
    public var verifyEngineCompatibility: Bool
    public var performDLCheck: Bool
    public var engineLoadCheckHelper: URL?

    public init(
        checkEngineScript: URL? = nil,
        arcBinary: URL? = nil,
        verifyCodeSignatures: Bool = true,
        verifyEngineCompatibility: Bool = true,
        performDLCheck: Bool = true,
        engineLoadCheckHelper: URL? = nil
    ) {
        self.checkEngineScript = checkEngineScript
        self.arcBinary = arcBinary
        self.verifyCodeSignatures = verifyCodeSignatures
        self.verifyEngineCompatibility = verifyEngineCompatibility
        self.performDLCheck = performDLCheck
        self.engineLoadCheckHelper = engineLoadCheckHelper
    }
}

public enum ArtifactVerifier {
    public static let engineLoadCheckCommand = "__engine-load-check"
    public static let engineLoadCheckTimeout: TimeInterval = 10
    public static let requiredEngineLicenseFiles = [
        "Versions/A/Resources/licenses/LICENSE",
        "Versions/A/Resources/licenses/NOTICE",
        "Versions/A/Resources/licenses/LICENSE.chromium",
        "Versions/A/Resources/licenses/about_credits.html"
    ]

    public static func verifyExtractedEngine(root: URL, pin: AssetPin, serial: UInt64, tools: VerificationTools) throws -> URL {
        let framework = try locateEngineFramework(root: root)
        try verifyTree(root: framework, pin: pin, kind: .engine, serial: serial)
        try verifyEngineLicenseFiles(framework)
        if tools.verifyCodeSignatures {
            try verifyBundleSignature(framework, certificateSHA1: pin.signerCertificateSHA1)
        }
        if tools.verifyEngineCompatibility {
            guard let script = tools.checkEngineScript else {
                throw UpdaterError.verificationFailed("check-engine.sh path is not configured")
            }
            guard let arcBinary = tools.arcBinary else {
                throw UpdaterError.verificationFailed("Arc reference binary path is not configured")
            }
            guard FileManager.default.isExecutableFile(atPath: script.path) else {
                throw UpdaterError.missingFile(script.path)
            }
            guard FileManager.default.fileExists(atPath: arcBinary.path) else {
                throw UpdaterError.missingFile(arcBinary.path)
            }
            let result = try ProcessRunner.run(script, arguments: [framework.path, arcBinary.path])
            guard result.status == 0 else {
                throw UpdaterError.processFailed(path: script.path, status: result.status, stderr: result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        guard supportsExternalFrameworks(framework) else {
            throw UpdaterError.verificationFailed("engine does not declare ArcAliveExternalFramework in ArcCore.framework's Info.plist")
        }
        if tools.performDLCheck {
            let binary = framework.appendingPathComponent("Versions/A/ArcCore")
            guard FileManager.default.fileExists(atPath: binary.path) else {
                throw UpdaterError.missingFile(binary.path)
            }
            let helper = tools.engineLoadCheckHelper ?? URL(fileURLWithPath: CommandLine.arguments[0])
            let result = try ProcessRunner.run(helper, arguments: [engineLoadCheckCommand, binary.path], timeout: engineLoadCheckTimeout)
            if result.timedOut {
                throw UpdaterError.verificationFailed("engine load check timed out")
            }
            guard result.status == 0 else {
                let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                if result.terminatedBySignal {
                    let suffix = detail.isEmpty ? "" : ": \(detail)"
                    throw UpdaterError.engineLoadCheckCrashed(serial: serial, detail: "signal \(result.status)\(suffix)")
                }
                let message = detail.isEmpty ? "helper exited with status \(result.status)" : detail
                throw UpdaterError.verificationFailed("engine load check: \(message)")
            }
        }
        return framework
    }

    public static func supportsExternalFrameworks(_ framework: URL) -> Bool {
        let info = framework.appendingPathComponent("Versions/A/Resources/Info.plist")
        guard let data = try? Data(contentsOf: info),
              let object = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dictionary = object as? [String: Any],
              let value = dictionary["ArcAliveExternalFramework"] else {
            return false
        }
        if let enabled = value as? Bool { return enabled }
        if let number = value as? NSNumber { return number.intValue == 1 }
        if let string = value as? String { return string == "1" }
        return false
    }

    public static func verifyEngineLicenseFiles(_ framework: URL) throws {
        var invalid: [String] = []
        for relative in requiredEngineLicenseFiles {
            let file = framework.appendingPathComponent(relative)
            guard FileManager.default.fileExists(atPath: file.path), try FileUtilities.fileSize(at: file) > 0 else {
                invalid.append(relative)
                continue
            }
        }
        guard invalid.isEmpty else {
            throw UpdaterError.verificationFailed("engine is missing required license files: \(invalid.joined(separator: ", "))")
        }
    }

    public static func locateEngineFramework(root: URL) throws -> URL {
        let rootBinary = root.appendingPathComponent("Versions/A/ArcCore")
        if FileManager.default.fileExists(atPath: rootBinary.path) {
            return root
        }
        let wrapped = root.appendingPathComponent("ArcCore.framework", isDirectory: true)
        if FileManager.default.fileExists(atPath: wrapped.appendingPathComponent("Versions/A/ArcCore").path) {
            let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
            guard entries == ["ArcCore.framework"] else {
                throw UpdaterError.verificationFailed("engine archive contains unexpected entries beside ArcCore.framework")
            }
            return wrapped
        }
        throw UpdaterError.missingFile(root.appendingPathComponent("Versions/A/ArcCore").path)
    }

    public static func verifyExtractedRuntime(root: URL, pin: AssetPin, serial: UInt64) throws {
        try verifyTree(root: root, pin: pin, kind: .runtime, serial: serial)
        for file in try FileUtilities.regularFiles(under: root) where FileUtilities.isMachO(at: file) {
            try verifyLooseMachOSignature(file, certificateSHA1: pin.signerCertificateSHA1)
        }
    }

    public static func verifyTree(root: URL, pin: AssetPin, kind: ArtifactKind, serial: UInt64) throws {
        let actualSize = try FileUtilities.directorySize(at: root)
        guard actualSize == pin.unpackedSize else {
            throw UpdaterError.verificationFailed("unpacked size mismatch for \(kind.rawValue) \(serial): expected \(pin.unpackedSize), got \(actualSize)")
        }
        let hash = try FrameworkTreeHash.hash(rootAt: root)
        guard hash == pin.treeSHA256 else {
            throw UpdaterError.treeHashMismatch(kind: kind, serial: serial)
        }
    }

    public static func verifyBundleSignature(_ bundle: URL, certificateSHA1: String) throws {
        let requirement = "certificate leaf = H\"\(certificateSHA1)\""
        _ = try ProcessRunner.requireSuccess(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["--verify", "--deep", "--strict", "-R=\(requirement)", bundle.path]
        )
    }

    public static func verifyLooseMachOSignature(_ file: URL, certificateSHA1: String) throws {
        let requirement = "certificate leaf = H\"\(certificateSHA1)\""
        _ = try ProcessRunner.requireSuccess(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["--verify", "--strict", "-R=\(requirement)", file.path]
        )
    }
}
