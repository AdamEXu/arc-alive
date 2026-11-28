import Darwin
import Foundation
import ArcAliveUpdateCore
import ArcAliveUpdater

struct CLIError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

struct CLIConfiguration {
    var command: String = ""
    var store = URL(fileURLWithPath: StoreLocation.root)
    var manual = false
    var noStage = false
    var noManifestRefresh = false
    var offline = false
    var events = false
    var json = false
    var channel = "stable"
    var manifestURLs: [String] = []
    var runtimePayload: URL?
    var seedManifest: URL?
    var arcBuild: UInt64?
    var logFile = UpdateLogger.defaultFile()
    var checkEngineScript: URL?
    var arcBinary: URL?
    var pid: Int32?
    var waitPID: Int32?
    var profileDirectory = UserStateStore.defaultProfileDirectory()
    var userStateFile = UserStateStore.defaultUserStateFile()
    var backupRoot = UserStateStore.defaultBackupRoot()
    var arcApplication = URL(fileURLWithPath: "/Applications/Arc.app")
    #if TESTING
    var openExecutable: URL?
    var allowInsecureLocalhost = false
    var skipSignatureVerification = false
    var skipEngineCompatibility = false
    var skipDLLoadCheck = false
    var testRootKeysFile: URL?
    #endif
}

enum CLIOutput {
    static func encode(_ value: some Encodable) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(value), let text = String(data: data, encoding: .utf8) else {
            return "{\"schema\":1,\"ok\":false,\"error\":\"JSON encoding failed\"}"
        }
        return text
    }
}

func performEngineLoadCheck(arguments: [String]) -> Never {
    guard arguments.count == 2 else {
        FileHandle.standardError.write(Data("usage: arc-alive-update \(ArtifactVerifier.engineLoadCheckCommand) ENGINE_BINARY\n".utf8))
        exit(2)
    }
    if dlopen(arguments[1], RTLD_NOW | RTLD_LOCAL) != nil {
        exit(0)
    }
    let message = dlerror().map { String(cString: $0) } ?? "unknown dlopen error"
    FileHandle.standardError.write(Data("\(message)\n".utf8))
    exit(1)
}

struct ErrorOutput: Codable {
    var schema = 1
    var command: String
    var ok = false
    var error: String
}

