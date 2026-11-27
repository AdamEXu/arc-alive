import Foundation
import Testing
import ArcAliveUpdateCore
@testable import ArcAliveUpdater

private func accessCount(_ fixture: EndToEndFixture, path: String) -> Int {
    let log = (try? Data(contentsOf: fixture.serverRoot.appendingPathComponent(".access-log"))) ?? Data()
    return String(decoding: log, as: UTF8.self).components(separatedBy: .newlines).filter { $0 == path }.count
}

private func lastResult(_ collector: EventCollector) -> [String: Any]? {
    collector.objects().last { $0["event"] as? String == "result" }
}

@Suite(.serialized) struct StoreHardeningTests {
    @Test
    func foreignStoreIsRefusedWithoutWritingState() async throws {
        let fixture = try makeEndToEndFixture(name: "foreign-owner")
        defer { fixture.server.stop() }
        let layout = StoreLayout(root: fixture.store)
        try StateStore.saveMetadata(
            StoreMetadata(ownerUID: getuid() + 1, installID: "foreign", shellFormat: 2, arcBuild: 91_540),
            layout: layout
        )
        let collector = EventCollector()
        let coordinator = fixture.coordinator()
        coordinator.eventEmitter = UpdateEventEmitter { collector.append($0) }
        do {
            _ = try await coordinator.check(manual: true)
            Issue.record("a store owned by another uid must be refused")
        } catch {
        }
        requireEqual(lastResult(collector)?["reason"] as? String, "not_owner")
        requireTrue(!FileManager.default.fileExists(atPath: layout.stateFile.path))
        requireTrue(!FileManager.default.fileExists(atPath: layout.stagingDirectory.path))
    }

