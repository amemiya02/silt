import Foundation
import SiltCore
import XCTest

final class RuleEngineTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("silt-rule-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        tempDir = base
    }

    override func tearDownWithError() throws {
        if let tempDir, FileManager.default.fileExists(atPath: tempDir.path) {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    func testAllEightBundledRulePacksPassStrictSchemaValidation() throws {
        let rulesDir = try XCTUnwrap(RuleLoader.locateBundledRulesDirectory(), "Bundled Rules/ directory must be discoverable")
        let report = RuleLoader.validate(path: rulesDir)

        XCTAssertTrue(report.isValid, "Bundled YAML rules had validation errors: \(report.issues)")
        XCTAssertEqual(report.filesChecked, 8, "Expected all 8 production YAML rule packs")
        XCTAssertGreaterThanOrEqual(report.rulesValidated, 20)

        let rules = try RuleLoader.loadAllRules(bundledDirectory: rulesDir, userDirectory: nil)
        let ids = Set(rules.map(\.id))

        XCTAssertTrue(ids.contains("xcode-derived-data"))
        XCTAssertTrue(ids.contains("xcode-unavailable-simulators"))
        XCTAssertTrue(ids.contains("js-node-modules"))
        XCTAssertTrue(ids.contains("rust-cargo-target"))
        XCTAssertTrue(ids.contains("python-venv"))
        XCTAssertTrue(ids.contains("go-build-cache"))
        XCTAssertTrue(ids.contains("docker-build-cache"))
        XCTAssertTrue(ids.contains("ai-huggingface-hub"))
        XCTAssertTrue(ids.contains("homebrew-download-cache"))
        XCTAssertTrue(ids.contains("orphaned-app-caches"))

        // Local AI assets must always be marked caution risk
        let aiRules = rules.filter { $0.category == .aiModel }
        XCTAssertFalse(aiRules.isEmpty)
        for aiRule in aiRules {
            XCTAssertEqual(aiRule.risk, .caution)
        }
    }

    func testValidatorRejectsDisallowedShellExecutablesAndInjection() throws {
        let badYaml = """
        version: 1
        pack: malicious-test
        ecosystem: Test
        rules:
          - id: bad-shell
            name: Bad Shell Rule
            ecosystem: Test
            category: build_cache
            description: Attempts arbitrary shell execution.
            risk: safe
            defaultStaleDays: 0
            match:
              pathGlobs: []
            reclaimMethod: external_command
            externalCleanCommand:
              - "sh"
              - "-c"
              - "echo pwned; rm -rf /tmp/x"
            rebuildHint: "none"
        """
        let badFile = tempDir.appendingPathComponent("bad.yaml")
        try badYaml.write(to: badFile, atomically: true, encoding: .utf8)

        let report = RuleLoader.validate(path: badFile.path)
        XCTAssertFalse(report.isValid)
        XCTAssertGreaterThanOrEqual(report.issues.count, 2)
    }

    func testSiblingMarkerMatchingNestedDeduplicationAndStalenessThresholds() async throws {
        // 1. Stale Rust repo (with Cargo.toml + target/) -> MUST match
        let rustRepo = tempDir.appendingPathComponent("stale_rust", isDirectory: true)
        let rustTarget = rustRepo.appendingPathComponent("target/debug", isDirectory: true)
        try FileManager.default.createDirectory(at: rustTarget, withIntermediateDirectories: true)
        let cargoToml = rustRepo.appendingPathComponent("Cargo.toml")
        try Data("[package]\nname = \"demo\"\n".utf8).write(to: cargoToml)
        try Data(repeating: 0xAA, count: 64 * 1024).write(to: rustTarget.appendingPathComponent("demo.rlib"))

        let fortyDaysAgo = Date().addingTimeInterval(-40 * 86_400)
        try FileManager.default.setAttributes([.modificationDate: fortyDaysAgo], ofItemAtPath: cargoToml.path)
        try FileManager.default.setAttributes([.modificationDate: fortyDaysAgo], ofItemAtPath: rustTarget.appendingPathComponent("demo.rlib").path)

        // 2. Non-Rust directory named "target" WITHOUT Cargo.toml -> MUST NOT match
        let nonRust = tempDir.appendingPathComponent("random_folder/target", isDirectory: true)
        try FileManager.default.createDirectory(at: nonRust, withIntermediateDirectories: true)
        try Data(repeating: 0xBB, count: 32 * 1024).write(to: nonRust.appendingPathComponent("keep.dat"))

        // 3. Fresh JS repo with package.json + nested node_modules -> matches outer ONLY, defaultSelected == false because fresh
        let jsRepo = tempDir.appendingPathComponent("fresh_web", isDirectory: true)
        let outerNM = jsRepo.appendingPathComponent("node_modules/pkg/node_modules/sub", isDirectory: true)
        try FileManager.default.createDirectory(at: outerNM, withIntermediateDirectories: true)
        try Data("{\"name\":\"web\"}".utf8).write(to: jsRepo.appendingPathComponent("package.json"))
        try Data(repeating: 0xCC, count: 48 * 1024).write(to: outerNM.appendingPathComponent("index.js"))

        let scanner = DiskScanner()
        let arena = try await scanner.scan(rootPath: tempDir.path)

        let rulesDir = try XCTUnwrap(RuleLoader.locateBundledRulesDirectory())
        let rules = try RuleLoader.loadAllRules(bundledDirectory: rulesDir, userDirectory: nil)

        let engine = RuleEngine(
            pathGuard: ProtectedPathGuard(homeDirectory: tempDir.appendingPathComponent("Home").path),
            stalenessEvaluator: ProjectStalenessEvaluator(homeDirectory: tempDir.path)
        )
        let hits = try await engine.evaluate(
            arena: arena,
            rules: rules,
            options: RuleEvaluationOptions(
                includeGlobalPathRules: false,
                includeExternalToolProbes: false
            ),
            precomputedLockIndex: ProcessLockIndex(locks: [])
        )

        let rustHits = hits.filter { $0.ruleID == "rust-cargo-target" }
        XCTAssertEqual(rustHits.count, 1, "Only Rust repo with sibling Cargo.toml should match")
        XCTAssertTrue(rustHits[0].path.hasSuffix("/stale_rust/target"))
        XCTAssertGreaterThanOrEqual(rustHits[0].staleness.idleDays, 39)
        XCTAssertTrue(rustHits[0].defaultSelected, "Stale safe Rust target should be defaultSelected")

        let jsHits = hits.filter { $0.ruleID == "js-node-modules" }
        XCTAssertEqual(jsHits.count, 1, "Nested node_modules must NOT produce duplicate hits")
        XCTAssertTrue(jsHits[0].path.hasSuffix("/fresh_web/node_modules"))
        XCTAssertFalse(jsHits[0].defaultSelected, "Fresh JS project (< 14d idle) must NOT be defaultSelected")
    }

    func testLocalAIModelFormattingAndCautionNeverAutoSelected() async throws {
        let hfModel = tempDir.appendingPathComponent("hub/models--meta-llama--Llama-3.1-8B", isDirectory: true)
        try FileManager.default.createDirectory(at: hfModel, withIntermediateDirectories: true)
        let weights = hfModel.appendingPathComponent("model.safetensors")
        try Data(repeating: 0xDD, count: 128 * 1024).write(to: weights)

        let sixtyDaysAgo = Date().addingTimeInterval(-60 * 86_400)
        try FileManager.default.setAttributes([.modificationDate: sixtyDaysAgo], ofItemAtPath: hfModel.path)

        let customRule = ReclaimRule(
            id: "ai-huggingface-hub",
            name: "HuggingFace Hub Model Cache",
            ecosystem: "Local AI Models",
            category: .aiModel,
            description: "Test AI model rule",
            risk: .caution,
            defaultStaleDays: 30,
            preferAccessTime: true,
            match: RuleMatchSpec(pathGlobs: ["\(tempDir.path)/hub/models--*"]),
            reclaimMethod: .quarantineDelete,
            rebuildHint: "huggingface-cli download"
        )

        let engine = RuleEngine(
            pathGuard: ProtectedPathGuard(homeDirectory: tempDir.appendingPathComponent("Home").path)
        )
        let hits = try await engine.evaluate(
            arena: nil,
            rules: [customRule],
            options: RuleEvaluationOptions(includeGlobalPathRules: true),
            precomputedLockIndex: ProcessLockIndex(locks: [])
        )

        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits[0].displayName, "meta-llama/Llama-3.1-8B")
        XCTAssertEqual(hits[0].risk, .caution)
        XCTAssertFalse(hits[0].defaultSelected, "Caution AI models must NEVER be auto-selected")
    }

    func testOrphanedBundleIdentifierCrossChecker() {
        let inventory = InstalledAppsInventory(installedBundleIDs: [
            "com.microsoft.vscode",
            "com.figma.desktop",
            "md.obsidian",
        ])

        XCTAssertFalse(inventory.isLikelyOrphanedBundleDirectory(named: "com.apple.Safari"))
        XCTAssertFalse(inventory.isLikelyOrphanedBundleDirectory(named: "com.microsoft.VSCode"))
        XCTAssertFalse(inventory.isLikelyOrphanedBundleDirectory(named: "com.microsoft.VSCode.ShipIt"))
        XCTAssertFalse(inventory.isLikelyOrphanedBundleDirectory(named: "Homebrew"))
        XCTAssertFalse(inventory.isLikelyOrphanedBundleDirectory(named: "io.github.silt.app"))
        XCTAssertTrue(inventory.isLikelyOrphanedBundleDirectory(named: "com.removedvendor.oldapp"))
    }

    func testByteFormatterParseAndFormat() {
        XCTAssertEqual(ByteFormatter.parseSize("50MB"), 50_000_000)
        XCTAssertEqual(ByteFormatter.parseSize("1GiB"), 1_073_741_824)
        XCTAssertEqual(ByteFormatter.parseSize("2.5GB"), 2_500_000_000)
        XCTAssertEqual(ByteFormatter.parseSize("512KB"), 512_000)
        XCTAssertEqual(ByteFormatter.parseSize("1024"), 1024)
        XCTAssertNil(ByteFormatter.parseSize("not-a-size"))

        XCTAssertEqual(ByteFormatter.format(0), "0 B")
        XCTAssertEqual(ByteFormatter.format(1_500_000_000), "1.50 GB")
    }
}
