import Foundation
import ArcAliveReleaseTool

do {
    let output = try ArcAliveReleaseToolCLI.run(arguments: Array(CommandLine.arguments.dropFirst()))
    if !output.isEmpty {
        print(output, terminator: "")
    }
} catch {
    FileHandle.standardError.write(Data("error: \(error)\n".utf8))
    exit(2)
}