    @Test
    func groupWritableStoreIsRefused() async throws {
        let fixture = try makeEndToEndFixture(name: "group-writable")
        defer { fixture.server.stop() }
        try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: fixture.store.path)
        do {
            _ = try await fixture.coordinator().check(manual: true)
            Issue.record("a group-writable store must be refused")
        } catch {
            requireTrue(String(describing: error).contains("writable by other users"), "unexpected error \(error)")
        }
        requireTrue(!FileManager.default.fileExists(atPath: StoreLayout(root: fixture.store).stagingDirectory.path))
    }

    @Test
    func stagingSymlinkIsRefusedAndTargetIsUntouched() async throws {
        let fixture = try makeEndToEndFixture(name: "staging-symlink")
        defer { fixture.server.stop() }
        let victim = fixture.root.appendingPathComponent("victim", isDirectory: true)
        try FileManager.default.createDirectory(at: victim, withIntermediateDirectories: true)
        let precious = victim.appendingPathComponent("precious.txt")
        try Data("keep".utf8).write(to: precious)
        let layout = StoreLayout(root: fixture.store)
        try FileManager.default.createSymbolicLink(atPath: layout.stagingDirectory.path, withDestinationPath: victim.path)
        do {
            _ = try await fixture.coordinator().check(manual: true)
            Issue.record("a symlinked Staging directory must be refused")
        } catch {
        }
        requireTrue(FileManager.default.fileExists(atPath: precious.path))
        requireTrue(!FileManager.default.fileExists(atPath: victim.appendingPathComponent("update.lock").path))
    }

    @Test
    func unreadableStateIsNotOverwrittenByFailureBookkeeping() async throws {
        let fixture = try makeEndToEndFixture(name: "corrupt-state")
        defer { fixture.server.stop() }
        let layout = StoreLayout(root: fixture.store)
        let garbage = Data("{\"version\":2,\"channels\":{\"stable\":{\"highest_manifest_serial\":9}}}".utf8)
        try garbage.write(to: layout.stateFile)
        do {
            _ = try await fixture.coordinator().check(manual: true)
            Issue.record("an unreadable state file must stop the check")
        } catch {
        }
        let after = try Data(contentsOf: layout.stateFile)
        requireEqual(after, garbage)
    }

    @Test
    func failedReplacementKeepsStagedPhase() async throws {
        let fixture = try makeEndToEndFixture(name: "failed-replacement")
        defer { fixture.server.stop() }
        let first = try await fixture.coordinator().check(manual: true)
        requireEqual(first.result, "staged")

        var corrupt = try Data(contentsOf: fixture.engineAsset.zipFile)
        corrupt[corrupt.count - 1] ^= 0xff
        try corrupt.write(to: fixture.serverRoot.appendingPathComponent("engine-corrupt.zip"))
        try fixture.writeManifest(fixture.manifestData(
            serial: 2_026_112_603,
            engineSerial: 2_026_112_605,
            engineURLs: [fixture.server.url("engine-corrupt.zip")]
        ))
        do {
            _ = try await fixture.coordinator().check(manual: true)
            Issue.record("corrupt replacement should fail")
        } catch {
        }
        let status = try fixture.coordinator().status()
        requireEqual(status.state, "staged")
        requireEqual(status.stagedGeneration, 2)
        requireTrue(status.transaction == nil)
    }

    @Test
    func pendingDownloadIsDroppedWhenTheReleaseIsHeld() async throws {
        let fixture = try makeEndToEndFixture(name: "pending-held", interruptBytes: 1024)
        defer { fixture.server.stop() }
        do {
            _ = try await fixture.coordinator().check(manual: true)
            Issue.record("interrupted download should fail")
        } catch {
        }
        guard let pending = try fixture.coordinator().status().transaction else {
            Issue.record("expected a pending transaction")
            return
        }
        let before = accessCount(fixture, path: "/interrupt/engine.zip")

        try fixture.writeManifest(fixture.manifestData(serial: 2_026_112_603, holds: [2_026_112_601]))
        let outcome = try await fixture.coordinator().check(manual: true)
        requireEqual(outcome.result, "no_update")
        requireEqual(outcome.reason, "held")
        requireEqual(accessCount(fixture, path: "/interrupt/engine.zip"), before)
        let status = try fixture.coordinator().status()
        requireTrue(status.transaction == nil)
        requireEqual(status.state, "idle")
        let directory = StoreLayout(root: fixture.store).stagingDirectory.appendingPathComponent(pending.id)
        requireTrue(!FileManager.default.fileExists(atPath: directory.path))
    }

    @Test
    func pendingDownloadIsReplacedByANewerRelease() async throws {
        let fixture = try makeEndToEndFixture(name: "pending-newer", interruptBytes: 1024)
        defer { fixture.server.stop() }
        do {
            _ = try await fixture.coordinator().check(manual: true)
            Issue.record("interrupted download should fail")
        } catch {
        }
        let pendingBefore = try fixture.coordinator().status().transaction
        requireTrue(pendingBefore != nil)

        try fixture.writeManifest(fixture.manifestData(
            serial: 2_026_112_603,
            engineSerial: 2_026_112_605,
            engineURLs: [fixture.server.url("engine.zip")]
        ))
        let outcome = try await fixture.coordinator().check(manual: true)
        requireEqual(outcome.result, "staged")
        requireEqual(outcome.engineSerial, 2_026_112_605)
        let layout = StoreLayout(root: fixture.store)
        requireTrue(!FileManager.default.fileExists(atPath: layout.engineDirectory(serial: 2_026_112_601).path))
    }

    @Test
    func noStageCheckDoesNotResumeAPendingDownload() async throws {
        let fixture = try makeEndToEndFixture(name: "pending-no-stage", interruptBytes: 1024)
        defer { fixture.server.stop() }
        do {
            _ = try await fixture.coordinator().check(manual: true)
            Issue.record("interrupted download should fail")
        } catch {
        }
        let before = accessCount(fixture, path: "/interrupt/engine.zip")
        let outcome = try await fixture.coordinator().check(manual: true, noStage: true)
        requireEqual(outcome.result, "available")
        requireEqual(accessCount(fixture, path: "/interrupt/engine.zip"), before)
        let stillPending = try fixture.coordinator().status().transaction
        requireTrue(stillPending != nil)

        let resumed = try await fixture.coordinator().check(manual: true)
        requireEqual(resumed.result, "staged")
    }

    @Test
    func automaticCheckHonoursBackoffWhileADownloadIsPending() async throws {
        let fixture = try makeEndToEndFixture(name: "pending-backoff", interruptBytes: 1024)
        defer { fixture.server.stop() }
        let coordinator = fixture.coordinator()
        coordinator.options.backoffDelays = [3_600]
        do {
            _ = try await coordinator.check(manual: true)
            Issue.record("interrupted download should fail")
        } catch {
        }
        let before = accessCount(fixture, path: "/interrupt/engine.zip")
        let outcome = try await coordinator.check(manual: false)
        requireEqual(outcome.result, "backoff")
        requireEqual(accessCount(fixture, path: "/interrupt/engine.zip"), before)
    }

    @Test
    func unreachableManifestHostIsReportedAsOffline() async throws {
        let fixture = try makeEndToEndFixture(name: "offline")
        defer { fixture.server.stop() }
        let coordinator = makeCoordinator(store: fixture.store, manifestURL: "http://127.0.0.1:1/stable.json", keys: fixture.keys, tools: fixture.tools)
        let collector = EventCollector()
        coordinator.eventEmitter = UpdateEventEmitter { collector.append($0) }
        do {
            _ = try await coordinator.check(manual: true)
            Issue.record("unreachable host should fail")
        } catch {
        }
        requireEqual(lastResult(collector)?["reason"] as? String, "offline")
        let lastError = try coordinator.status().lastError
        requireEqual(lastError, "offline")
    }
}

struct ProcessRunnerTests {
    @Test
    func processTimeoutTerminatesAStuckChild() throws {
        let started = Date()
        let result = try ProcessRunner.run(
            URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "sleep 30"],
            timeout: 0.1
        )
        requireTrue(result.timedOut)
        requireTrue(Date().timeIntervalSince(started) < 5)
    }
}

