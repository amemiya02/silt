<div align="center">

<img src="docs/assets/icon.png" width="128" height="128" alt="Silt app icon">

# Silt

**An APFS disk-space radar for developers on macOS.**<br>
Find the gigabytes hiding in `node_modules`, `target/`, DerivedData and package caches — and reclaim them with a one-click undo.

[![CI](https://github.com/amemiya02/silt/actions/workflows/ci.yml/badge.svg)](https://github.com/amemiya02/silt/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/amemiya02/silt?include_prereleases&sort=semver&label=release)](https://github.com/amemiya02/silt/releases)
[![Downloads](https://img.shields.io/github/downloads/amemiya02/silt/total?color=blue)](https://github.com/amemiya02/silt/releases)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white)](#requirements)
[![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](https://www.swift.org)
[![License: MIT](https://img.shields.io/github/license/amemiya02/silt?color=green)](LICENSE)

**English** · [简体中文](README.zh-CN.md)

<img src="docs/screenshots/en-smart.png" alt="Silt Smart Reclaim: stale build artifacts grouped by ecosystem, with size, idle time and rebuild command" width="900">

</div>

---

## Why Silt

Developer machines fill up with things that can be rebuilt: build outputs, dependency folders, simulator symbols, model blobs. Generic disk cleaners either can't tell a stale `target/` from your source tree, or they delete first and never ask.

Silt works the other way round:

- **It measures what APFS actually allocates.** Physical blocks, not logical sizes — sparse VM disks and APFS clones don't inflate the numbers, and hard-linked files (pnpm stores, Git worktrees) are counted once.
- **It knows what is safe to rebuild.** 33 declarative rules across 8 ecosystems, each with a risk level and the command that rebuilds it.
- **It knows what is stale.** Staleness comes from Git activity, lockfiles and sources — not a folder's `mtime`.
- **Nothing is deleted until you say so.** Items move atomically into a quarantine vault first. Restore with one click, or purge later.
- **It's local and open source.** No telemetry, no account. The only network request is the optional update check.

## Features

<table>
<tr>
<td width="50%" valign="top">

### Smart Reclaim
Artifacts grouped by ecosystem with size, idle days, risk badge and rebuild command. Safe, stale items are pre-selected; `caution` items (local AI models, VM disks) never are. Anything held open by a running process is locked out, with the PID shown.

</td>
<td width="50%" valign="top">

### Space Radar
A Metal-backed squarified treemap of physical usage. Click to zoom into a folder, press Space for Quick Look, right-click to quarantine.

</td>
</tr>
<tr>
<td valign="top">

### Deep Explorer
A virtualized `NSOutlineView` sorted by allocated size, with physical vs. logical size, file counts and share of parent.

</td>
<td valign="top">

### Ghost Space & Snapshots
See APFS *purgeable* space and the local snapshots pinning deleted blocks, and ask Time Machine to thin them (with administrator consent).

</td>
</tr>
<tr>
<td valign="top">

### Quarantine Vault & Audit Log
Every move, restore and purge is recorded in an append-only SQLite audit log. A restore checks every original path before moving anything back.

</td>
<td valign="top">

### Menu bar sentinel
Lives in the menu bar at ~15–20 MB. Shows volume headroom, warns below your free-space threshold, and offers a two-step Quick Quarantine. Scan data is released when the Workbench closes.

</td>
</tr>
</table>

<details>
<summary><b>More screenshots</b></summary>
<br>

| Space Radar | Deep Explorer |
| :---: | :---: |
| <img src="docs/screenshots/en-radar.png" alt="Space Radar treemap"> | <img src="docs/screenshots/en-explorer.png" alt="Deep Explorer outline"> |
| **Ghost Space & APFS Snapshots** | **Quarantine Vault & Audit Log** |
| <img src="docs/screenshots/en-ghost.png" alt="Ghost Space and APFS snapshots"> | <img src="docs/screenshots/en-vault.png" alt="Quarantine vault and audit log"> |

</details>

## Install

### Download the app

1. Grab the latest `Silt-x.y.z-universal.dmg` from [**Releases**](https://github.com/amemiya02/silt/releases) (Apple Silicon and Intel).
2. Drag **Silt** to **Applications** and open it. Silt appears in the menu bar; choose **Open Workbench**.

> [!NOTE]
> Releases built without an Apple Developer ID are ad-hoc signed. On first launch, right-click Silt → **Open**, or run
> `xattr -dr com.apple.quarantine /Applications/Silt.app`.

### Command-line tool

Each release also ships a universal `silt` binary with its rule packs:

```bash
gh release download --repo amemiya02/silt --pattern 'silt-*-macos-universal.tar.gz'
mkdir silt-cli && tar -xzf silt-*-macos-universal.tar.gz -C silt-cli
sudo mkdir -p /usr/local/bin /usr/local/share/silt
sudo cp silt-cli/bin/silt /usr/local/bin/ && sudo cp -R silt-cli/share/silt/Rules /usr/local/share/silt/
silt doctor
```

Or [build it from source](#build-from-source).

### Requirements

- macOS 14 Sonoma or later, on an APFS volume
- Apple Silicon or Intel

## Usage

### App

| Action | How |
| --- | --- |
| Scan your home folder | Open the Workbench — the first scan starts automatically |
| Scan another folder | The folder button in the toolbar, or **File → Scan Folder…** (⌘O) |
| Rescan | ⌘R |
| Reclaim | Review the pre-selected items in **Smart Reclaim**, then **Quarantine Selected** |
| Undo | **Quarantine & Audit → Undo / Restore** |
| Free the space for good | **Purge Permanently** on a batch (throttled, in the background) |
| Reopen the Workbench | Click the menu bar icon, or launch Silt again from Finder or Spotlight |

### CLI

Every subcommand supports `--format human` (default) and `--format json`.

```bash
silt doctor                                         # Full Disk Access, APFS capacity, store health, rules
silt scan ~/Developer --stale-days 14 --min-size 50MB
silt reclaim ~/Developer --stale-days 30 --dry-run  # preview; interactive confirmation by default
silt reclaim --rule rust-cargo-target --stale-days 14 --yes
silt reclaim --category build_cache --stale-days 30 --purge-immediately --yes

silt quarantine list
silt quarantine restore <batch-id-or-prefix>
silt quarantine purge <batch-id-or-prefix>          # or --all

silt snapshots list
sudo silt snapshots thin --bytes 20GB

silt rules list
silt rules validate ~/Library/Application\ Support/Silt/Rules/custom.yaml
```

`silt reclaim` refuses to modify files from a non-interactive shell unless you pass `--yes`.

## How it works

```mermaid
flowchart LR
    A["Scan<br/><sub>getattrlistbulk · worker pool</sub>"] --> B["Evaluate rules<br/><sub>YAML packs · staleness</sub>"]
    B --> C["Safety check<br/><sub>denylist · BSD flags · libproc locks</sub>"]
    C --> D["Quarantine<br/><sub>renamex_np RENAME_EXCL</sub>"]
    D -->|Undo| E[Restore]
    D -->|Purge| F["Throttled unlinkat<br/><sub>O_NOFOLLOW · same st_dev</sub>"]
```

- **Scanner** — `getattrlistbulk()` reads directory metadata in 128 KB batches on a bounded worker pool kept outside Swift Concurrency's cooperative pool. Entries land in a flat `ContiguousArray` arena with a UTF-8 string pool: no per-node objects, no ARC traffic.
- **Accounting** — physical (`ATTR_FILE_ALLOCSIZE`) and logical sizes side by side; a 64-shard deduplicator counts each `(dev, inode)` once; purgeable space is `volumeAvailableCapacityForImportantUsage` minus `volumeAvailableCapacity`.
- **Safety, in five layers**
  1. A hardcoded denylist (`/System`, `/usr`, `~/.ssh`, `~/.gnupg`, `~/.aws`, `~/Documents`, `.git`, …) plus the `SF_RESTRICTED`, `SF_IMMUTABLE`, `UF_IMMUTABLE` and `SF_FIRMLINK` flags.
  2. A live `libproc` index of every open file descriptor and working directory, so nothing in use is touched.
  3. Git-aware staleness (`.git/index`, `.git/logs/HEAD`, lockfiles, sources).
  4. Atomic two-phase quarantine into `~/Library/Caches/io.github.silt.app/Quarantine/<batch>/` with a `manifest.json`, re-checked right before every move.
  5. A descriptor-relative purge at `PRIO_DARWIN_BG` + `IOPOL_THROTTLE` that never follows symlinks or crosses a mount boundary.

<details>
<summary><b>Repository layout</b></summary>

```text
silt/
├── Package.swift            # SwiftPM: CSiltDarwin, SiltCore, SiltCLI, SiltCoreTests
├── Rules/                   # Bundled YAML rule packs (CLI + app)
├── Sources/
│   ├── CSiltDarwin/         # C11 bridge: getattrlistbulk, libproc, fs_snapshot_list, renamex_np, unlinkat
│   ├── SiltCore/            # The engine — no AppKit/SwiftUI
│   └── SiltCLI/             # `silt` (swift-argument-parser)
├── App/                     # SwiftUI/AppKit app, generated by XcodeGen from project.yml
│   └── Resources/           # Info.plist, assets, Localizable.xcstrings (en, zh-Hans)
├── Tests/SiltCoreTests/     # Integration tests on real APFS (sparse files, hardlinks, clones, open FDs)
├── scripts/                 # App icon renderer
└── docs/                    # README assets and screenshots
```

</details>

## Permissions

Silt runs unsandboxed so it can call `getattrlistbulk()`, `libproc` and `fs_snapshot_list()` directly.

**Full Disk Access is optional.** Without it, scans skip the folders macOS guards with per-folder prompts — Desktop, Documents, Downloads, iCloud Drive and other apps' containers — so you're never interrupted by permission dialogs. To include one of them, choose it as the scan folder. To grant Full Disk Access, open **System Settings → Privacy & Security → Full Disk Access**, click **+** and add Silt; Silt notices as soon as its window regains focus.

## Updates

Silt updates itself with [Sparkle 2](https://sparkle-project.org):

- It checks the [release feed](https://github.com/amemiya02/silt/releases/latest/download/appcast.xml) once a day. Change this in **Settings → Software Updates**, or use **Check for Updates…** at any time.
- Silt is a menu bar app, so a found update appears quietly in the menu bar popover and in Settings instead of interrupting you.
- **Install** downloads the update, verifies its EdDSA signature, replaces the app and relaunches it. Turn on *Automatically download and install updates* to have updates applied when Silt quits.

## Localization

Silt follows your macOS language and ships in **English** and **简体中文**. To use a different language for Silt only, go to **System Settings → General → Language & Region → Applications**.

Strings live in [`App/Resources/Localizable.xcstrings`](App/Resources/Localizable.xcstrings). To add a language, open the catalog in Xcode, add the locale and translate, then add it to `CFBundleLocalizations` in `Info.plist`. Rule names and descriptions come from the YAML rule packs and are English-only for now.

## Writing rules

Bundled rules live in [`Rules/`](Rules). Your own go in `~/Library/Application Support/Silt/Rules/*.yaml`; a rule with an existing `id` overrides the bundled one.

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
      directoryNames: [".zig-cache", "zig-out"]
      requiredSiblingFiles: ["build.zig"]
      excludedPaths: ["**/.zig-cache/**/.zig-cache"]
    reclaimMethod: quarantine_delete # quarantine_delete | external_command
    rebuildHint: "zig build"
```

`external_command` rules must use argv arrays, the executable must be on Silt's allowlist (`xcrun`, `docker`, `orb`, `colima`, `brew`, `go`, `cargo`, `uv`, `pip3`, `pnpm`, `yarn`, `npm`, `pod`), and shell metacharacters are rejected. Validate before opening a PR:

```bash
silt rules validate Rules/
```

## Build from source

No Apple Developer account needed — local builds are ad-hoc signed.

```bash
brew install xcodegen just   # just is optional
just setup                   # resolve packages
just test                    # real-APFS integration tests
just build-cli               # release `silt` binary
just build-app               # generate App/Silt.xcodeproj and build Silt.app
```

To sign with your own certificate, put `DEVELOPMENT_TEAM` and `CODE_SIGN_IDENTITY` in a gitignored `App/Config/LocalOverride.xcconfig`. `just icon` re-renders the app icon from [`scripts/render-icon.swift`](scripts/render-icon.swift).

<details>
<summary><b>Releasing (maintainers)</b></summary>

Push a tag like `v0.2.0`. The [release workflow](.github/workflows/release.yml) runs the tests, builds a universal app and CLI, packages a DMG, signs and notarizes it when Developer ID secrets are present, signs the update with the `SPARKLE_EDDSA_KEY` secret, and publishes the DMG, CLI tarball, checksums, Homebrew cask/formula and `appcast.xml` to GitHub Releases. Installed copies find the update through `releases/latest/download/appcast.xml`, with release notes taken from the commits since the previous tag.

The Sparkle private key is also kept in the maintainer's login keychain (account `io.github.silt.app`); its public half is `SUPublicEDKey` in `Info.plist`. Never rotate one without the other, or installed copies will reject updates.

</details>

## Contributing

Issues and pull requests are welcome — new rule packs and translations especially. Please run `just test` and `just lint` before opening a PR.

## License

[MIT](LICENSE)
