import Foundation
import ArcAliveUpdateCore
import ArcAliveUpdater

public struct EnginePackageOptions {
    public var framework: URL
    public var outputDirectory: URL
    public var serial: UInt64
    public var name: String
    public var chromium: String
    public var architectures: [String]
    public var minimumMacOS: String
    public var runtimeMinimum: UInt64
    public var shellFormats: [Int]
    public var arcBuilds: [UInt64]
    public var sameProfileAs: [UInt64]
    public var certificateSHA1: String
    public var assetName: String?
    public var metadataOutput: URL?
    public var checkEngineScript: URL?
    public var arcBinaries: [URL]

    public init(
        framework: URL,
        outputDirectory: URL,
        serial: UInt64,
        name: String,
        chromium: String,
        architectures: [String],
        minimumMacOS: String,
        runtimeMinimum: UInt64,
        shellFormats: [Int],
        arcBuilds: [UInt64],
        sameProfileAs: [UInt64],
        certificateSHA1: String,
        assetName: String? = nil,
        metadataOutput: URL? = nil,
        checkEngineScript: URL? = nil,
        arcBinaries: [URL] = []
    ) {
        self.framework = framework
        self.outputDirectory = outputDirectory
        self.serial = serial
        self.name = name
        self.chromium = chromium
        self.architectures = architectures
        self.minimumMacOS = minimumMacOS
        self.runtimeMinimum = runtimeMinimum
        self.shellFormats = shellFormats
        self.arcBuilds = arcBuilds
        self.sameProfileAs = sameProfileAs
        self.certificateSHA1 = certificateSHA1
        self.assetName = assetName
        self.metadataOutput = metadataOutput
        self.checkEngineScript = checkEngineScript
        self.arcBinaries = arcBinaries
    }
}

public struct RuntimePackageOptions {
    public var payload: URL
    public var outputDirectory: URL
    public var serial: UInt64
    public var version: String
    public var shellFormats: [Int]
    public var certificateSHA1: String
    public var rootPublicKeys: [String]
    public var checkReleaseBinaryScript: URL
    public var assetName: String?
    public var metadataOutput: URL?

    public init(
        payload: URL,
        outputDirectory: URL,
        serial: UInt64,
        version: String,
        shellFormats: [Int],
        certificateSHA1: String,
        rootPublicKeys: [String],
        checkReleaseBinaryScript: URL,
        assetName: String? = nil,
        metadataOutput: URL? = nil
    ) {
        self.payload = payload
        self.outputDirectory = outputDirectory
        self.serial = serial
        self.version = version
        self.shellFormats = shellFormats
        self.certificateSHA1 = certificateSHA1
        self.rootPublicKeys = rootPublicKeys
        self.checkReleaseBinaryScript = checkReleaseBinaryScript
        self.assetName = assetName
        self.metadataOutput = metadataOutput
    }
}

public struct PackageResult {
    public let zipFile: String
    public let metadataFile: String
    public let size: UInt64
    public let sha256: String
    public let unpackedSize: UInt64
    public let treeSHA256: String
    public let certificateSHA1: String
    public let metadata: [String: Any]
    public let checks: [String]
}

enum SignatureVerificationMode {
    case process
    case disabledForTests
}

public struct AssetPackager {
    private let signatureVerification: SignatureVerificationMode

    public init() {
        signatureVerification = .process
    }

    init(signatureVerification: SignatureVerificationMode) {
        self.signatureVerification = signatureVerification
    }