func parseArguments(_ arguments: [String]) throws -> CLIConfiguration {
    var configuration = CLIConfiguration()
    var iterator = arguments.makeIterator()
    guard let command = iterator.next() else {
        throw CLIError(message: usage())
    }
    configuration.command = command

    func value(_ option: String) throws -> String {
        guard let value = iterator.next() else {
            throw CLIError(message: "missing value for \(option)\n\(usage())")
        }
        return value
    }

    while let argument = iterator.next() {
        switch argument {
        case "--store":
            configuration.store = URL(fileURLWithPath: try value(argument)).standardizedFileURL
        case "--manual":
            configuration.manual = true
        case "--kind":
            let kind = try value(argument)
            guard kind == "automatic" || kind == "manual" else {
                throw CLIError(message: "--kind must be automatic or manual")
            }
            configuration.manual = kind == "manual"
        case "--no-stage":
            configuration.noStage = true
        case "--no-manifest-refresh":
            configuration.noManifestRefresh = true
        case "--offline":
            configuration.offline = true
        case "--events":
            configuration.events = true
        case "--json":
            configuration.json = true
        case "--channel":
            configuration.channel = try value(argument)
        case "--manifest-url":
            configuration.manifestURLs.append(try value(argument))
        case "--runtime":
            configuration.runtimePayload = URL(fileURLWithPath: try value(argument))
        case "--seed-manifest":
            configuration.seedManifest = URL(fileURLWithPath: try value(argument))
        case "--arc-build":
            guard let build = UInt64(try value(argument)) else {
                throw CLIError(message: "--arc-build must be a positive integer")
            }
            configuration.arcBuild = build
        case "--check-engine-script":
            configuration.checkEngineScript = URL(fileURLWithPath: try value(argument))
        case "--arc-binary":
            configuration.arcBinary = URL(fileURLWithPath: try value(argument))
        case "--pid":
            guard let pid = Int32(try value(argument)), pid > 0 else {
                throw CLIError(message: "--pid must be a positive integer")
            }
            configuration.pid = pid
        case "--wait-pid":
            guard let pid = Int32(try value(argument)), pid > 0 else {
                throw CLIError(message: "--wait-pid must be a positive integer")
            }
            configuration.waitPID = pid
        case "--profile":
            configuration.profileDirectory = URL(fileURLWithPath: try value(argument))
        case "--user-state":
            configuration.userStateFile = URL(fileURLWithPath: try value(argument))
        case "--backup-root":
            configuration.backupRoot = URL(fileURLWithPath: try value(argument))
        case "--arc-app":
            configuration.arcApplication = URL(fileURLWithPath: try value(argument))
        #if TESTING
        case "--test-open-executable":
            configuration.openExecutable = URL(fileURLWithPath: try value(argument))
        #endif
        #if TESTING
        case "--allow-insecure-localhost":
            configuration.allowInsecureLocalhost = true
        #endif
        case "--log-file":
            configuration.logFile = URL(fileURLWithPath: try value(argument))
        #if TESTING
        case "--test-skip-signature-verification":
            configuration.skipSignatureVerification = true
        case "--test-skip-engine-compatibility":
            configuration.skipEngineCompatibility = true
        case "--test-skip-dlopen":
            configuration.skipDLLoadCheck = true
        case "--test-root-keys":
            configuration.testRootKeysFile = URL(fileURLWithPath: try value(argument))
        #endif
        case "--help", "-h":
            throw CLIError(message: usage())
        default:
            throw CLIError(message: "unknown argument \(argument)\n\(usage())")
        }
    }
    return configuration
}

func usage() -> String {
    var text = """
    usage: arc-alive-update <command> [options]
      install         create the store and install the first generation
      check           fetch, verify, download and stage an update
      activate        activate the staged generation when Arc is not running
      backup-profile  clone the Arc profile before a new engine first runs
      supervise       watch a probationary Arc process
      commit          commit a healthy probationary generation
      rollback        switch back to the previous generation
      relaunch        wait for Arc to exit and open it again
      cleanup         prune unreferenced generations, engines and runtimes
      status          print machine-readable update state

    options:
      --store PATH                    store root, default \(StoreLocation.root)
      --runtime PATH                  runtime payload for install
      --seed-manifest PATH            signed seed manifest for install
      --arc-build BUILD               Arc build for install
      --kind automatic|manual       check kind, default automatic
      --manual                        alias for --kind manual
      --no-stage                    report an available update without downloading it
      --no-manifest-refresh         activate: use only the cached manifest, no network
      --offline                     install: use only the seed manifest, no manifest fetch
      --events                      write newline-delimited JSON progress events
      --json                        print machine-readable status
      --channel NAME                  stable or beta, default stable
      --manifest-url URL              override manifest URL, fallback order preserved
      --check-engine-script PATH      engine compatibility script
      --arc-binary PATH               reference Arc binary for compatibility checks
      --log-file PATH                 update log path
      --pid PID                       supervised Arc process id
      --wait-pid PID                  Arc process id relaunch waits for
      --profile PATH                  Arc profile directory
      --user-state PATH               per-user update state path
      --backup-root PATH              profile backup directory
      --arc-app PATH                  Arc application opened after relaunch or rollback
    """
    #if TESTING
    text += """

      test build options:
        --allow-insecure-localhost      permit http URLs on localhost for tests
        --test-root-keys PATH           load test trust anchors from a JSON file
        --test-skip-signature-verification
                                        skip artifact signature verification in test builds
        --test-skip-engine-compatibility
                                        skip engine compatibility verification in test builds
        --test-skip-dlopen              skip the isolated engine load check in test builds
        --test-open-executable PATH     open replacement for lifecycle tests
    """
    #endif
    return text
}

