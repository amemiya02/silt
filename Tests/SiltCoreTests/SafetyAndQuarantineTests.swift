import Darwin
import Foundation
import SiltCore
import XCTest

final class SafetyAndQuarantineTests: XCTestCase {
    private var tempDir: URL!
    private var store: SiltStore!
    private var quarantineDir: URL!
    private var manager: QuarantineManager!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("silt-safety-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempDir = base

        let dbPath = base.appendingPathComponent("test.sqlite").path
        store = try SiltStore(databasePath: dbPath)
        quarantineDir = base.appendingPathComponent("Quarantine", isDirectory: true)
        manager = QuarantineManager(
            store: store,
            quarantineRootPath: quarantineDir.path,
            pathGuard: ProtectedPathGuard(homeDirectory: base.appendingPathComponent("FakeHome").path)
        )
    }

    override func tearDownWithError() throws {
        if let tempDir, FileManager.default.fileExists(atPath: tempDir.path) {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    /// 1. Directory with an actively open FD is flagged locked and blocked from quarantine/deletion.
    func testOpenFileDescriptorLocksAndBlocksQuarantine() async throws {
        let candidateDir = tempDir.appendingPathComponent("active_project/node_modules", isDirectory: true)
        try FileManager.default.createDirectory(at: candidateDir, withIntermediateDirectories: true)
        let activeFile = candidateDir.appendingPathComponent("bundle.js")
        try Data("console.log('running');".utf8).write(to: activeFile)

        let fd = open(activeFile.path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }

        let lockIndex = try await ProcessLockIndex.captureLive(excludeSelf: false)
        let locks = lockIndex.locksAffecting(path: candidateDir.path)
        XCTAssertFalse(locks.isEmpty, "Expected open FD inside candidateDir to lock candidateDir")
        XCTAssertTrue(locks.contains { $0.pid == DarwinBridge.currentPID })

        let target = QuarantineTarget(path: candidateDir.path, ruleID: "js-node-modules", physicalBytes: 4096)
        do {
            _ = try await manager.quarantine(
                targets: [target],
                excludeSelfProcessLocks: false,
                precomputedLockIndex: lockIndex
            )
            XCTFail("Expected QuarantineError.blockedByActiveProcess")
        } catch let error as QuarantineError {
            guard case .blockedByActiveProcess(_, let blockingLocks) = error else {
                XCTFail("Expected blockedByActiveProcess, got \(error)")
                return
            }
            XCTAssertFalse(blockingLocks.isEmpty)
        }

        // Verify directory was NOT moved and a blocked audit entry was written
        XCTAssertTrue(FileManager.default.fileExists(atPath: activeFile.path))
        let audit = try await store.fetchAuditLog(query: "blocked")
        XCTAssertFalse(audit.isEmpty)
    }

    /// 2. Purging a quarantined directory containing a symlink to an external file deletes ONLY the symlink.
    func testQuarantinePurgeNeverFollowsExternalSymlinks() async throws {
        let externalSecret = tempDir.appendingPathComponent("external_data.txt")
        try Data("PRESERVE ME".utf8).write(to: externalSecret)

        let artifactDir = tempDir.appendingPathComponent("stale_build/node_modules", isDirectory: true)
        try FileManager.default.createDirectory(at: artifactDir, withIntermediateDirectories: true)
        try Data(repeating: 0xAA, count: 16 * 1024).write(to: artifactDir.appendingPathComponent("dep.js"))
        let maliciousLink = artifactDir.appendingPathComponent("symlink_escape")
        try FileManager.default.createSymbolicLink(
            atPath: maliciousLink.path,
            withDestinationPath: externalSecret.path
        )

        let emptyLocks = ProcessLockIndex(locks: [])
        let batch = try await manager.quarantine(
            targets: [QuarantineTarget(path: artifactDir.path, ruleID: "js-node-modules", physicalBytes: 16 * 1024)],
            precomputedLockIndex: emptyLocks
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: artifactDir.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: externalSecret.path))

        let summary = try await manager.purge(batchID: batch.batchID)
        XCTAssertEqual(summary.itemsPurged, 1)
        XCTAssertEqual(summary.itemsFailed, 0)
        XCTAssertFalse(summary.wasCancelled)
        XCTAssertGreaterThanOrEqual(summary.filesDeleted, 2)

        // External file must remain completely untouched
        XCTAssertTrue(FileManager.default.fileExists(atPath: externalSecret.path))
        XCTAssertEqual(try String(contentsOf: externalSecret, encoding: .utf8), "PRESERVE ME")

        let storedBatch = try await store.fetchQuarantineBatch(id: batch.batchID)
        XCTAssertEqual(storedBatch?.batchStatus, .purged)
    }

    /// 3. Quarantine -> Restore round-trip preserves exact file contents and POSIX permissions.
    func testQuarantineAndRestoreRoundTripPreservesContentsAndPermissions() async throws {
        let targetDir = tempDir.appendingPathComponent("rust_app/target", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let binFile = targetDir.appendingPathComponent("tool")
        let payload = Data("binary-payload-v1-integrity-check".utf8)
        try payload.write(to: binFile)
        XCTAssertEqual(chmod(binFile.path, 0o751), 0)

        let emptyLocks = ProcessLockIndex(locks: [])
        let batch = try await manager.quarantine(
            targets: [QuarantineTarget(path: targetDir.path, ruleID: "rust-target", physicalBytes: 4096)],
            note: "Round-trip test",
            precomputedLockIndex: emptyLocks
        )

        // Verify manifest.json exists atomically in quarantine folder
        let manifestPath = quarantineDir
            .appendingPathComponent(batch.batchID)
            .appendingPathComponent("manifest.json").path
        XCTAssertTrue(FileManager.default.fileExists(atPath: manifestPath))
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetDir.path))

        let restored = try await manager.restore(batchID: batch.batchID)
        XCTAssertEqual(restored.itemsRestored, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: binFile.path))
        XCTAssertEqual(try Data(contentsOf: binFile), payload)