    public func packageEngine(_ options: EnginePackageOptions) throws -> PackageResult {
        try validateEngineOptions(options)
        let framework = options.framework.standardizedFileURL
        guard FileManager.default.fileExists(atPath: framework.appendingPathComponent("Versions/A/ArcCore").path) else {
            throw ReleaseToolError.invalidInput("ArcCore.framework is missing Versions/A/ArcCore: \(framework.path)")
        }
        guard ArtifactVerifier.supportsExternalFrameworks(framework) else {
            throw ReleaseToolError.refusal("ArcCore.framework does not declare ArcAliveExternalFramework = 1 in Versions/A/Resources/Info.plist")
        }
        try validateEngineLicenseFiles(framework)
        if signatureVerification == .process {
            let leaf = try CodeSigning.extractLeafSHA1(from: framework)
            guard leaf == options.certificateSHA1 else {
                throw ReleaseToolError.refusal("engine certificate leaf \(leaf) does not match expected \(options.certificateSHA1)")
            }
            try CodeSigning.verifyBundle(framework, certificateSHA1: options.certificateSHA1)
        }

        var compatibilityChecks: [String] = []
        if !options.arcBinaries.isEmpty {
            guard let script = options.checkEngineScript else {
                throw ReleaseToolError.invalidInput("--check-engine-script is required when --arc-binary is used")
            }
            guard FileManager.default.isExecutableFile(atPath: script.path) else {
                throw ReleaseToolError.missingFile(script.path)
            }
            for arcBinary in options.arcBinaries {
                guard FileManager.default.fileExists(atPath: arcBinary.path) else {
                    throw ReleaseToolError.missingFile(arcBinary.path)
                }
                _ = try ReleaseProcessRunner.requireSuccess(script, arguments: [framework.path, arcBinary.path])
                compatibilityChecks.append(arcBinary.path)
            }
        }

        try FileManager.default.createDirectory(at: options.outputDirectory, withIntermediateDirectories: true)
        let staging = options.outputDirectory.appendingPathComponent(".arc-alive-engine-staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let stagedFramework = staging.appendingPathComponent("ArcCore.framework", isDirectory: true)
        _ = try ReleaseProcessRunner.requireSuccess(URL(fileURLWithPath: "/usr/bin/ditto"), arguments: [framework.path, stagedFramework.path])
        try normalizeTree(root: stagedFramework, includeRoot: true)

        let assetName = options.assetName ?? "ArcCore-\(sanitizeAssetNameComponent(options.name))-\(options.architectures.joined(separator: "+")).zip"
        let zipURL = options.outputDirectory.appendingPathComponent(assetName)
        if FileManager.default.fileExists(atPath: zipURL.path) {
            try FileManager.default.removeItem(at: zipURL)
        }
        try createDeterministicZip(contentName: "ArcCore.framework", contentParent: staging, output: zipURL)

        let unpackedSize = try ReleaseFileUtilities.directorySize(at: stagedFramework)
        let treeHash = try FrameworkTreeHash.hash(rootAt: stagedFramework)
        let extracted = try extractLikeHelper(zipURL, into: staging.appendingPathComponent("round-trip", isDirectory: true), unpackedSize: unpackedSize)
        guard try FileManager.default.contentsOfDirectory(atPath: extracted.path) == ["ArcCore.framework"] else {
            throw ReleaseToolError.refusal("engine zip must contain only ArcCore.framework at the top level")
        }
        let extractedFramework = try ArtifactVerifier.locateEngineFramework(root: extracted)
        try verifyRoundTrip(extractedFramework, treeHash: treeHash, unpackedSize: unpackedSize)
        if signatureVerification == .process {
            try ArtifactVerifier.verifyBundleSignature(extractedFramework, certificateSHA1: options.certificateSHA1)
        }
        let size = try ReleaseFileUtilities.fileSize(at: zipURL)
        let sha256 = try ReleaseFileUtilities.sha256File(at: zipURL)
        let metadata = engineMetadata(options: options, size: size, sha256: sha256, unpackedSize: unpackedSize, treeSHA256: treeHash)
        let metadataURL = options.metadataOutput ?? options.outputDirectory.appendingPathComponent("engine.json")
        try ReleaseFileUtilities.atomicWrite(CanonicalJSON.encode(metadata), to: metadataURL)
        return PackageResult(
            zipFile: zipURL.path,
            metadataFile: metadataURL.path,
            size: size,
            sha256: sha256,
            unpackedSize: unpackedSize,
            treeSHA256: treeHash,
            certificateSHA1: options.certificateSHA1,
            metadata: metadata,
            checks: compatibilityChecks
        )
    }

    public func packageRuntime(_ options: RuntimePackageOptions) throws -> PackageResult {
        try validateRuntimeOptions(options)
        let payload = options.payload.standardizedFileURL
        let requiredFiles = [
            "apply.sh", "check-engine.sh", "signing-identity.sh", "config.default.json",
            "known-releases.txt", "pinned-release.txt", "store-root.txt", "ArcKeepAlive.dylib",
            "bin/arc-alive-update", "bin/inject", "bin/macho-scan", "bin/keychain-grant", "bin/app-swap",
            "bin/arc-alive-import", "licenses/SQLCipher-LICENSE.md"
        ]
        for file in requiredFiles where !FileManager.default.fileExists(atPath: payload.appendingPathComponent(file).path) {
            throw ReleaseToolError.missingFile(payload.appendingPathComponent(file).path)
        }
        let helper = payload.appendingPathComponent("bin/arc-alive-update")
        let dylib = payload.appendingPathComponent("ArcKeepAlive.dylib")
        guard FileManager.default.fileExists(atPath: dylib.path) else {
            throw ReleaseToolError.missingFile(dylib.path)
        }
        guard FileManager.default.fileExists(atPath: helper.path) else {
            throw ReleaseToolError.missingFile(helper.path)
        }
        let storeRootFile = payload.appendingPathComponent("store-root.txt")
        guard FileManager.default.fileExists(atPath: storeRootFile.path) else {
            throw ReleaseToolError.missingFile(storeRootFile.path)
        }
        guard FileManager.default.isExecutableFile(atPath: options.checkReleaseBinaryScript.path) else {
            throw ReleaseToolError.missingFile(options.checkReleaseBinaryScript.path)
        }
        _ = try ReleaseProcessRunner.requireSuccess(options.checkReleaseBinaryScript, arguments: [helper.path])
        _ = try ReleaseProcessRunner.requireSuccess(options.checkReleaseBinaryScript, arguments: [dylib.path])
        try validateProductionAnchors(in: helper, rootPublicKeys: options.rootPublicKeys)
        try validateStoreRoot(file: storeRootFile, binaries: [helper, dylib])

        if signatureVerification == .process {
            let machos = try ReleaseFileUtilities.regularFiles(under: payload).filter { ReleaseFileUtilities.isMachO(at: $0) }
            guard !machos.isEmpty else {
                throw ReleaseToolError.refusal("runtime payload contains no Mach-O files")
            }
            for file in machos {
                let leaf = try CodeSigning.extractLeafSHA1(from: file)
                guard leaf == options.certificateSHA1 else {
                    throw ReleaseToolError.refusal("runtime certificate leaf \(leaf) for \(file.path) does not match expected \(options.certificateSHA1)")
                }
                try CodeSigning.verifyLooseMachO(file, certificateSHA1: options.certificateSHA1)
            }
        }

        try FileManager.default.createDirectory(at: options.outputDirectory, withIntermediateDirectories: true)
        let staging = options.outputDirectory.appendingPathComponent(".arc-alive-runtime-staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let stagedPayload = staging.appendingPathComponent("payload", isDirectory: true)
        _ = try ReleaseProcessRunner.requireSuccess(URL(fileURLWithPath: "/usr/bin/ditto"), arguments: [payload.path, stagedPayload.path])
        let runtimeMetadata: [String: Any] = [
            "serial": options.serial,
            "version": options.version
        ]
        try ReleaseFileUtilities.atomicWrite(CanonicalJSON.encode(runtimeMetadata), to: stagedPayload.appendingPathComponent("runtime.json"))
        try normalizeTree(root: stagedPayload, includeRoot: true)

        let assetName = options.assetName ?? "ArcAliveRuntime-\(sanitizeAssetNameComponent(options.version))-\(options.serial).zip"
        let zipURL = options.outputDirectory.appendingPathComponent(assetName)
        if FileManager.default.fileExists(atPath: zipURL.path) {
            try FileManager.default.removeItem(at: zipURL)
        }
        try createDeterministicZip(contentName: ".", contentParent: stagedPayload, output: zipURL)

        let unpackedSize = try ReleaseFileUtilities.directorySize(at: stagedPayload)
        let treeHash = try FrameworkTreeHash.hash(rootAt: stagedPayload)
        let extracted = try extractLikeHelper(zipURL, into: staging.appendingPathComponent("round-trip", isDirectory: true), unpackedSize: unpackedSize)
        try verifyRoundTrip(extracted, treeHash: treeHash, unpackedSize: unpackedSize)
        if signatureVerification == .process {
            for file in try ReleaseFileUtilities.regularFiles(under: extracted) where ReleaseFileUtilities.isMachO(at: file) {
                try ArtifactVerifier.verifyLooseMachOSignature(file, certificateSHA1: options.certificateSHA1)
            }
        }
        let size = try ReleaseFileUtilities.fileSize(at: zipURL)
        let sha256 = try ReleaseFileUtilities.sha256File(at: zipURL)
        let metadata = makeRuntimeMetadata(options: options, size: size, sha256: sha256, unpackedSize: unpackedSize, treeSHA256: treeHash)
        let metadataURL = options.metadataOutput ?? options.outputDirectory.appendingPathComponent("runtime.json")
        try ReleaseFileUtilities.atomicWrite(CanonicalJSON.encode(metadata), to: metadataURL)
        return PackageResult(
            zipFile: zipURL.path,
            metadataFile: metadataURL.path,
            size: size,
            sha256: sha256,
            unpackedSize: unpackedSize,
            treeSHA256: treeHash,
            certificateSHA1: options.certificateSHA1,
            metadata: metadata,
            checks: [options.checkReleaseBinaryScript.path]
        )
    }

    private func validateEngineLicenseFiles(_ framework: URL) throws {
        var invalid: [String] = []
        for relative in ArtifactVerifier.requiredEngineLicenseFiles {
            let file = framework.appendingPathComponent(relative)
            guard FileManager.default.fileExists(atPath: file.path), try ReleaseFileUtilities.fileSize(at: file) > 0 else {
                invalid.append(relative)
                continue
            }
        }
        guard invalid.isEmpty else {
            throw ReleaseToolError.refusal("ArcCore.framework is missing required license files: \(invalid.joined(separator: ", "))")
        }
        let credits = framework.appendingPathComponent("Versions/A/Resources/licenses/about_credits.html")
        if let text = try? String(contentsOf: credits, encoding: .utf8), text.contains("This is sample credits page") {
            throw ReleaseToolError.refusal("ArcCore.framework carries Chromium's sample credits page, not the generated third-party credits")
        }
    }

    private func validateEngineOptions(_ options: EnginePackageOptions) throws {
        guard options.serial > 0, !options.name.isEmpty, !options.chromium.isEmpty, !options.minimumMacOS.isEmpty else {
            throw ReleaseToolError.invalidInput("engine serial, name, Chromium version and minimum macOS are required")
        }
        guard NumericVersion.components(options.chromium)?.count == 4 else {
            throw ReleaseToolError.invalidInput("Chromium version must have four numeric components")
        }
        guard NumericVersion.components(options.minimumMacOS) != nil else {
            throw ReleaseToolError.invalidInput("minimum macOS must be a numeric dotted version")
        }
        guard !options.architectures.isEmpty, options.architectures.allSatisfy({ !$0.isEmpty }) else {
            throw ReleaseToolError.invalidInput("at least one architecture is required")
        }
        guard !options.shellFormats.isEmpty, options.shellFormats.allSatisfy({ $0 > 0 }) else {
            throw ReleaseToolError.invalidInput("shell formats must be positive integers")
        }
        guard !options.arcBuilds.isEmpty, options.arcBuilds.allSatisfy({ $0 > 0 }) else {
            throw ReleaseToolError.invalidInput("Arc builds must be positive integers")
        }
        guard KeyCeremony.isLowercaseHex(options.certificateSHA1, length: 40) else {
            throw ReleaseToolError.invalidInput("certificate SHA-1 must be 40 lowercase hex characters")
        }
    }

    private func validateRuntimeOptions(_ options: RuntimePackageOptions) throws {
        guard options.serial > 0, !options.version.isEmpty else {
            throw ReleaseToolError.invalidInput("runtime serial and version are required")
        }
        guard !options.shellFormats.isEmpty, options.shellFormats.allSatisfy({ $0 > 0 }) else {
            throw ReleaseToolError.invalidInput("shell formats must be positive integers")
        }
        guard KeyCeremony.isLowercaseHex(options.certificateSHA1, length: 40) else {
            throw ReleaseToolError.invalidInput("certificate SHA-1 must be 40 lowercase hex characters")
        }
    }

    private func validateProductionAnchors(in helper: URL, rootPublicKeys: [String]) throws {
        let data = try Data(contentsOf: helper, options: [.mappedIfSafe])
        func contains(_ key: String) -> Bool {
            data.range(of: Data(key.utf8)) != nil || Data(base64Encoded: key).map { data.range(of: $0) != nil } == true
        }
        for key in KnownTestAnchors.publicKeys where contains(key) {
            throw ReleaseToolError.refusal("helper contains the test-only root anchor \(key)")
        }
        for key in try RootKeyResolution.resolve(rootPublicKeys) where !contains(key.base64Encoded) {
            throw ReleaseToolError.refusal("helper does not contain both production root anchors")
        }
    }

    private func engineMetadata(options: EnginePackageOptions, size: UInt64, sha256: String, unpackedSize: UInt64, treeSHA256: String) -> [String: Any] {
        [
            "serial": options.serial,
            "name": options.name,
            "chromium": options.chromium,
            "arch": options.architectures,
            "min_macos": options.minimumMacOS,
            "requires": [
                "runtime_min": options.runtimeMinimum,
                "shell_formats": options.shellFormats,
                "arc_builds": options.arcBuilds
            ],
            "same_profile_as": options.sameProfileAs,
            "external_framework": true,
            "asset": assetMetadata(size: size, sha256: sha256, unpackedSize: unpackedSize, treeSHA256: treeSHA256, certificateSHA1: options.certificateSHA1)
        ]
    }

    private func makeRuntimeMetadata(options: RuntimePackageOptions, size: UInt64, sha256: String, unpackedSize: UInt64, treeSHA256: String) -> [String: Any] {
        [
            "serial": options.serial,
            "version": options.version,
            "requires": ["shell_formats": options.shellFormats],
            "asset": assetMetadata(size: size, sha256: sha256, unpackedSize: unpackedSize, treeSHA256: treeSHA256, certificateSHA1: options.certificateSHA1)
        ]
    }

    private func assetMetadata(size: UInt64, sha256: String, unpackedSize: UInt64, treeSHA256: String, certificateSHA1: String) -> [String: Any] {
        [
            "format": "zip",
            "size": size,
            "sha256": sha256,
            "unpacked_size": unpackedSize,
            "tree_sha256": treeSHA256,
            "signer": [
                "kind": "self-signed",
                "cert_sha1": certificateSHA1
            ]
        ]
    }

    private func validateStoreRoot(file: URL, binaries: [URL]) throws {
        let text = try String(contentsOf: file, encoding: .utf8)
        let line = text.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? ""
        guard line == StoreLocation.root else {
            throw ReleaseToolError.refusal("store-root.txt says \(line) but this release tool was built for \(StoreLocation.root)")
        }
        let needle = Data(StoreLocation.root.utf8)
        for binary in binaries {
            guard try Data(contentsOf: binary).range(of: needle) != nil else {
                throw ReleaseToolError.refusal("\(binary.lastPathComponent) was not built for store root \(StoreLocation.root)")
            }
        }
    }

    private func extractLikeHelper(_ zip: URL, into directory: URL, unpackedSize: UInt64) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileUtilities.extractZip(zip, into: directory, expectedUnpackedBytes: unpackedSize)
        return directory
    }

    private func verifyRoundTrip(_ root: URL, treeHash: String, unpackedSize: UInt64) throws {
        let extractedSize = try ReleaseFileUtilities.directorySize(at: root)
        guard extractedSize == unpackedSize else {
            throw ReleaseToolError.refusal("extracted zip is \(extractedSize) bytes but the staged tree is \(unpackedSize) bytes")
        }
        guard try FrameworkTreeHash.hash(rootAt: root) == treeHash else {
            throw ReleaseToolError.refusal("tree hash of the extracted zip differs from the staged tree")
        }
    }

    private func createDeterministicZip(contentName: String, contentParent: URL, output: URL) throws {
        let entries = try zipEntries(contentName: contentName, contentParent: contentParent)
        let list = entries.joined(separator: "\n") + "\n"
        var environment = ProcessInfo.processInfo.environment
        environment["LC_ALL"] = "C"
        environment["TZ"] = "UTC"
        _ = try ReleaseProcessRunner.requireSuccess(
            URL(fileURLWithPath: "/usr/bin/zip"),
            arguments: ["-qyX", output.path, "-@"],
            currentDirectory: contentParent,
            environment: environment,
            standardInput: Data(list.utf8)
        )
    }

    private func zipEntries(contentName: String, contentParent: URL) throws -> [String] {
        if contentName == "." {
            guard let enumerator = FileManager.default.enumerator(atPath: contentParent.path) else {
                throw ReleaseToolError.invalidInput("cannot enumerate \(contentParent.path)")
            }
            var entries: [String] = []
            while let entry = enumerator.nextObject() as? String {
                entries.append("./" + entry)
            }
            return entries.sorted()
        }
        let root = contentParent.appendingPathComponent(contentName, isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(atPath: root.path) else {
            throw ReleaseToolError.invalidInput("cannot enumerate \(root.path)")
        }
        var entries = [contentName]
        while let entry = enumerator.nextObject() as? String {
            entries.append(contentName + "/" + entry)
        }
        return entries.sorted()
    }

    private func normalizeTree(root: URL, includeRoot: Bool) throws {
        _ = try? ReleaseProcessRunner.run(URL(fileURLWithPath: "/usr/bin/xattr"), arguments: ["-cr", root.path])
        var paths: [String] = []
        if includeRoot { paths.append(root.path) }
        if let enumerator = FileManager.default.enumerator(atPath: root.path) {
            while let entry = enumerator.nextObject() as? String {
                paths.append(root.path + "/" + entry)
            }
        }
        for path in paths {
            var status = stat()
            guard lstat(path, &status) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            let type = status.st_mode & S_IFMT
            if type == S_IFDIR {
                guard chmod(path, 0o755) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            } else if type == S_IFREG {
                let mode: mode_t = status.st_mode & 0o111 != 0 ? 0o755 : 0o644
                guard chmod(path, mode) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            }
            var times = [timeval(tv_sec: 315_532_800, tv_usec: 0), timeval(tv_sec: 315_532_800, tv_usec: 0)]
            guard times.withUnsafeMutableBufferPointer({ pointer in
                lutimes(path, pointer.baseAddress)
            }) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    private func sanitizeAssetNameComponent(_ value: String) -> String {
        String(value.map { character in
            character.isLetter || character.isNumber || character == "." || character == "-" || character == "_" ? character : "-"
        })
    }
}

enum CodeSigning {
    static func extractLeafSHA1(from item: URL) throws -> String {
        let temporaryBase = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) } ?? FileManager.default.temporaryDirectory
        let temporary = temporaryBase.appendingPathComponent("arc-alive-certs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let prefix = temporary.appendingPathComponent("cert").path
        _ = try ReleaseProcessRunner.requireSuccess(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["-d", "--extract-certificates=\(prefix)", item.path]
        )
        let leaf = temporary.appendingPathComponent("cert0")
        guard FileManager.default.fileExists(atPath: leaf.path) else {
            throw ReleaseToolError.refusal("signed item has no certificate leaf: \(item.path)")
        }
        return try ReleaseFileUtilities.sha1File(at: leaf)
    }

    static func verifyBundle(_ bundle: URL, certificateSHA1: String) throws {
        let requirement = "certificate leaf = H\"\(certificateSHA1)\""
        _ = try ReleaseProcessRunner.requireSuccess(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["--verify", "--deep", "--strict", "-R=\(requirement)", bundle.path]
        )
    }

    static func verifyLooseMachO(_ file: URL, certificateSHA1: String) throws {
        let requirement = "certificate leaf = H\"\(certificateSHA1)\""
        _ = try ReleaseProcessRunner.requireSuccess(
            URL(fileURLWithPath: "/usr/bin/codesign"),
            arguments: ["--verify", "--strict", "-R=\(requirement)", file.path]
        )
    }
}