func defaultArcBinary(arcApplication: URL) -> URL {
    arcApplication.appendingPathComponent("Contents/MacOS/Arc")
}

func defaultCheckEngineScript() -> URL? {
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let runtimeRoot = executable.deletingLastPathComponent().deletingLastPathComponent()
    let script = runtimeRoot.appendingPathComponent("check-engine.sh")
    return FileManager.default.isExecutableFile(atPath: script.path) ? script : nil
}

#if TESTING
func loadTestRootKeys(from url: URL) throws -> [Ed25519PublicKey] {
    let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
    var encodedKeys: [String] = []
    if let array = object as? [String] {
        encodedKeys = array
    } else if let dictionary = object as? [String: Any] {
        if let array = dictionary["root_keys"] as? [String] {
            encodedKeys = array
        } else if let keys = dictionary["keys"] as? [String: Any] {
            for name in keys.keys.sorted() where name.hasPrefix("root") {
                if let entry = keys[name] as? [String: String], let publicKey = entry["public"] {
                    encodedKeys.append(publicKey)
                }
            }
        }
    }
    guard !encodedKeys.isEmpty else {
        throw CLIError(message: "no test root public keys found in \(url.path)")
    }
    return try encodedKeys.map { try Ed25519PublicKey(base64Encoded: $0) }
}
#endif

func makeVerificationParts(_ configuration: CLIConfiguration) throws -> (rootKeys: [Ed25519PublicKey], http: HTTPClientOptions, tools: VerificationTools) {
    var allowInsecureLocalhost = false
    var skipSignatureVerification = false
    var skipEngineCompatibility = false
    var skipDLLoadCheck = false
    var rootKeys = TrustAnchors.production
    #if TESTING
    allowInsecureLocalhost = configuration.allowInsecureLocalhost
    skipSignatureVerification = configuration.skipSignatureVerification
    skipEngineCompatibility = configuration.skipEngineCompatibility
    skipDLLoadCheck = configuration.skipDLLoadCheck
    if let testRootKeysFile = configuration.testRootKeysFile {
        rootKeys = try loadTestRootKeys(from: testRootKeysFile)
    }
    if (skipSignatureVerification || skipEngineCompatibility || skipDLLoadCheck), !allowInsecureLocalhost {
        throw CLIError(message: "test validation overrides require --allow-insecure-localhost")
    }
    #endif
    var http = HTTPClientOptions(
        allowInsecureLocalhost: allowInsecureLocalhost,
        allowsExpensiveNetworkAccess: configuration.manual,
        allowsConstrainedNetworkAccess: configuration.manual
    )
    #if TESTING
    if ProcessInfo.processInfo.environment["ARC_ALIVE_UPDATE_TEST_FAST"] == "1" {
        http.retryDelays = [0]
        http.requestTimeout = 5
        http.resourceTimeout = 30
    }
    #endif
    let checkEngineScript = configuration.checkEngineScript ?? defaultCheckEngineScript()
    let arcBinary = configuration.arcBinary ?? defaultArcBinary(arcApplication: configuration.arcApplication)
    let tools = VerificationTools(
        checkEngineScript: checkEngineScript,
        arcBinary: arcBinary,
        verifyCodeSignatures: !skipSignatureVerification,
        verifyEngineCompatibility: !skipEngineCompatibility,
        performDLCheck: !skipDLLoadCheck,
        engineLoadCheckHelper: Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
    )
    return (rootKeys, http, tools)
}

func makeCoordinator(_ configuration: CLIConfiguration) throws -> UpdateCoordinator {
    let parts = try makeVerificationParts(configuration)
    let options = UpdaterOptions(
        channel: configuration.channel,
        manifestURLs: configuration.manifestURLs.isEmpty ? nil : configuration.manifestURLs,
        rootKeys: parts.rootKeys,
        http: parts.http,
        verificationTools: parts.tools,
        logger: UpdateLogger(file: configuration.logFile)
    )
    return UpdateCoordinator(storeRoot: configuration.store, options: options)
}

