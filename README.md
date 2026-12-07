# Silt

**Silt** (`Silt.app` + `silt` CLI) is a native, open-source APFS disk space radar and developer artifact reclamation tool for **macOS 14.0 Sonoma and later** (Apple Silicon & Intel, built in **Swift 6** strict concurrency and **C11**).

Silt is engineered for macOS systems accuracy and deterministic safety—not heuristics or `FileManager` shortcuts. It measures true physical APFS block allocations, deduplicates hardlinks, surfaces purgeable "ghost space" and local APFS snapshots, checks live kernel open-file/CWD locks via `libproc`, and performs reversible two-phase atomic quarantine before throttled background unlinking.

---

## Key Capabilities

- **Darwin `getattrlistbulk()` Zero-ARC Scanner**: Scans directory metadata in 128 KB page-aligned bulk syscalls on a bounded NVMe worker pool isolated from Swift Concurrency's cooperative executor, storing entries in a flat zero-ARC `ContiguousArray<EntryNode>` arena + UTF-8 byte string pool.
- **True APFS Accounting**:
  - Distinguishes **physical allocated blocks** (`ATTR_FILE_ALLOCSIZE`) from **logical sizes** (`ATTR_FILE_TOTALSIZE`) so sparse files like `Docker.raw` and VM `.qcow2` disks report exact physical usage.
  - Deduplicates multi-link inodes `(dev_t, ino_t)` via a 64-shard lock-striped deduplicator so `pnpm` content-addressable stores and Git worktrees never inflate reclaimable sizes.
  - Queries APFS **Directly Free**, **Allocated Used**, and **Purgeable Ghost Space** (`volumeAvailableCapacityForImportantUsageKey - volumeAvailableCapacityKey`), plus instant local snapshot listing via `fs_snapshot_list()`.
- **5-Layer Safety Architecture**:
  1. **Hardcoded Protected Denylist & BSD Flags**: Unconditionally blocks `/System`, `/usr`, `/bin`, `/sbin`, `/Library/Apple`, `/Library/Keychains`, `~/Documents`, `~/Desktop`, `~/Pictures`, `~/.ssh`, `~/.gnupg`, `~/.aws`, `~/.config/gh`, `.git`, and any item with `SF_RESTRICTED`, `SF_IMMUTABLE`, `UF_IMMUTABLE`, or `SF_FIRMLINK`.
  2. **Live `libproc` Process Lock Guard**: Indexes open vnode FDs (`PROC_PIDLISTFDS` / `PROC_PIDFDVNODEPATHINFO`) and working directories (`PROC_PIDVNODEPATHINFO`) into a path-component trie—checking 1,000 candidates in sub-millisecond time and disabling locked targets with PID + process name badges.
  3. **Git-Aware Project Staleness**: Evaluates `.git/index`, `.git/logs/HEAD`, lockfiles, and non-ignored source files rather than trusting `node_modules` or `target` directory `mtime` alone.
  4. **Two-Phase Atomic Quarantine**: Stage 1 moves items atomically on the same APFS volume via `renamex_np(..., RENAME_EXCL)` into `~/Library/Caches/io.github.silt.app/Quarantine/<batch-id>/` with an atomic `manifest.json` and SQLite WAL audit log for one-click **Undo / Restore**.
  5. **Descriptor-Safe Throttled Purge**: Stage 2 runs on a background thread under `PRIO_DARWIN_BG` + `IOPOL_THROTTLE` using strictly relative `openat(..., O_RDONLY | O_DIRECTORY | O_NOFOLLOW)` and `unlinkat()`, verifying `st_dev` boundaries so malicious symlinks or bind mounts can never escape the target subtree.