        let statAfter = try DarwinBridge.statEntry(at: binFile.path)
        XCTAssertEqual(statAfter.mode & 0o777, 0o751)

        let storedBatch = try await store.fetchQuarantineBatch(id: batch.batchID)
        XCTAssertEqual(storedBatch?.batchStatus, .restored)
    }

    /// 3b. Cancelling a purge mid-item marks that half-deleted item failed so Restore can't resurrect a partial tree.
    func testCancelledPurgeMidItemIsNotRestorable() async throws {
        let artifactDir = tempDir.appendingPathComponent("big_app/node_modules", isDirectory: true)
        try FileManager.default.createDirectory(at: artifactDir, withIntermediateDirectories: true)
        for i in 0..<600 {
            try Data("x".utf8).write(to: artifactDir.appendingPathComponent("f\(i).js"))
        }

        let batch = try await manager.quarantine(
            targets: [QuarantineTarget(path: artifactDir.path, ruleID: "js-node-modules", physicalBytes: 600 * 4096)],
            precomputedLockIndex: ProcessLockIndex(locks: [])
        )

        let mgr: QuarantineManager = manager
        let batchID = batch.batchID
        let summary = try await manager.purge(batchID: batchID) { _ in
            mgr.cancelPurge(batchID: batchID) // cancel on the first progress callback
        }
        XCTAssertTrue(summary.wasCancelled)
        XCTAssertGreaterThan(summary.filesDeleted, 0)
        XCTAssertLessThan(summary.filesDeleted, 600)

        let items = try await store.fetchQuarantineItems(batchID: batchID)
        XCTAssertEqual(items.first?.itemStatus, .failed)
        let storedBatch = try await store.fetchQuarantineBatch(id: batchID)
        XCTAssertEqual(storedBatch?.batchStatus, .partiallyPurged)

        let restored = try await manager.restore(batchID: batchID)
        XCTAssertEqual(restored.itemsRestored, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: artifactDir.path))
    }

    /// 4. Protected paths (simulated `.ssh`, `.git`, Documents, and `UF_IMMUTABLE` files) are rejected.
    func testProtectedPathsAndImmutableFlagsRejectedByPreFlight() async throws {
        let fakeHome = tempDir.appendingPathComponent("FakeHome", isDirectory: true)
        let sshDir = fakeHome.appendingPathComponent(".ssh", isDirectory: true)
        let docsDir = fakeHome.appendingPathComponent("Documents/notes", isDirectory: true)
        let gitDir = tempDir.appendingPathComponent("repo/.git", isDirectory: true)
        let immFile = tempDir.appendingPathComponent("locked_cache.bin")

        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        try Data("cannot touch".utf8).write(to: immFile)
        XCTAssertEqual(chflags(immFile.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(immFile.path, 0) }

        let emptyLocks = ProcessLockIndex(locks: [])

        for forbiddenPath in [sshDir.path, docsDir.path, gitDir.path, "/System/Library"] {
            do {
                _ = try await manager.quarantine(
                    targets: [QuarantineTarget(path: forbiddenPath, physicalBytes: 4096)],
                    precomputedLockIndex: emptyLocks
                )
                XCTFail("Expected protected path rejection for \(forbiddenPath)")
            } catch let error as QuarantineError {
                guard case .blockedProtectedPath = error else {
                    XCTFail("Expected blockedProtectedPath for \(forbiddenPath), got \(error)")
                    return
                }
            }
        }

        do {
            _ = try await manager.quarantine(
                targets: [QuarantineTarget(path: immFile.path, physicalBytes: 4096)],
                precomputedLockIndex: emptyLocks
            )
            XCTFail("Expected blockedProtectedFlags for UF_IMMUTABLE file")
        } catch let error as QuarantineError {
            guard case .blockedProtectedFlags(_, let flags) = error else {
                XCTFail("Expected blockedProtectedFlags, got \(error)")
                return
            }
            XCTAssertTrue(flags.contains(.userImmutable))
        }
    }

    func testGitAwareProjectStalenessUsesGitIndexOverOldArtifactDir() throws {
        let repo = tempDir.appendingPathComponent("my_repo", isDirectory: true)
        let gitDir = repo.appendingPathComponent(".git", isDirectory: true)
        let nodeModules = repo.appendingPathComponent("node_modules", isDirectory: true)
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nodeModules, withIntermediateDirectories: true)

        let gitIndex = gitDir.appendingPathComponent("index")
        try Data("git-index".utf8).write(to: gitIndex)

        // Backdate node_modules to 90 days ago while .git/index is fresh (today)
        let ninetyDaysAgo = Date().addingTimeInterval(-90 * 86_400)
        try FileManager.default.setAttributes([.modificationDate: ninetyDaysAgo], ofItemAtPath: nodeModules.path)

        let evaluator = ProjectStalenessEvaluator(homeDirectory: tempDir.path)
        let report = evaluator.evaluate(artifactPath: nodeModules.path)
        XCTAssertLessThanOrEqual(report.idleDays, 1)
        XCTAssertEqual(report.signalSource, .gitIndex)
        XCTAssertNotNil(report.projectRootPath)

        // Now backdate .git/index to 45 days ago -> idleDays should reflect ~45d
        let fortyFiveDaysAgo = Date().addingTimeInterval(-45 * 86_400)
        try FileManager.default.setAttributes([.modificationDate: fortyFiveDaysAgo], ofItemAtPath: gitIndex.path)
        let staleReport = evaluator.evaluate(artifactPath: nodeModules.path)
        XCTAssertGreaterThanOrEqual(staleReport.idleDays, 44)
        XCTAssertLessThanOrEqual(staleReport.idleDays, 46)
    }

    func testLockTrieLookupCostIndependentOfLockCount() {
        func makeIndex(lockCount: Int) -> ProcessLockIndex {
            ProcessLockIndex(locks: (0..<lockCount).map { i in
                ProcessLockRecord(
                    pid: Int32(1000 + i),
                    fd: 5,
                    kind: .openFileDescriptor,
                    processName: "node",
                    processPath: "/usr/local/bin/node",
                    lockedPath: "/Users/dev/workspace/project-\(i)/node_modules/pkg/index.js"
                )
            })
        }
        let candidates = (0..<1000).map { "/Users/dev/workspace/project-\($0)/node_modules" }

        // Best of 6 per size. Absolute thresholds flaked on shared CI VMs (debug build, `--parallel`),
        // so compare against the same machine: a trie lookup costs O(path depth), so 10x the locks must
        // not cost ~10x the time. An O(candidates × locks) regression fails this on any hardware.
        func bestMs(_ index: ProcessLockIndex) -> (ms: Double, hits: Int) {
            var best = Double.infinity
            var hits = 0
            for _ in 0..<6 {
                let start = CFAbsoluteTimeGetCurrent()
                hits = 0
                for path in candidates where index.isLocked(path: path) { hits += 1 }
                best = min(best, (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
            }
            return (best, hits)
        }

        let small = bestMs(makeIndex(lockCount: 200))
        let large = bestMs(makeIndex(lockCount: 2000))

        XCTAssertEqual(small.hits, 200)
        XCTAssertEqual(large.hits, 1000)
        XCTAssertLessThan(large.ms, small.ms * 3 + 1, "Lookup time grew with lock count: \(small.ms)ms @200 locks vs \(large.ms)ms @2000 locks")
    }

    func testSQLiteWALModeHealthAndFSEventsDebounce() async throws {
        let health = try await store.healthReport()
        XCTAssertEqual(health.journalMode.lowercased(), "wal")
        XCTAssertTrue(health.integrityOK)

        let watchDir = tempDir.appendingPathComponent("watched", isDirectory: true)
        try FileManager.default.createDirectory(at: watchDir, withIntermediateDirectories: true)

        let watcher = FSEventsWatcher(roots: [watchDir.path], debounceSeconds: 0.2)
        let stream = watcher.events()

        let watchTask = Task<Set<String>?, Never> {
            for await batch in stream {
                return batch
            }
            return nil
        }

        // Wait briefly for FSEventStream registration, then mutate watched dir
        try await Task.sleep(for: .milliseconds(150))
        try Data("trigger".utf8).write(to: watchDir.appendingPathComponent("change.txt"))

        let timeoutTask = Task {
            try? await Task.sleep(for: .seconds(4))
            watcher.stop()
        }

        let received = await watchTask.value
        timeoutTask.cancel()
        watcher.stop()

        XCTAssertNotNil(received, "Expected debounced FSEvents batch after file write")
        XCTAssertFalse(received?.isEmpty ?? true)
    }
}