struct ExtractionCapAndMachOTests {
    @Test
    func machODetectionCoversThinAndFat32And64BitMagics() throws {
        let root = try makeTempDirectory("macho-magic")
        let magics: [[UInt8]] = [
            [0xfe, 0xed, 0xfa, 0xce], [0xce, 0xfa, 0xed, 0xfe],
            [0xfe, 0xed, 0xfa, 0xcf], [0xcf, 0xfa, 0xed, 0xfe],
            [0xca, 0xfe, 0xba, 0xbe], [0xbe, 0xba, 0xfe, 0xca],
            [0xca, 0xfe, 0xba, 0xbf], [0xbf, 0xba, 0xfe, 0xca]
        ]
        for (index, magic) in magics.enumerated() {
            let file = root.appendingPathComponent("magic-\(index)")
            try Data(magic + [0, 0, 0, 0]).write(to: file)
            requireTrue(FileUtilities.isMachO(at: file), "magic \(index) was not detected")
        }
        let text = root.appendingPathComponent("text")
        try Data("not macho".utf8).write(to: text)
        requireTrue(!FileUtilities.isMachO(at: text))
    }

    @Test
    func extractionCapRejectsOversizedArchive() throws {
        let root = try makeTempDirectory("extract-cap")
        let payload = root.appendingPathComponent("payload", isDirectory: true)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 18 * 1024 * 1024).write(to: payload.appendingPathComponent("large.bin"))
        let zip = root.appendingPathComponent("large.zip")
        try requireProcess("/usr/bin/ditto", ["-c", "-k", payload.path, zip.path])
        let output = root.appendingPathComponent("output", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        requireThrows(try FileUtilities.extractZip(zip, into: output, expectedUnpackedBytes: 1024 * 1024)) { error in
            guard let cap = error as? UnpackedSizeCapExceeded else {
                Issue.record("unexpected error \(error)")
                return
            }
            requireEqual(cap.expected, FileUtilities.extractionHardLimit(forDeclaredUnpackedBytes: 1024 * 1024))
            requireTrue(cap.actual > cap.expected)
        }
    }

    @Test
    func extractionIgnoresTransientOvershootWithinTheHardLimitSlack() throws {
        let output = try makeTempDirectory("extraction-race")
        let declared = UInt64(1024 * 1024)
        let script = """
        cd "$1"
        dd if=/dev/zero of=final bs=1024 count=1024 status=none
        dd if=/dev/zero of=transient bs=1024 count=2048 status=none
        sleep 0.3
        rm transient
        """
        requireNoThrow(try FileUtilities.runExtractionProcess(
            URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script, "sh", output.path],
            directory: output,
            expectedUnpackedBytes: declared
        ))
        let actualSize = try FileUtilities.directorySize(at: output)
        requireEqual(actualSize, declared)
    }
}

struct ExtractionSanitizerTests {
    @Test
    func symlinkContainmentIsLexical() {
        requireTrue(FileUtilities.symlinkStaysInside(linkPath: "Versions/Current", target: "A"))
        requireTrue(FileUtilities.symlinkStaysInside(linkPath: "ArcCore", target: "Versions/Current/ArcCore"))
        requireTrue(FileUtilities.symlinkStaysInside(linkPath: "a/b/link", target: "../c"))
        requireTrue(!FileUtilities.symlinkStaysInside(linkPath: "link", target: "../outside"))
        requireTrue(!FileUtilities.symlinkStaysInside(linkPath: "a/link", target: "../../outside"))
        requireTrue(!FileUtilities.symlinkStaysInside(linkPath: "link", target: "/etc/passwd"))
        requireTrue(!FileUtilities.symlinkStaysInside(linkPath: "link", target: ""))
    }

    @Test
    func sanitizerRejectsEscapingSymlinks() throws {
        let root = try makeTempDirectory("sanitize-escape")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("bin/tool").path, withDestinationPath: "/usr/bin/true")
        requireThrows(try FileUtilities.sanitizeExtractedTree(at: root))
    }

    @Test
    func sanitizerNormalizesModes() throws {
        let root = try makeTempDirectory("sanitize-modes")
        let directory = root.appendingPathComponent("private", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let tool = directory.appendingPathComponent("tool")
        let data = directory.appendingPathComponent("data")
        try Data("#!/bin/sh\n".utf8).write(to: tool)
        try Data("x".utf8).write(to: data)
        chmod(tool.path, 0o4777)
        chmod(data.path, 0o666)
        chmod(directory.path, 0o700)
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("link").path, withDestinationPath: "private/tool")
        try FileUtilities.sanitizeExtractedTree(at: root)
        func mode(_ url: URL) -> mode_t {
            var status = stat()
            lstat(url.path, &status)
            return status.st_mode & 0o7777
        }
        requireEqual(mode(tool), 0o755)
        requireEqual(mode(data), 0o644)
        requireEqual(mode(directory), 0o755)
    }
}