- **33 Bundled Declarative YAML Rules Across 8 Ecosystems**: Apple/Xcode (`DerivedData`, `Archives`, `iOS DeviceSupport`, `SwiftPM`, unavailable `CoreSimulator` devices), JavaScript/TypeScript (`node_modules`, `.next`, `.nuxt`, `.turbo`, `.parcel-cache`, npm/yarn/pnpm), Rust (`target`, `~/.cargo/registry`), Python (`.venv`, `__pycache__`, `uv`/`pip`/`conda`), Go & JVM (`go-build`, `go/pkg/mod/cache`, Gradle, Maven), Containers & VMs (Docker BuildKit, sparse `.raw`/`.qcow2` inspection), Local AI Models (HuggingFace, Ollama, LM Studio — always `caution`, never auto-selected), and Package Managers / Orphaned App Caches (verified against installed `CFBundleIdentifier` inventory).
- **Zero-Idle-Bloat Native macOS App**: Runs as a lightweight `MenuBarExtra` sentinel (~15–20 MB resident). Opening the Workbench switches to `.regular` activation policy; closing it tears down the heavy `ScanArena` and treemap geometry and returns to `.accessory`. Includes a Metal-backed squarified Treemap (`Canvas` + `.drawingGroup()`), a virtualized AppKit `NSOutlineView` Deep Explorer with Spacebar `QLPreviewPanel` Quick Look, Ghost Space & Snapshot Manager, Quarantine & Audit Vault, and Sparkle 2 updates.

---

## Architecture

```text
silt/
├── Package.swift                 # Swift 6.0 SPM manifest (CSiltDarwin, SiltCore, SiltCLI, SiltCoreTests)
├── Justfile                      # Contributor automation (setup, test, cli, app, lint, dmg)
├── Rules/                        # 8 declarative YAML rule packs bundled into both CLI & App
├── Sources/
│   ├── CSiltDarwin/              # Pure C11 Darwin bridge: getattrlistbulk, libproc, fs_snapshot_list, unlinkat
│   ├── SiltCore/                 # Pure Swift 6 systems engine (zero AppKit/SwiftUI UI dependencies)
│   │   ├── Arena/                # ContiguousArray<EntryNode> + UTF-8 string byte pool
│   │   ├── Scanner/              # Bounded NVMe worker pool + 64-shard hardlink deduplicator
│   │   ├── Snapshots/            # APFS capacity, purgeable ghost space & snapshot enumeration
│   │   ├── Safety/               # ProtectedPathGuard, libproc ProcessLockIndex trie, Git staleness
│   │   ├── Quarantine/           # Atomic renamex_np quarantine, manifest.json restore, throttled purge
│   │   ├── Rules/                # Yams rule parser/validator, RuleEngine, safe CLI adapters, bundle orphan check
│   │   ├── Store/                # GRDB SQLite (WAL mode) persistence & debounced FSEvents watcher
│   │   └── Treemap/              # Off-main-thread squarified treemap layout engine
│   └── SiltCLI/                  # `silt` command-line tool (swift-argument-parser)
├── App/                          # Native macOS app generated via XcodeGen (no committed .xcodeproj)
│   ├── project.yml               # XcodeGen specification linking SiltCore & Sparkle 2
│   ├── Config/                   # Base.xcconfig, Local.xcconfig (Ad-Hoc `-`), Release.xcconfig
│   ├── Resources/                # Info.plist, Silt.entitlements, Assets.xcassets
│   └── Sources/                  # SiltApp, MenuBar sentinel, Workbench, Treemap, NSOutlineView, Views, Services
└── Tests/SiltCoreTests/          # Real APFS integration tests (1 GiB sparse, hardlinks, clones, symlinks, open FDs)
```

---

## Building Locally (No Apple Developer Account Required)

Silt never commits `.xcodeproj` files and defaults to Ad-Hoc code signing (`CODE_SIGN_IDENTITY = -`) via `App/Config/Local.xcconfig` so any contributor can clone, test, and run locally without a paid Apple Developer membership.

### Prerequisites

