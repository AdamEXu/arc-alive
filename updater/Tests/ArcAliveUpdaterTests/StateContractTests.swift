import Foundation
import Testing
@testable import ArcAliveUpdater

@Suite(.serialized) struct StateContractTests {
    private static let repositoryRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        return formatter.string(from: date)
    }

    private static func wholeSeconds(_ offset: TimeInterval) -> Date {
        Date(timeIntervalSince1970: (Date().timeIntervalSince1970 + offset).rounded(.down))
    }

    private static func buildHarness(in directory: URL) throws -> URL {
        let headers = directory.appendingPathComponent("headers", isDirectory: true)
        try FileManager.default.createDirectory(at: headers, withIntermediateDirectories: true)
        try Data("#define ARC_ALIVE_STORE_ROOT @\"/nonexistent/arc-alive-contract-store\"\n".utf8)
            .write(to: headers.appendingPathComponent("store_root.h"))
        let output = directory.appendingPathComponent("state-contract-harness")
        let source = repositoryRoot.appendingPathComponent("src").path
        let result = try runProcess("/usr/bin/clang", [
            "-fobjc-arc", "-fmodules", "-O1", "-Wall", "-mmacosx-version-min=13.0",
            "-I", headers.path, "-I", source, "-framework", "Foundation",
            "-o", output.path,
            repositoryRoot.appendingPathComponent("tests/state-contract-harness.m").path,
            repositoryRoot.appendingPathComponent("src/updatestandin.m").path
        ])
        guard result.status == 0 else {
            throw TestFailure(description: "harness build failed: \(result.stderr)")
        }
        return output
    }

    private static func makeStore(_ root: URL, generations: [(Int, UInt64, String, UInt64, Bool?)], active: Int) throws -> StoreLayout {
        let layout = StoreLayout(root: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        try StateStore.saveMetadata(StoreMetadata(ownerUID: getuid(), installID: "contract"), layout: layout)
        for (number, serial, release, build, critical) in generations {
            let directory = layout.generationDirectory(number)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let metadata = GenerationMetadata(engineSerial: serial, engineName: "engine-\(serial)", engineChromium: "159.0.0.0", runtimeSerial: 1,
                                              runtimeVersion: "1", releaseID: release, releaseBuild: build, releaseTitle: "Arc Alive \(release)",
                                              critical: critical, createdAt: wholeSeconds(-7200))
            try StateStore.saveGenerationMetadata(metadata, at: directory.appendingPathComponent("generation.json"))
        }
        try FileManager.default.createSymbolicLink(atPath: layout.activeLink.path, withDestinationPath: "Generations/\(active)")
        return layout
    }

    private static func profileBackup() -> ProfileBackupState {
        let entries = [
            ProfileFingerprintEntry(path: "Default/History", exists: true, type: "file", size: 4096, inode: 77, mtimeNanoseconds: 1_764_000_000_123_456_789),
            ProfileFingerprintEntry(path: "Default/Link", exists: true, type: "symlink", size: 10, inode: 78, mtimeNanoseconds: 5, symlinkTarget: "../Elsewhere"),
            ProfileFingerprintEntry(path: "Default/Cookies-wal", exists: false, type: "missing", size: 0, inode: 0, mtimeNanoseconds: 0)
        ]
        return ProfileBackupState(id: "backup-1", path: "/tmp/contract/backup-1", profilePath: "/tmp/contract/profile", engineSerial: 1000, generation: 1,
                                  engineName: "engine-1000", createdAt: wholeSeconds(-90), fingerprint: ProfileFingerprint(entries: entries))
    }

    private static func probationActivation(activatedAt: Date) -> ActivationState {
        ActivationState(id: "activation-contract", fromGeneration: 1, toGeneration: 2, fromEngineSerial: 1000, toEngineSerial: 2000, fromRuntimeSerial: 1,
                        toRuntimeSerial: 1, releaseID: "2026.48.1", startedAt: activatedAt.addingTimeInterval(-1), activatedAt: activatedAt)
    }

    private static func jsonObject(_ url: URL) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
            throw TestFailure(description: "\(url.lastPathComponent) is not a JSON object")
        }
        return object
    }

    private static func writeJSON(_ object: Any, to url: URL) throws {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]).write(to: url)
    }

    @Test
    func userStateWrittenByTheDylibDecodesInTheHelper() throws {
        let base = try makeTempDirectory("state-contract-write")
        defer { try? FileManager.default.removeItem(at: base) }
        let harness = try Self.buildHarness(in: base)
        let layout = try Self.makeStore(base.appendingPathComponent("store"), generations: [(1, 1000, "2026.48.0", 100001, nil), (2, 2000, "2026.48.1", 100003, false)], active: 2)
        let activatedAt = Self.wholeSeconds(-60)
        var state = UpdateState()
        state.phase = .probation
        state.activation = Self.probationActivation(activatedAt: activatedAt)
        state.lastCheckAt = Self.wholeSeconds(-3600)
        try StateStore.saveState(state, layout: layout)

        let userStateFile = base.appendingPathComponent("support/user-state.json")
        try FileManager.default.createDirectory(at: userStateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let requestedAt = Self.wholeSeconds(-5)
        let noticeAt = Self.wholeSeconds(-30)
        var initial = UserState()
        initial.lastEngineSerial = 1000
        initial.relaunchRequestedAt = requestedAt
        initial.pendingNotice = PendingNotice(kind: "rollback", releaseID: "2026.48.0", at: noticeAt)
        initial.profileBackup = Self.profileBackup()
        try UserStateStore.save(initial, to: userStateFile)

        let corrupt = base.appendingPathComponent("corrupt", isDirectory: true)
        try FileManager.default.createDirectory(at: corrupt, withIntermediateDirectories: true)
        let cases = try Self.writeCorruptCases(to: corrupt, valid: Self.jsonObject(userStateFile))

        let out = base.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let result = try runProcess(harness.path, ["write", layout.root.path, userStateFile.path, out.path, corrupt.path])
        try #require(result.status == 0, "harness write failed: \(result.stderr)")

        let activation = try UserStateStore.load(from: out.appendingPathComponent("activation.json"))
        requireEqual(activation.lastActivation, UserActivationRecord(releaseID: "2026.48.1", build: 100003, fromGeneration: 1, toGeneration: 2, at: activatedAt, trigger: "relaunch"))
        requireEqual(activation.pendingNotice, initial.pendingNotice)
        requireEqual(activation.profileBackup, initial.profileBackup)
        requireEqual(activation.lastEngineSerial, 1000)
        requireEqual(activation.relaunchRequestedAt, requestedAt)

        let cleanExit = try UserStateStore.load(from: out.appendingPathComponent("clean-exit.json"))
        requireTrue(cleanExit.cleanExit, "clean exit written as the helper's Bool")

        let first = try UserStateStore.load(from: out.appendingPathComponent("standin-1.json"))
        requireEqual(first.lastActivation?.announced, true)
        requireEqual(first.announced, [UserState.installFailedScope: ["rollback:\(Self.iso(noticeAt))"]])
        requireTrue(first.pendingNotice == nil, "rollback notice consumed once announced")
        let second = try UserStateStore.load(from: out.appendingPathComponent("standin-2.json"))
        requireEqual(second.announced, [UserState.installFailedScope: ["rollback:\(Self.iso(noticeAt))", "relaunch:\(Self.iso(requestedAt))"]])
        requireEqual(second.profileBackup, initial.profileBackup)
        requireTrue(second.pendingNotice == nil, "rollback notice stays consumed")
        requireTrue(second.cleanExit)

        let repairs = try Self.jsonObject(out.appendingPathComponent("repairs.json"))
        for (name, expectation) in cases {
            let original = corrupt.appendingPathComponent(name)
            let repairedFile = out.appendingPathComponent("repaired").appendingPathComponent(name)
            let fields = repairs[name] as? [String] ?? ["missing report"]
            requireEqual(fields, expectation.repairedFields, name)
            let repaired: UserState
            do {
                repaired = try UserStateStore.load(from: repairedFile)
            } catch {
                Issue.record("\(name): helper cannot load the repaired user-state: \(error)")
                continue
            }
            if expectation.repairedFields.isEmpty {
                let unchanged = try Data(contentsOf: repairedFile) == Data(contentsOf: original)
                requireTrue(unchanged, "\(name) left untouched")
            }
            if expectation.repairedFields != ["last_engine_serial"] {
                requireEqual(repaired.lastEngineSerial, 1000, "\(name) keeps the valid fields")
            }
            if let announced = expectation.announced {
                requireEqual(repaired.announced, announced, name)
                let helperRepair = try UserStateStore.load(from: original).announced
                requireEqual(helperRepair, announced, "\(name): the helper repairs the same way")
            }
        }
    }

    private struct CorruptCase {
        var repairedFields: [String]
        var announced: [String: [String]]? = nil
    }

    private static func writeCorruptCases(to directory: URL, valid: [String: Any]) throws -> [String: CorruptCase] {
        var cases: [String: CorruptCase] = [:]
        func add(_ name: String, _ expectation: CorruptCase, _ change: (inout [String: Any]) -> Void) throws {
            var document = valid
            document["last_activation"] = ["release_id": "2026.48.1", "build": 100003, "from_generation": 1, "to_generation": 2,
                                           "at": "2026-11-27T09:00:00Z", "trigger": "launch", "announced": false]
            document["profile_restore"] = ["backup_path": "/b", "profile_path": "/p", "temporary_path": "/t", "aside_path": "/a",
                                           "copy_complete": false, "current_moved_aside": false, "restored": false]
            change(&document)
            try writeJSON(document, to: directory.appendingPathComponent("\(name).json"))
            cases["\(name).json"] = expectation
        }
        func mutate(_ document: inout [String: Any], _ key: String, _ field: String, _ value: Any) {
            var record = document[key] as? [String: Any] ?? [:]
            record[field] = value
            document[key] = record
        }
        try add("valid", CorruptCase(repairedFields: [])) { _ in }
        try add("valid-null-build-and-unknown-key", CorruptCase(repairedFields: [])) {
            mutate(&$0, "last_activation", "build", NSNull())
            $0["future_field"] = ["anything": true]
        }
        try add("legacy-announced", CorruptCase(repairedFields: ["announced"], announced: [
            "install_failed": ["older", "relaunch:2026-11-27T09:05:00Z", "rollback:2026-11-27T09:01:00Z"],
            "2026.48.1": ["low_disk_space"]
        ])) {
            $0["announced"] = ["rollback:2026-11-27T09:01:00Z": true, "relaunch:2026-11-27T09:05:00Z": true, "install_failed": ["older", 7],
                               "2026.48.1": ["low_disk_space"], "unrelated": 1]
        }
        try add("announced-array", CorruptCase(repairedFields: ["announced"], announced: [:])) { $0["announced"] = ["rollback:x"] }
        try add("version-string", CorruptCase(repairedFields: ["version"])) { $0["version"] = "1" }
        try add("clean-exit-number", CorruptCase(repairedFields: ["clean_exit"])) { $0["clean_exit"] = 1 }
        try add("serial-negative", CorruptCase(repairedFields: ["last_engine_serial"])) { $0["last_engine_serial"] = -5 }
        try add("serial-string", CorruptCase(repairedFields: ["last_engine_serial"])) { $0["last_engine_serial"] = "1000" }
        try add("serial-fraction", CorruptCase(repairedFields: ["last_engine_serial"])) { $0["last_engine_serial"] = 1000.5 }
        try add("relaunch-words", CorruptCase(repairedFields: ["relaunch_requested_at"])) { $0["relaunch_requested_at"] = "yesterday" }
        try add("relaunch-fraction", CorruptCase(repairedFields: ["relaunch_requested_at"])) { $0["relaunch_requested_at"] = "2026-11-27T09:00:00.500Z" }
        try add("activation-no-trigger", CorruptCase(repairedFields: ["last_activation"])) {
            var record = $0["last_activation"] as? [String: Any] ?? [:]
            record.removeValue(forKey: "trigger")
            $0["last_activation"] = record
        }
        try add("activation-announced-string", CorruptCase(repairedFields: ["last_activation"])) { mutate(&$0, "last_activation", "announced", "no") }
        try add("activation-generation-bool", CorruptCase(repairedFields: ["last_activation"])) { mutate(&$0, "last_activation", "to_generation", true) }
        try add("notice-string", CorruptCase(repairedFields: ["pending_notice"])) { $0["pending_notice"] = "rollback" }
        try add("notice-at-number", CorruptCase(repairedFields: ["pending_notice"])) { mutate(&$0, "pending_notice", "at", 5) }
        try add("backup-inode-negative", CorruptCase(repairedFields: ["profile_backup"])) {
            var backup = $0["profile_backup"] as? [String: Any] ?? [:]
            var fingerprint = backup["fingerprint"] as? [String: Any] ?? [:]
            var entries = fingerprint["entries"] as? [[String: Any]] ?? []
            entries[0]["inode"] = -1
            fingerprint["entries"] = entries
            backup["fingerprint"] = fingerprint
            $0["profile_backup"] = backup
        }
        try add("restore-flag-string", CorruptCase(repairedFields: ["profile_restore"])) { mutate(&$0, "profile_restore", "copy_complete", "yes") }
        return cases
    }

    @Test(arguments: ["probation", "staged"])
    func storeFilesWrittenByTheHelperReadInTheDylib(_ variant: String) throws {
        let base = try makeTempDirectory("state-contract-read-\(variant)")
        defer { try? FileManager.default.removeItem(at: base) }
        let harness = try Self.buildHarness(in: base)
        let layout = try Self.makeStore(base.appendingPathComponent("store"), generations: [
            (1, 1000, "2026.48.0", 100001, nil), (2, 2000, "2026.48.1", 100003, false), (3, 3000, "2026.48.2", 100004, true)
        ], active: 2)
        let lastCheck = Self.wholeSeconds(-1800)
        var state = UpdateState()
        state.lastCheckAt = lastCheck
        state.lastNetworkCheckAt = lastCheck
        state.quarantinedEngineSerials = [1500]
        if variant == "probation" {
            state.phase = .probation
            state.activation = Self.probationActivation(activatedAt: Self.wholeSeconds(-120))
        } else {
            state.phase = .staged
            state.stagedGeneration = 3
            state.stagedReleaseID = "2026.48.2"
            state.previousGeneration = 1
        }
        try StateStore.saveState(state, layout: layout)

        let userStateFile = base.appendingPathComponent("support/user-state.json")
        try FileManager.default.createDirectory(at: userStateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        var userState = UserState()
        userState.lastEngineSerial = 1000
        userState.cleanExit = true
        userState.relaunchRequestedAt = Self.wholeSeconds(-10)
        userState.lastActivation = UserActivationRecord(releaseID: "2026.48.1", build: 100003, fromGeneration: 1, toGeneration: 2, at: Self.wholeSeconds(-300),
                                                        trigger: "launch", announced: true)
        userState.pendingNotice = PendingNotice(kind: "rollback", releaseID: "2026.48.0", at: Self.wholeSeconds(-20))
        userState.announced = [UserState.installFailedScope: ["rollback:2026-11-27T09:00:00Z"], "2026.48.1": []]
        userState.profileBackup = Self.profileBackup()
        userState.profileRestore = ProfileRestoreState(backupPath: "/b", profilePath: "/p", temporaryPath: "/t", asidePath: "/a", copyComplete: true)
        try UserStateStore.save(userState, to: userStateFile)

        let reportFile = base.appendingPathComponent("report.json")
        let result = try runProcess(harness.path, ["read", layout.root.path, userStateFile.path, reportFile.path])
        try #require(result.status == 0, "harness read failed: \(result.stderr)")
        let report = try Self.jsonObject(reportFile)

        requireEqual(report["repaired"] as? [String], [], "the dylib accepts every field the helper writes")
        requireEqual(report["user_state_unchanged"] as? Bool, true, "the dylib keeps every field the helper writes")
        requireEqual(report["pending_restore"] as? Bool, true)
        requireEqual(report["recent_rollback_notice"] as? Bool, true)
        requireEqual(report["relaunch_activated_nothing"] as? Bool, true)
        requireEqual(report["owner"] as? Bool, true)
        requireEqual(report["phase"] as? String, variant)
        requireEqual(report["active_generation"] as? Int, 2)
        requireEqual(report["active_engine_serial"] as? Int, 2000)
        requireEqual(report["last_check_at"] as? Double, lastCheck.timeIntervalSince1970)
        let installed = report["installed_release"] as? [String: Any]
        requireEqual(installed?["id"] as? String, "2026.48.1")
        requireEqual(installed?["build"] as? Int, 100003)
        requireEqual(installed?["critical"] as? Bool, false)
        if variant == "probation" {
            let activation = report["probation_activation"] as? [String: Any]
            requireEqual(activation?["from_generation"] as? Int, 1)
            requireEqual(activation?["to_generation"] as? Int, 2)
            requireEqual(activation?["release_id"] as? String, "2026.48.1")
            requireEqual(report["needs_profile_backup"] as? Bool, true)
            requireTrue(report["staged_release"] is NSNull)
        } else {
            requireTrue(report["probation_activation"] is NSNull)
            requireEqual(report["needs_profile_backup"] as? Bool, false)
            let staged = report["staged_release"] as? [String: Any]
            requireEqual(staged?["id"] as? String, "2026.48.2")
            requireEqual(staged?["build"] as? Int, 100004)
            requireEqual(staged?["critical"] as? Bool, true)
        }
    }
}
