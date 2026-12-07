import Darwin
import Foundation
import SiltCore
import XCTest

final class ScannerTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("silt-scanner-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempDir = base
    }

    override func tearDownWithError() throws {
        if let tempDir, FileManager.default.fileExists(atPath: tempDir.path) {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    /// 1. Real 1 GiB sparse file (`ftruncate` + single 4 KiB write):
    ///    assert `logicalBytes == 1 GiB` and `physicalBytes <= 64 KiB`.
    func testSparseOneGiBFileLogicalVsPhysicalAccounting() async throws {
        let oneGiB: UInt64 = 1_073_741_824
        let sparseURL = tempDir.appendingPathComponent("Docker.raw")

        let fd = open(sparseURL.path, O_CREAT | O_RDWR | O_TRUNC, 0o644)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }

        XCTAssertEqual(ftruncate(fd, off_t(oneGiB)), 0)
        var page = [UInt8](repeating: 0x42, count: 4096)
        XCTAssertEqual(pwrite(fd, &page, page.count, 0), page.count)
        XCTAssertEqual(fsync(fd), 0)

        let scanner = DiskScanner()
        let arena = try await scanner.scan(rootPath: tempDir.path)

        let childIdx = try XCTUnwrap(arena.findChild(named: "Docker.raw", of: arena.rootIndex))
        let node = arena.nodes[Int(childIdx)]

        XCTAssertEqual(node.objectType, .regularFile)
        XCTAssertEqual(node.logicalBytes, oneGiB)
        XCTAssertLessThanOrEqual(node.physicalBytes, 64 * 1024)
        XCTAssertGreaterThanOrEqual(node.physicalBytes, 4096)
        XCTAssertTrue(node.isSparse)

        // Root directory rollups must match exact logical & physical totals
        XCTAssertEqual(arena.totalLogicalBytes, oneGiB)
        XCTAssertEqual(arena.totalPhysicalBytes, node.physicalBytes)
        XCTAssertEqual(arena.totalFiles, 1)
    }

    /// 2. Hardlinked file clusters (`link()`): physical bytes counted strictly once.
    func testHardlinkClusterDeduplication() async throws {
        let clusterDir = tempDir.appendingPathComponent("pnpm_store", isDirectory: true)
        let projA = tempDir.appendingPathComponent("project_a/node_modules", isDirectory: true)
        let projB = tempDir.appendingPathComponent("project_b/node_modules", isDirectory: true)
        try FileManager.default.createDirectory(at: clusterDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projB, withIntermediateDirectories: true)

        let payloadSize = 256 * 1024 // 256 KiB
        let original = clusterDir.appendingPathComponent("blob.js")
        try Data(repeating: 0x7E, count: payloadSize).write(to: original)

        let link1 = projA.appendingPathComponent("blob.js")
        let link2 = projB.appendingPathComponent("blob.js")
        let link3 = projB.appendingPathComponent("blob_alias.js")

        XCTAssertEqual(link(original.path, link1.path), 0)
        XCTAssertEqual(link(original.path, link2.path), 0)
        XCTAssertEqual(link(original.path, link3.path), 0)

        let singleStat = try DarwinBridge.statEntry(at: original.path)
        XCTAssertEqual(singleStat.linkCount, 4)

        let scanner = DiskScanner()
        let arena = try await scanner.scan(rootPath: tempDir.path)

        XCTAssertEqual(arena.totalFiles, 4)
        XCTAssertEqual(arena.totalLogicalBytes, UInt64(payloadSize * 4))
        // Physical bytes must equal ONE single copy, NOT 4x!
        XCTAssertEqual(arena.totalPhysicalBytes, singleStat.physicalSize)
        XCTAssertEqual(arena.hardlinkStats.uniqueSharedInodes, 1)
        XCTAssertEqual(arena.hardlinkStats.duplicateLinksSkipped, 3)
        XCTAssertEqual(arena.hardlinkStats.deduplicatedPhysicalBytes, singleStat.physicalSize * 3)
    }

    /// 3. APFS Copy-on-Write clones (`clonefile()`): traverses accurately without crashing.
    func testAPFSCloneFileTraversal() async throws {
        let payload = Data(repeating: 0x33, count: 128 * 1024)
        let original = tempDir.appendingPathComponent("original.bin")
        let clone = tempDir.appendingPathComponent("cloned.bin")
        try payload.write(to: original)
        try DarwinBridge.cloneFile(from: original.path, to: clone.path)

        let scanner = DiskScanner()
        let arena = try await scanner.scan(rootPath: tempDir.path)

        let origIdx = try XCTUnwrap(arena.findChild(named: "original.bin", of: arena.rootIndex))
        let cloneIdx = try XCTUnwrap(arena.findChild(named: "cloned.bin", of: arena.rootIndex))

        XCTAssertEqual(arena.nodes[Int(origIdx)].logicalBytes, UInt64(payload.count))
        XCTAssertEqual(arena.nodes[Int(cloneIdx)].logicalBytes, UInt64(payload.count))
        // APFS clones have distinct inodes (`linkCount == 1`)
        XCTAssertNotEqual(arena.nodes[Int(origIdx)].inode, arena.nodes[Int(cloneIdx)].inode)
        XCTAssertEqual(arena.totalFiles, 2)
    }

    /// 4. External symlinks: scanner must NEVER traverse outside root directory.
    func testExternalSymlinkNeverEscapesRoot() async throws {
        let externalDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("silt-external-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: externalDir) }

        let bigExternalFile = externalDir.appendingPathComponent("huge_external.bin")
        try Data(repeating: 0x99, count: 512 * 1024).write(to: bigExternalFile)

        // Create local file + symlink to externalDir + symlink loop back to tempDir
        let localFile = tempDir.appendingPathComponent("local.txt")
        try Data("small".utf8).write(to: localFile)

        let externalLink = tempDir.appendingPathComponent("escape_dir_link")
        try FileManager.default.createSymbolicLink(atPath: externalLink.path, withDestinationPath: externalDir.path)

        let loopLink = tempDir.appendingPathComponent("self_loop")
        try FileManager.default.createSymbolicLink(atPath: loopLink.path, withDestinationPath: tempDir.path)

        let scanner = DiskScanner()
        let arena = try await scanner.scan(rootPath: tempDir.path)

        // Only local.txt contributes physical bytes; external 512 KiB file is NEVER scanned
        XCTAssertLessThan(arena.totalPhysicalBytes, 64 * 1024)
        XCTAssertEqual(arena.totalFiles, 1)
        XCTAssertEqual(arena.totalDirectories, 0)

        let linkIdx = try XCTUnwrap(arena.findChild(named: "escape_dir_link", of: arena.rootIndex))
        XCTAssertEqual(arena.nodes[Int(linkIdx)].objectType, .symlink)
        XCTAssertEqual(arena.nodes[Int(linkIdx)].firstChildIndex, EntryNode.noIndex)
    }

    func testArenaPathReconstructionAndSquarifiedTreemap() async throws {
        let dirA = tempDir.appendingPathComponent("alpha/nested", isDirectory: true)
        let dirB = tempDir.appendingPathComponent("beta", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)

        try Data(repeating: 0x11, count: 100 * 1024).write(to: dirA.appendingPathComponent("a.bin"))
        try Data(repeating: 0x22, count: 40 * 1024).write(to: dirB.appendingPathComponent("b.bin"))

        let scanner = DiskScanner()
        let arena = try await scanner.scan(rootPath: tempDir.path)

        let canonicalRoot = DarwinBridge.canonicalPath(for: tempDir.path)
        let expectedPath = "\(canonicalRoot)/alpha/nested/a.bin"
        let resolvedIdx = try XCTUnwrap(arena.nodeIndex(forPath: expectedPath))
        XCTAssertEqual(arena.path(of: resolvedIdx), expectedPath)
        XCTAssertEqual(arena.name(of: resolvedIdx), "a.bin")

        let tiles = SquarifiedTreemapLayout.compute(
            arena: arena,
            rootNodeIndex: arena.rootIndex,
            bounds: TreemapRect(x: 0, y: 0, width: 1000, height: 600)
        )
        XCTAssertEqual(tiles.count, 2)
        XCTAssertEqual(tiles[0].name, "alpha")
        XCTAssertEqual(tiles[1].name, "beta")
        for tile in tiles {
            XCTAssertGreaterThan(tile.rect.width, 0)
            XCTAssertGreaterThan(tile.rect.height, 0)
            XCTAssertLessThanOrEqual(tile.rect.maxX, 1000.01)
            XCTAssertLessThanOrEqual(tile.rect.maxY, 600.01)
        }
    }

    func testAPFSVolumeMetricsAccounting() async throws {
        let analyzer = APFSVolumeAnalyzer()
        let metrics = try await analyzer.analyze(path: tempDir.path)

        XCTAssertTrue(metrics.isAPFS)
        XCTAssertGreaterThan(metrics.totalBytes, 0)
        XCTAssertLessThanOrEqual(metrics.directlyFreeBytes, metrics.totalBytes)
        XCTAssertGreaterThanOrEqual(metrics.availableForImportantUsageBytes, metrics.directlyFreeBytes)
        XCTAssertEqual(
            metrics.purgeableGhostBytes,
            metrics.availableForImportantUsageBytes - metrics.directlyFreeBytes
        )
    }
}