func makeInstaller(_ configuration: CLIConfiguration) throws -> StoreInstaller {
    guard let runtimePayload = configuration.runtimePayload else {
        throw CLIError(message: "install requires --runtime")
    }
    guard let seedManifest = configuration.seedManifest else {
        throw CLIError(message: "install requires --seed-manifest")
    }
    guard let arcBuild = configuration.arcBuild, arcBuild > 0 else {
        throw CLIError(message: "install requires --arc-build")
    }
    let parts = try makeVerificationParts(configuration)
    let options = InstallOptions(
        runtimePayload: runtimePayload,
        seedManifest: seedManifest,
        arcBuild: arcBuild,
        channel: configuration.channel,
        manifestURLs: configuration.manifestURLs.isEmpty ? nil : configuration.manifestURLs,
        offline: configuration.offline,
        rootKeys: parts.rootKeys,
        http: parts.http,
        verificationTools: parts.tools,
        logger: UpdateLogger(file: configuration.logFile)
    )
    return StoreInstaller(storeRoot: configuration.store, options: options)
}


func makeLifecycle(_ configuration: CLIConfiguration) throws -> UpdateLifecycle {
    let parts = try makeVerificationParts(configuration)
    var options = LifecycleOptions(
        logger: UpdateLogger(file: configuration.logFile),
        profileDirectory: configuration.profileDirectory,
        userStateFile: configuration.userStateFile,
        backupRoot: configuration.backupRoot,
        arcApplication: configuration.arcApplication,
        channel: configuration.channel,
        manifestURLs: configuration.manifestURLs.isEmpty ? nil : configuration.manifestURLs,
        rootKeys: parts.rootKeys,
        http: parts.http,
        allowsActivationManifestRefresh: !configuration.noManifestRefresh
    )
    #if TESTING
    if let openExecutable = configuration.openExecutable {
        options.openExecutable = openExecutable
    }
    if let value = ProcessInfo.processInfo.environment["ARC_ALIVE_UPDATE_TEST_RELAUNCH_TIMEOUT"], let timeout = TimeInterval(value) {
        options.relaunchTimeout = timeout
    }
    if let value = ProcessInfo.processInfo.environment["ARC_ALIVE_UPDATE_TEST_POLL_INTERVAL"], let interval = TimeInterval(value) {
        options.pollInterval = interval
    }
    #endif
    let lifecycle = UpdateLifecycle(storeRoot: configuration.store, options: options)
    #if TESTING
    if let name = ProcessInfo.processInfo.environment["ARC_ALIVE_UPDATE_FAULT"] {
        lifecycle.crashFaultPoint = FaultPoint(rawValue: name) ?? faultPointFromSnakeCase(name)
    }
    #endif
    return lifecycle
}

func faultPointFromSnakeCase(_ name: String) -> FaultPoint? {
    switch name {
    case "after_download": .afterDownload
    case "after_extraction": .afterExtraction
    case "before_generation_rename": .beforeGenerationRename
    case "after_generation_rename": .afterGenerationRename
    case "before_activation_rename": .beforeActivationRename
    case "after_activation_rename": .afterActivationRename
    case "after_backup_copy": .afterBackupCopy
    case "before_rollback_rename": .beforeRollbackRename
    case "after_rollback_rename": .afterRollbackRename
    case "after_profile_moved_aside": .afterProfileMovedAside
    case "before_commit_state": .beforeCommitState
    default: nil
    }
}

