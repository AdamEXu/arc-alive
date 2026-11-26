import Foundation

public enum CheckKind: Equatable, Sendable {
    case automatic
    case manual
}

public struct ClientContext: Equatable, Sendable {
    public let channel: String
    public let installID: String
    public let checkKind: CheckKind
    public let installedEngineSerial: UInt64
    public let installedEngineChromium: String
    public let installedRuntimeSerial: UInt64
    public let shellFormat: Int
    public let arcBuild: UInt64
    public let architecture: String
    public let macOSVersion: String
    public let onDiskEngineSerials: Set<UInt64>

    public init(
        channel: String,
        installID: String,
        checkKind: CheckKind,
        installedEngineSerial: UInt64,
        installedEngineChromium: String,
        installedRuntimeSerial: UInt64,
        shellFormat: Int,
        arcBuild: UInt64,
        architecture: String,
        macOSVersion: String,
        onDiskEngineSerials: Set<UInt64> = []
    ) {
        self.channel = channel
        self.installID = installID
        self.checkKind = checkKind
        self.installedEngineSerial = installedEngineSerial
        self.installedEngineChromium = installedEngineChromium
        self.installedRuntimeSerial = installedRuntimeSerial
        self.shellFormat = shellFormat
        self.arcBuild = arcBuild
        self.architecture = architecture
        self.macOSVersion = macOSVersion
        self.onDiskEngineSerials = onDiskEngineSerials
    }
}

public struct UpdateCandidate: Equatable, Sendable {
    public let release: ReleaseDescriptor
    public let engine: EngineDescriptor
    public let runtime: RuntimeDescriptor
    public let rolloutBucket: Int

}

public struct RollbackCandidate: Equatable, Sendable {
    public let from: EngineDescriptor
    public let to: EngineDescriptor
}

public enum NoUpdateReason: Equatable, CustomStringConvertible, Sendable {
    case channelMismatch(expected: String, actual: String)
    case held(serial: UInt64)
    case rollbackTargetMissing(serial: UInt64)
    case rollbackNotProfileCompatible(from: UInt64, to: UInt64)
    case engineDowngrade(installed: UInt64, candidate: UInt64)
    case chromiumDowngrade(installed: String, candidate: String)
    case runtimeDowngrade(installed: UInt64, candidate: UInt64)
    case alreadyCurrent
    case unsupportedArchitecture(required: [String], actual: String)
    case macOSVersionTooOld(required: String, actual: String)
    case unsupportedShellFormat(required: [Int], actual: Int)
    case unsupportedArcBuild(required: [UInt64], actual: UInt64)
    case runtimeRequirementNotMet(required: UInt64, actual: UInt64)
    case outsideRollout(bucket: Int, percent: Int)
    case unparseableInstalledVersion(String)

    public var description: String {
        switch self {
        case .channelMismatch(let expected, let actual): "channel mismatch: expected \(expected), got \(actual)"
        case .held(let serial): "serial \(serial) is held"
        case .rollbackTargetMissing(let serial): "rollback target \(serial) is not on disk"
        case .rollbackNotProfileCompatible(let from, let to): "rollback from \(from) to \(to) is not profile compatible"
        case .engineDowngrade(let installed, let candidate): "engine downgrade from \(installed) to \(candidate)"
        case .chromiumDowngrade(let installed, let candidate): "Chromium downgrade from \(installed) to \(candidate)"
        case .runtimeDowngrade(let installed, let candidate): "runtime downgrade from \(installed) to \(candidate)"
        case .alreadyCurrent: "already current"
        case .unsupportedArchitecture(let required, let actual): "architecture \(actual) not in \(required)"
        case .macOSVersionTooOld(let required, let actual): "macOS \(actual) is below \(required)"
        case .unsupportedShellFormat(let required, let actual): "shell format \(actual) not in \(required)"
        case .unsupportedArcBuild(let required, let actual): "Arc build \(actual) not in \(required)"
        case .runtimeRequirementNotMet(let required, let actual): "runtime \(actual) below required \(required)"
        case .outsideRollout(let bucket, let percent): "rollout bucket \(bucket) outside \(percent) percent"
        case .unparseableInstalledVersion(let version): "installed version is not numeric: \(version)"
        }
    }
}

