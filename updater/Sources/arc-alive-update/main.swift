import Foundation
import ArcAliveUpdateCore
import ArcAliveUpdater

struct CLIError: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
}

struct CLIConfiguration {
    var command: String = ""
    var store = URL(fileURLWithPath: "/Users/Shared/Arc Alive")
    var manual = false
    var noStage = false
    var events = false
    var json = false
    var channel = "stable"
    var manifestURLs: [String] = []
    var allowInsecureLocalhost = false
    var logFile = UpdateLogger.defaultFile()
    var checkEngineScript: URL?
    var arcBinary: URL?
    var skipSignatureVerification = false
    var skipEngineCompatibility = false
    var skipDLLoadCheck = false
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
        case "--events":
            configuration.events = true
        case "--json":
            configuration.json = true
        case "--channel":
            configuration.channel = try value(argument)
        case "--manifest-url":
            configuration.manifestURLs.append(try value(argument))
        case "--allow-insecure-localhost":
            configuration.allowInsecureLocalhost = true
        case "--log-file":
            configuration.logFile = URL(fileURLWithPath: try value(argument))
        case "--check-engine-script":
            configuration.checkEngineScript = URL(fileURLWithPath: try value(argument))
        case "--arc-binary":
            configuration.arcBinary = URL(fileURLWithPath: try value(argument))
        case "--test-skip-signature-verification":
            configuration.skipSignatureVerification = true
        case "--test-skip-engine-compatibility":
            configuration.skipEngineCompatibility = true
        case "--test-skip-dlopen":
            configuration.skipDLLoadCheck = true
        case "--help", "-h":
            throw CLIError(message: usage())
        default:
            throw CLIError(message: "unknown argument \(argument)\n\(usage())")
        }
    }
    return configuration
}

func usage() -> String {
    """
    usage: arc-alive-update <command> [options]
      check     fetch, verify, download and stage an update
      status    print machine-readable update state

    options:
      --store PATH                    store root, default /Users/Shared/Arc Alive
      --kind automatic|manual       check kind, default automatic
      --manual                        alias for --kind manual
      --no-stage                    report an available update without downloading it
      --events                      write newline-delimited JSON progress events
      --json                        print machine-readable status
      --channel NAME                  stable or beta, default stable
      --manifest-url URL              override manifest URL, repeatable, fallback order preserved
      --allow-insecure-localhost      permit http URLs on localhost for tests
      --log-file PATH                 update log path
      --check-engine-script PATH      engine compatibility script
      --arc-binary PATH               reference Arc binary for compatibility checks
    """
}

func defaultArcBinary() -> URL {
    FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Arc Alive/Arc-original.app/Contents/MacOS/Arc")
}

func defaultCheckEngineScript() -> URL? {
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let runtimeRoot = executable.deletingLastPathComponent().deletingLastPathComponent()
    let script = runtimeRoot.appendingPathComponent("check-engine.sh")
    return FileManager.default.isExecutableFile(atPath: script.path) ? script : nil
}

func makeCoordinator(_ configuration: CLIConfiguration) throws -> UpdateCoordinator {
    if (configuration.skipSignatureVerification || configuration.skipEngineCompatibility || configuration.skipDLLoadCheck),
       !configuration.allowInsecureLocalhost {
        throw CLIError(message: "test validation overrides require --allow-insecure-localhost")
    }
    var http = HTTPClientOptions(
        allowInsecureLocalhost: configuration.allowInsecureLocalhost,
        allowsExpensiveNetworkAccess: configuration.manual,
        allowsConstrainedNetworkAccess: configuration.manual
    )
    if ProcessInfo.processInfo.environment["ARC_ALIVE_UPDATE_TEST_FAST"] == "1" {
        http.retryDelays = [0]
        http.requestTimeout = 5
        http.resourceTimeout = 30
    }
    let tools = VerificationTools(
        checkEngineScript: configuration.checkEngineScript ?? defaultCheckEngineScript(),
        arcBinary: configuration.arcBinary ?? defaultArcBinary(),
        verifyCodeSignatures: !configuration.skipSignatureVerification,
        verifyEngineCompatibility: !configuration.skipEngineCompatibility,
        performDLCheck: !configuration.skipDLLoadCheck
    )
    let options = UpdaterOptions(
        channel: configuration.channel,
        manifestURLs: configuration.manifestURLs.isEmpty ? nil : configuration.manifestURLs,
        rootKeys: TrustAnchors.production,
        http: http,
        verificationTools: tools,
        logger: UpdateLogger(file: configuration.logFile)
    )
    return UpdateCoordinator(storeRoot: configuration.store, options: options)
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
            case "install", "activate", "backup-profile", "supervise", "commit", "rollback", "relaunch", "cleanup":
                print(errorJSON(command: configuration.command, error: UpdaterError.commandUnavailable(configuration.command)))
                exit(2)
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