func runLifecycleCommand(_ configuration: CLIConfiguration, _ body: (UpdateLifecycle) throws -> LifecycleOutput) -> Int32 {
    do {
        let lifecycle = try makeLifecycle(configuration)
        let output = try body(lifecycle)
        print(CLIOutput.encode(output))
        return 0
    } catch UpdaterError.lockBusy {
        print(errorJSON(command: configuration.command, error: UpdaterError.lockBusy))
        return 3
    } catch {
        print(errorJSON(command: configuration.command, error: error))
        return 1
    }
}

func errorJSON(command: String, error: Error) -> String {
    CLIOutput.encode(ErrorOutput(command: command, error: String(describing: error)))
}

private var terminationSignalSource: DispatchSourceSignal?

func installCancellationHandler() -> CancellationFlag {
    signal(SIGPIPE, SIG_IGN)
    signal(SIGTERM, SIG_IGN)
    let flag = CancellationFlag()
    let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .global())
    source.setEventHandler {
        flag.cancel()
    }
    source.activate()
    terminationSignalSource = source
    return flag
}

func configureRuntime(_ coordinator: UpdateCoordinator, configuration: CLIConfiguration, cancellation: CancellationFlag) {
    coordinator.options.isCancelled = { cancellation.isCancelled }
    coordinator.options.http.isCancelled = { cancellation.isCancelled }
    if configuration.events {
        coordinator.eventEmitter = UpdateEventEmitter { line in
            print(line)
            fflush(stdout)
        }
    }
}

@main
struct ArcAliveUpdateCommand {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == ArtifactVerifier.engineLoadCheckCommand {
            performEngineLoadCheck(arguments: arguments)
        }
        do {
            let configuration = try parseArguments(arguments)
            let cancellation = installCancellationHandler()
            switch configuration.command {
            case "check":
                let coordinator = try makeCoordinator(configuration)
                configureRuntime(coordinator, configuration: configuration, cancellation: cancellation)
                do {
                    let outcome = try await coordinator.check(manual: configuration.manual, noStage: configuration.noStage)
                    if !configuration.events {
                        print(CLIOutput.encode(outcome))
                    }
                } catch {
                    if !configuration.events {
                        print(errorJSON(command: "check", error: error))
                    }
                    if case UpdaterError.lockBusy = error {
                        exit(3)
                    }
                    exit(1)
                }
            case "status":
                let coordinator = try makeCoordinator(configuration)
                configureRuntime(coordinator, configuration: configuration, cancellation: cancellation)
                let output = try coordinator.status()
                print(CLIOutput.encode(output))
            case "install":
                let installer = try makeInstaller(configuration)
                do {
                    let result = try await installer.install()
                    print(CLIOutput.encode(result))
                } catch {
                    print(errorJSON(command: "install", error: error))
                    exit(1)
                }
            case "activate":
                exit(runLifecycleCommand(configuration) { try $0.activate(callerPID: configuration.pid) })
            case "backup-profile":
                exit(runLifecycleCommand(configuration) { try $0.backupProfile() })
            case "supervise":
                guard let pid = configuration.pid else {
                    print(errorJSON(command: configuration.command, error: CLIError(message: "supervise requires --pid")))
                    exit(2)
                }
                exit(runLifecycleCommand(configuration) { try $0.supervise(pid: pid) })
            case "commit":
                exit(runLifecycleCommand(configuration) { try $0.commit() })
            case "rollback":
                exit(runLifecycleCommand(configuration) { try $0.rollback() })
            case "relaunch":
                guard let pid = configuration.waitPID else {
                    print(errorJSON(command: configuration.command, error: CLIError(message: "relaunch requires --wait-pid")))
                    exit(2)
                }
                exit(runLifecycleCommand(configuration) { try $0.relaunch(waitPID: pid) })
            case "cleanup":
                exit(runLifecycleCommand(configuration) { try $0.cleanup() })
            default:
                print(errorJSON(command: configuration.command, error: CLIError(message: usage())))
                exit(2)
            }
        } catch {
            print(errorJSON(command: arguments.first ?? "", error: error))
            exit(2)
        }
    }
}