public enum UpdateDecision: Equatable, Sendable {
    case update(UpdateCandidate)
    case rollback(RollbackCandidate)
    case noUpdate(NoUpdateReason)
}

public enum UpdateEvaluator {
    public static func evaluate(manifest: ManifestPayload, context: ClientContext) -> UpdateDecision {
        guard manifest.channel == context.channel else {
            return .noUpdate(.channelMismatch(expected: context.channel, actual: manifest.channel))
        }

        guard let engine = manifest.engine(serial: manifest.release.engineSerial),
              let runtime = manifest.runtime(serial: manifest.release.runtimeSerial) else {
            return .noUpdate(.alreadyCurrent)
        }

        if let rollback = manifest.rollback, rollback.from == context.installedEngineSerial {
            if manifest.holds.contains(rollback.to) {
                return .noUpdate(.held(serial: rollback.to))
            }
            guard context.onDiskEngineSerials.contains(rollback.to) else {
                return .noUpdate(.rollbackTargetMissing(serial: rollback.to))
            }
            guard let fromEngine = manifest.engine(serial: rollback.from),
                  let toEngine = manifest.engine(serial: rollback.to),
                  fromEngine.sameProfileAs.contains(rollback.to) else {
                return .noUpdate(.rollbackNotProfileCompatible(from: rollback.from, to: rollback.to))
            }
            return .rollback(RollbackCandidate(from: fromEngine, to: toEngine))
        }

        if manifest.holds.contains(engine.serial) {
            return .noUpdate(.held(serial: engine.serial))
        }
        if manifest.holds.contains(runtime.serial) {
            return .noUpdate(.held(serial: runtime.serial))
        }

        if engine.serial < context.installedEngineSerial {
            return .noUpdate(.engineDowngrade(installed: context.installedEngineSerial, candidate: engine.serial))
        }
        if runtime.serial < context.installedRuntimeSerial {
            return .noUpdate(.runtimeDowngrade(installed: context.installedRuntimeSerial, candidate: runtime.serial))
        }
        if engine.serial == context.installedEngineSerial,
           runtime.serial == context.installedRuntimeSerial {
            return .noUpdate(.alreadyCurrent)
        }
        if engine.serial > context.installedEngineSerial {
            guard let chromiumOrder = NumericVersion.compare(context.installedEngineChromium, engine.chromium) else {
                return .noUpdate(.unparseableInstalledVersion(context.installedEngineChromium))
            }
            if chromiumOrder == .orderedDescending {
                return .noUpdate(.chromiumDowngrade(installed: context.installedEngineChromium, candidate: engine.chromium))
            }
        }

        guard engine.architectures.contains(context.architecture) else {
            return .noUpdate(.unsupportedArchitecture(required: engine.architectures, actual: context.architecture))
        }
        guard let macOrder = NumericVersion.compare(context.macOSVersion, engine.minimumMacOS) else {
            return .noUpdate(.unparseableInstalledVersion(context.macOSVersion))
        }
        guard macOrder != .orderedAscending else {
            return .noUpdate(.macOSVersionTooOld(required: engine.minimumMacOS, actual: context.macOSVersion))
        }
        guard engine.requires.shellFormats.contains(context.shellFormat) else {
            return .noUpdate(.unsupportedShellFormat(required: engine.requires.shellFormats, actual: context.shellFormat))
        }
        guard runtime.requires.shellFormats.contains(context.shellFormat) else {
            return .noUpdate(.unsupportedShellFormat(required: runtime.requires.shellFormats, actual: context.shellFormat))
        }
        guard engine.requires.arcBuilds.contains(context.arcBuild) else {
            return .noUpdate(.unsupportedArcBuild(required: engine.requires.arcBuilds, actual: context.arcBuild))
        }
        guard runtime.serial >= engine.requires.runtimeMinimum else {
            return .noUpdate(.runtimeRequirementNotMet(required: engine.requires.runtimeMinimum, actual: runtime.serial))
        }

        let bucket = Rollout.bucket(installID: context.installID, releaseID: manifest.release.id)
        if context.checkKind == .automatic, bucket >= manifest.release.rolloutPercent {
            return .noUpdate(.outsideRollout(bucket: bucket, percent: manifest.release.rolloutPercent))
        }

        return .update(UpdateCandidate(
            release: manifest.release,
            engine: engine,
            runtime: runtime,
            rolloutBucket: bucket
        ))
    }
}
