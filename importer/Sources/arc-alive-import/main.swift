import ArcAliveImport
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)

let usage = """
usage: arc-alive-import detect [--home DIR]
       arc-alive-import dia [--home DIR] [--log-file FILE] [--arc-app APP] [--dia-app APP]
       arc-alive-import restore [--home DIR] [--log-file FILE]
       arc-alive-import recover [--home DIR] [--log-file FILE]
       arc-alive-import status [--home DIR]
"""

struct Arguments {
    var command: String
    var home = URL(fileURLWithPath: NSHomeDirectory())
    var logFile: String?
    var arcApp: String? = "/Applications/Arc.app"
    var diaApp: String?
    var keychain: String?
    var labelKey: Data?
    var skipProcessCheck = false
    var noUI = false

    init(_ argv: [String]) throws {
        guard let first = argv.first else { throw ImportError.usage(usage) }
        command = first
        var index = 1
        func value() throws -> String {
            index += 1
            guard index < argv.count else { throw ImportError.usage("\(argv[index - 1]) needs a value") }
            return argv[index]
        }
        while index < argv.count {
            switch argv[index] {
            case "--home": home = URL(fileURLWithPath: try value())
            case "--log-file": logFile = try value()
            case "--arc-app": arcApp = try value()
            case "--dia-app": diaApp = try value()
            #if TESTING
            case "--test-keychain": keychain = try value()
            case "--test-label-key-hex": labelKey = Data(hex: try value())
            case "--test-skip-process-check": skipProcessCheck = true
            case "--test-no-ui": noUI = true
            #endif
            default: throw ImportError.usage("unknown option \(argv[index])\n\(usage)")
            }
            index += 1
        }
    }
}

extension Data {
    init?(hex: String) {
        guard hex.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}

func run() -> Int32 {
    let arguments: Arguments
    do {
        arguments = try Arguments(Array(CommandLine.arguments.dropFirst()))
    } catch {
        FileHandle.standardError.write(Data("\(error)\n".utf8))
        return 2
    }
    let paths = ArcWriter.Paths(home: arguments.home)
    let log = ImportLog(path: arguments.logFile)

    switch arguments.command {
    case "detect":
        return DiaReader.isInstalled(home: arguments.home) ? 0 : 1

    case "status":
        guard let data = FileManager.default.contents(atPath: paths.record.path) else {
            print("{}")
            return 0
        }
        print(String(decoding: data, as: UTF8.self))
        return 0

    case "restore", "recover":
        guard let record = ImportRecord.load(from: paths.record) else {
            log.log("nothing to restore")
            return 0
        }
        if arguments.command == "recover", record.state != .placing { return 0 }
        do {
            let lock = try ImportLock(support: paths.support)
            defer { lock.release() }
            let processes: ProcessChecker = arguments.skipProcessCheck ? NoProcessChecker() : SystemProcessChecker()
            let writer = ArcWriter(paths: paths, secrets: NoSecrets(), processes: processes, log: log, arcApp: nil)
            let hadAside = record.aside.map { FileManager.default.fileExists(atPath: $0) } ?? false
            let keychainChanged = try writer.restore(record)
            if hadAside {
                print(keychainChanged
                      ? "Your earlier Arc data is back, but its saved passwords and sign-ins may not work: Arc's keychain item now holds the key of the browser you imported from."
                      : "Your earlier Arc data is back.")
            }
            return 0
        } catch let error as ImportError {
            log.log("restore failed: \(error)")
            return error.exitCode
        } catch {
            log.log("restore failed: \(error)")
            return 1
        }

    case "dia":
        do {
            try FileManager.default.createDirectory(at: paths.support, withIntermediateDirectories: true)
            let lock = try ImportLock(support: paths.support)
            defer { lock.release() }
            ArcWriter.removeStaleWorkFolders(paths: paths, except: nil, log: log)
            var template = Array(paths.support.appendingPathComponent("import.XXXXXX").path.utf8CString)
            guard mkdtemp(&template) != nil else { throw ImportError.fileSystem("cannot create a work folder in \(paths.support.path)") }
            let workURL = URL(fileURLWithPath: String(cString: template))
            defer { try? FileManager.default.removeItem(at: workURL) }

            let secrets = try SecurityKeychainStore(keychainPath: arguments.keychain, allowInteraction: !arguments.noUI)
            let processes: ProcessChecker = arguments.skipProcessCheck ? NoProcessChecker() : SystemProcessChecker()
            let reader = DiaReader(
                options: .init(home: arguments.home, appPath: arguments.diaApp.map(URL.init(fileURLWithPath:)),
                               workDirectory: workURL, labelKeyOverride: arguments.labelKey),
                secrets: secrets, log: log)
            let arcApp = arguments.arcApp.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
            let writer = ArcWriter(paths: paths, secrets: secrets, processes: processes, log: log, arcApp: arcApp)
            log.log("arc-alive-import \(arguments.command), SQLCipher \(SQLCipherDatabase.cipherVersion ?? "unknown"), work \(workURL.path)")
            let importer = Importer(reader: reader, writer: writer, processes: processes, log: log,
                                    helperGrace: arguments.skipProcessCheck ? 0 : 30) { line in
                if !arguments.noUI { print(line) }
            }
            let outcome = try importer.run(workDirectory: workURL)
            log.log("imported \(outcome.snapshot.workspaceCount) spaces and \(outcome.snapshot.tabCount) tabs")
            return 0
        } catch let error as ImportError {
            log.log("failed: \(error)")
            return error.exitCode
        } catch {
            log.log("failed: \(error)")
            return 1
        }

    default:
        FileHandle.standardError.write(Data("\(usage)\n".utf8))
        return 2
    }
}

struct NoSecrets: SecretStore {
    func readSecret(service: String, account: String) throws -> Data { throw ImportError.usage("no keychain access in this command") }
    func replaceSecret(service: String, account: String, secret: Data, trustedApps: [String]) throws -> SecretReplacement {
        throw ImportError.usage("no keychain access in this command")
    }
}

exit(run())
