import Foundation

final class TestHTTPServer {
    let root: URL
    let interruptBytes: Int
    private var process: Process?
    private var stdout: Pipe?
    private(set) var port: Int = 0

    init(root: URL, interruptBytes: Int = 0) {
        self.root = root
        self.interruptBytes = interruptBytes
    }

    func start() throws {
        guard let script = Bundle.module.url(forResource: "test_update_server", withExtension: "py", subdirectory: "Fixtures") else {
            throw TestFailure(description: "missing test server fixture")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = [script.path, root.path]
        var environment = ProcessInfo.processInfo.environment
        environment["U4_INTERRUPT_BYTES"] = String(interruptBytes)
        process.environment = environment
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        let portFile = root.appendingPathComponent(".server-port")
        try? FileManager.default.removeItem(at: portFile)
        process.arguments = [script.path, root.path, portFile.path]
        try process.run()
        self.process = process
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if let data = try? Data(contentsOf: portFile), let value = Int(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) {
                port = value
                return
            }
            if !process.isRunning {
                throw TestFailure(description: "test HTTP server exited during startup")
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        throw TestFailure(description: "test HTTP server did not report a port")
    }

    func url(_ path: String) -> String {
        "http://127.0.0.1:\(port)/\(path)"
    }

    func stop() {
        guard let process else { return }
        if process.isRunning {
            let finished = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in finished.signal() }
            process.terminate()
            if finished.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                _ = finished.wait(timeout: .now() + 1)
            }
            process.terminationHandler = nil
        }
        self.process = nil
        stdout = nil
    }

    deinit {
        stop()
    }
}
