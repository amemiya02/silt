import CSiltDarwin
import Darwin
import Foundation
import SiltCore
import XCTest

final class DarwinBridgeTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("silt-darwin-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempDir = base
    }

    override func tearDownWithError() throws {
        if let tempDir, FileManager.default.fileExists(atPath: tempDir.path) {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testBulkDirectoryReaderReportsSparseLogicalVsPhysicalAndFlags() throws {
        // 1. Regular file (16 KiB)
        let regURL = tempDir.appendingPathComponent("regular.bin")
        let regData = Data(repeating: 0xAB, count: 16 * 1024)
        try regData.write(to: regURL)

        // 2. Sparse file (64 MiB logical, 4 KiB physical)
        let sparseURL = tempDir.appendingPathComponent("sparse.raw")
        let fd = open(sparseURL.path, O_CREAT | O_RDWR | O_TRUNC, 0o644)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        let logicalTarget: off_t = 64 * 1024 * 1024
        XCTAssertEqual(ftruncate(fd, logicalTarget), 0)
        var page = [UInt8](repeating: 0x5A, count: 4096)
        XCTAssertEqual(pwrite(fd, &page, page.count, 0), page.count)
        XCTAssertEqual(fsync(fd), 0)

        // 3. Subdirectory & symlink
        let subDir = tempDir.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let linkURL = tempDir.appendingPathComponent("sym_to_nested")
        try FileManager.default.createSymbolicLink(atPath: linkURL.path, withDestinationPath: subDir.path)

        // 4. File with UF_IMMUTABLE flag
        let lockedURL = tempDir.appendingPathComponent("immutable.txt")
        try Data("immutable".utf8).write(to: lockedURL)
        XCTAssertEqual(chflags(lockedURL.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(lockedURL.path, 0) }

        let buf = silt_bulk_buffer_create(Int(SILT_BULK_BUFFER_DEFAULT_SIZE))
        XCTAssertNotNil(buf)
        defer { silt_bulk_buffer_destroy(buf) }

        let (dirDev, entries) = try DarwinBridge.readDirectoryBulk(
            at: tempDir.path,
            reusableBuffer: buf,
            bufferSize: Int(SILT_BULK_BUFFER_DEFAULT_SIZE)
        )
        XCTAssertNotEqual(dirDev, 0)
        let byName = Dictionary(uniqueKeysWithValues: entries.map { ($0.name, $0) })

        let reg = try XCTUnwrap(byName["regular.bin"])
        XCTAssertEqual(reg.objectType, .regularFile)
        XCTAssertEqual(reg.logicalSize, 16 * 1024)
        XCTAssertGreaterThanOrEqual(reg.physicalSize, 4096)
        XCTAssertEqual(reg.dev, dirDev)

        let sparse = try XCTUnwrap(byName["sparse.raw"])
        XCTAssertEqual(sparse.objectType, .regularFile)
        XCTAssertEqual(sparse.logicalSize, UInt64(logicalTarget))
        XCTAssertLessThanOrEqual(sparse.physicalSize, 64 * 1024)

        let nested = try XCTUnwrap(byName["nested"])
        XCTAssertEqual(nested.objectType, .directory)

        let sym = try XCTUnwrap(byName["sym_to_nested"])
        XCTAssertEqual(sym.objectType, .symlink)

        let imm = try XCTUnwrap(byName["immutable.txt"])
        XCTAssertTrue(imm.bsdFlags.contains(.userImmutable))
        XCTAssertTrue(imm.bsdFlags.isProtected)

        // O_NOFOLLOW must reject opening a symlink as a directory
        XCTAssertThrowsError(try DarwinBridge.readDirectoryBulk(at: linkURL.path)) { error in
            guard let posixErr = error as? POSIXBridgeError else {
                XCTFail("Expected POSIXBridgeError, got \(error)")
                return
            }
            XCTAssertTrue(posixErr.errnoCode == ELOOP || posixErr.errnoCode == ENOTDIR)
        }
    }

    func testProcessLockCollectorDetectsOpenFDAndCWD() throws {
        let heldFile = tempDir.appendingPathComponent("open_lock.dat")
        try Data("held-open".utf8).write(to: heldFile)

        let canonicalPath = DarwinBridge.canonicalPath(for: heldFile.path)

        let fd = open(heldFile.path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }

        let locks = try DarwinBridge.collectProcessLocks(excludeSelf: false)
        let myPID = DarwinBridge.currentPID

        let matchedFD = locks.contains { lock in
            lock.pid == myPID &&
            lock.kind == .openFileDescriptor &&
            (lock.lockedPath == canonicalPath || lock.lockedPath == heldFile.path)
        }
        XCTAssertTrue(matchedFD, "Expected libproc to detect open FD on \(canonicalPath)")

        let hasCWD = locks.contains { lock in
            lock.pid == myPID && lock.kind == .currentWorkingDirectory && !lock.lockedPath.isEmpty
        }
        XCTAssertTrue(hasCWD, "Expected libproc to detect CWD for current process")
    }

    func testAPFSSnapshotListAndVolumeInfo() throws {
        let vol = try DarwinBridge.volumeInfo(for: tempDir.path)
        XCTAssertTrue(vol.isAPFS, "Test volume should be APFS on macOS")
        XCTAssertGreaterThan(vol.totalBytes, 0)

        let dataMount = FileManager.default.fileExists(atPath: "/System/Volumes/Data")
            ? "/System/Volumes/Data"
            : "/"
        let snapshots = try DarwinBridge.listAPFSSnapshots(mountPath: dataMount)
        for snap in snapshots {
            XCTAssertFalse(snap.name.isEmpty)
        }
    }

    func testBackgroundIOModeToggleOnDedicatedThread() throws {
        let exp = expectation(description: "Dedicated thread toggles IOPOL_THROTTLE")
        final class ResultBox: @unchecked Sendable {
            var throttledPolicy: Int32 = -1
            var restoredPolicy: Int32 = -1
            var error: Error?
        }
        let box = ResultBox()

        let thread = Thread {
            do {
                try DarwinBridge.enterBackgroundIOMode()
                box.throttledPolicy = DarwinBridge.currentThreadDiskIOPolicy()
                try DarwinBridge.leaveBackgroundIOMode()
                box.restoredPolicy = DarwinBridge.currentThreadDiskIOPolicy()
            } catch {
                box.error = error
            }
            exp.fulfill()
        }
        thread.start()
        wait(for: [exp], timeout: 5.0)

        XCTAssertNil(box.error)
        XCTAssertEqual(box.throttledPolicy, Int32(IOPOL_THROTTLE))
        XCTAssertEqual(box.restoredPolicy, Int32(IOPOL_DEFAULT))
    }

    func testSafeUnlinkSubtreeProtectsSymlinkTargetsReadOnlyDirsAndImmutableFiles() throws {
        // Refuses root unconditionally
        XCTAssertThrowsError(try DarwinBridge.safeUnlinkSubtree(at: "/")) { error in
            XCTAssertEqual((error as? POSIXBridgeError)?.errnoCode, EINVAL)
        }

        // External file pointed to by a symlink inside the deletion subtree
        let externalFile = tempDir.appendingPathComponent("external_survivor.txt")
        try Data("DO NOT DELETE".utf8).write(to: externalFile)

        // Subtree to unlink
        let subtree = tempDir.appendingPathComponent("target_tree", isDirectory: true)
        let roSub = subtree.appendingPathComponent("readonly_mod", isDirectory: true)
        try FileManager.default.createDirectory(at: roSub, withIntermediateDirectories: true)
        let innerFile = roSub.appendingPathComponent("payload.bin")
        try Data(repeating: 0xCC, count: 32 * 1024).write(to: innerFile)
        let escapeLink = subtree.appendingPathComponent("escape_symlink")
        try FileManager.default.createSymbolicLink(atPath: escapeLink.path, withDestinationPath: externalFile.path)

        // Make subdir read-only (0555) like Go module cache
        XCTAssertEqual(chmod(roSub.path, 0o555), 0)

        let result = try DarwinBridge.safeUnlinkSubtree(at: subtree.path)
        XCTAssertFalse(result.wasCancelled)
        XCTAssertEqual(result.firstError, 0)
        XCTAssertEqual(result.filesDeleted, 2) // payload.bin + escape_symlink
        XCTAssertEqual(result.dirsDeleted, 2)  // readonly_mod + target_tree
        XCTAssertGreaterThanOrEqual(result.bytesFreed, 4096)
        XCTAssertFalse(FileManager.default.fileExists(atPath: subtree.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: externalFile.path))
        XCTAssertEqual(try String(contentsOf: externalFile, encoding: .utf8), "DO NOT DELETE")

        // Immutable file must be rejected with EPERM
        let immFile = tempDir.appendingPathComponent("no_delete.txt")
        try Data("protected".utf8).write(to: immFile)
        XCTAssertEqual(chflags(immFile.path, UInt32(UF_IMMUTABLE)), 0)
        defer { _ = chflags(immFile.path, 0) }

        XCTAssertThrowsError(try DarwinBridge.safeUnlinkSubtree(at: immFile.path)) { error in
            XCTAssertEqual((error as? POSIXBridgeError)?.errnoCode, EPERM)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: immFile.path))
    }

    func testSafeUnlinkSubtreeCooperativeCancellation() throws {
        let dir = tempDir.appendingPathComponent("cancel_me", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("a.txt")
        try Data("keep".utf8).write(to: file)

        var cancelled: Int32 = 1
        let result = try withUnsafePointer(to: &cancelled) { ptr in
            try DarwinBridge.safeUnlinkSubtree(at: dir.path, cancelFlag: ptr)
        }
        XCTAssertTrue(result.wasCancelled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    func testAtomicRenameExclusivePreventsOverwrite() throws {
        let src = tempDir.appendingPathComponent("src.txt")
        let dst = tempDir.appendingPathComponent("dst.txt")
        let existing = tempDir.appendingPathComponent("existing.txt")
        try Data("source".utf8).write(to: src)
        try Data("existing".utf8).write(to: existing)

        XCTAssertThrowsError(try DarwinBridge.atomicRenameExclusive(from: src.path, to: existing.path)) { error in
            XCTAssertEqual((error as? POSIXBridgeError)?.errnoCode, EEXIST)
        }
        try DarwinBridge.atomicRenameExclusive(from: src.path, to: dst.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: src.path))
        XCTAssertEqual(try String(contentsOf: dst, encoding: .utf8), "source")
    }
}