- macOS 14.0 (Sonoma) or later
- Xcode 16+ / Swift 6 toolchain
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- Optional: [just](https://github.com/casey/just) (`brew install just`)

### Quick Start

```bash
# 1. Resolve dependencies (and install xcodegen if missing)
just setup

# 2. Run the full real-APFS test suite
just test
# or directly: swift test

# 3. Build the release CLI binary (`silt`)
just build-cli

# 4. Generate App/Silt.xcodeproj and build Silt.app (Ad-Hoc signed)
just build-app

# 5. Open in Xcode (optional)
open App/Silt.xcodeproj
```

> If you want to sign locally with your own Apple Developer certificate without modifying tracked files, create a gitignored `App/Config/LocalOverride.xcconfig` containing your `DEVELOPMENT_TEAM` and `CODE_SIGN_IDENTITY`.

---

## `silt` CLI Reference

Every subcommand supports `--format human` (default, aligned ANSI tables) and `--format json` (strict ISO-8601 JSON for scripting and CI).

```bash
# Inspect Full Disk Access, APFS capacity/ghost space, SQLite WAL health, rules & toolchains
silt doctor

# Scan a workspace or your home directory
silt scan ~/Developer --stale-days 14 --min-size 50MB
silt scan ~/Developer --stale-days 0 --min-size 1MB --format json

# Preview reclamation safely (defaults to interactive confirmation; refuses silent runs in non-TTY without --yes)
silt reclaim ~/Developer --stale-days 30 --dry-run
silt reclaim --rule rust-cargo-target --stale-days 14 --yes
silt reclaim --category build_cache --stale-days 30 --purge-immediately --yes

# Inspect, restore (undo), or permanently purge quarantined batches
silt quarantine list
silt quarantine restore <batch-id-or-prefix>
silt quarantine purge <batch-id-or-prefix>
silt quarantine purge --all

# Inspect APFS purgeable ghost space & local snapshots, or request Time Machine thinning
silt snapshots list
sudo silt snapshots thin --bytes 20GB

# List or schema-validate bundled and custom YAML rule packs
silt rules list
silt rules validate
silt rules validate ~/Library/Application\ Support/Silt/Rules/custom.yaml
```

---

## Authoring & Contributing YAML Rules

Silt loads all bundled rules from `Rules/*.yaml` and merges user-defined rules from `~/Library/Application Support/Silt/Rules/*.yaml` (custom rules with an existing `id` override bundled defaults).

### Example Rule Pack

```yaml
version: 1
pack: zig-cache
ecosystem: Zig
rules:
  - id: zig-local-cache
    name: Local Zig Build Cache (.zig-cache)
    ecosystem: Zig
    category: build_cache          # build_cache | dependencies | simulator_runtime | container_image | ai_model | package_cache | orphaned_app_data | logs
    description: Incremental compilation artifacts generated by `zig build`.
    risk: safe                     # safe | moderate | caution (caution is never auto-selected)
    defaultStaleDays: 14
    match:
      directoryNames:
        - ".zig-cache"
        - "zig-out"
      requiredSiblingFiles:
        - "build.zig"
      excludedPaths:
        - "**/.zig-cache/**/.zig-cache"
    reclaimMethod: quarantine_delete # quarantine_delete | external_command
    rebuildHint: "zig build"
```

### Security Rules for `external_command`

- `externalCheckCommand` and `externalCleanCommand` MUST be strict argv arrays (never shell strings).
- Executables are validated against Silt's hardcoded allowlist (`xcrun`, `docker`, `orb`, `colima`, `brew`, `go`, `cargo`, `uv`, `pip3`, `pnpm`, `yarn`, `npm`, `pod`).
- Shell metacharacters (`;`, `&&`, `||`, `` ` ``, `$(`) are rejected by `RuleLoader.validate`.

Validate any new or modified rule pack before opening a PR:

```bash
silt rules validate Rules/
```

---

## Full Disk Access

Silt runs unsandboxed so it can call `getattrlistbulk()`, `libproc`, and `fs_snapshot_list()` accurately. macOS restricts access to certain `~/Library/Caches` and `~/Library/Containers` folders until you grant **Full Disk Access** in **System Settings → Privacy & Security → Full Disk Access**. `Silt.app` detects FDA status live and automatically refreshes as soon as the window regains focus.

---

## License

MIT License — see [LICENSE](LICENSE).
