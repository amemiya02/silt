<div align="center">

<img src="docs/assets/icon.png" width="128" height="128" alt="Silt 应用图标">

# Silt

**面向开发者的 macOS APFS 磁盘空间雷达。**<br>
找出藏在 `node_modules`、`target/`、DerivedData 和各类包缓存里的几十 GB 空间，回收后随时一键撤销。

[![CI](https://github.com/amemiya02/silt/actions/workflows/ci.yml/badge.svg)](https://github.com/amemiya02/silt/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/amemiya02/silt?include_prereleases&sort=semver&label=release)](https://github.com/amemiya02/silt/releases)
[![Downloads](https://img.shields.io/github/downloads/amemiya02/silt/total?color=blue)](https://github.com/amemiya02/silt/releases)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white)](#系统要求)
[![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](https://www.swift.org)
[![License: MIT](https://img.shields.io/github/license/amemiya02/silt?color=green)](LICENSE)

[English](README.md) · **简体中文**

<img src="docs/screenshots/zh-smart.png" alt="Silt 智能回收：按生态分组的闲置构建产物，显示大小、闲置天数和重建命令" width="900">

</div>

---

## 为什么做 Silt

开发用的 Mac 很快就会被“可以重新生成的东西”塞满：构建产物、依赖目录、模拟器符号、模型文件。普通的清理工具要么分不清闲置的 `target/` 和你的源码，要么直接删除、不留退路。

Silt 的做法正好相反：

- **按 APFS 实际分配的空间计算。** 统计物理块而不是逻辑大小，稀疏的虚拟机磁盘和 APFS 克隆不会虚高；硬链接文件（pnpm 存储、Git worktree）只算一次。
- **知道什么能安全重建。** 内置 33 条声明式规则，覆盖 8 个生态，每条都标明风险等级和重建命令。
- **知道什么是真的闲置。** 根据 Git 活动、锁文件和源码判断闲置，而不是只看目录的修改时间。
- **你确认之前什么都不删。** 文件先被原子地移入隔离区，一键即可恢复，确认无误后再彻底清除。
- **完全本地、开源。** 没有遥测，不需要账号。唯一的联网请求是可选的更新检查。

## 功能

<table>
<tr>
<td width="50%" valign="top">

### 智能回收
按生态分组列出可回收项，显示大小、闲置天数、风险等级和重建命令。安全且闲置的项目会默认勾选，“谨慎”级别（本地 AI 模型、虚拟机磁盘）永远不会自动勾选。正在被进程使用的项目会被锁定，并显示占用它的 PID。

</td>
<td width="50%" valign="top">

### 空间雷达
用 Metal 加速的矩形树图展示物理占用。点击文件夹放大，按空格快速查看，右键直接隔离。

</td>
</tr>
<tr>
<td valign="top">

### 深度浏览
基于虚拟化 `NSOutlineView` 的目录列表，按实际分配大小排序，同时显示物理/逻辑大小、文件数和占上级比例。

</td>
<td valign="top">

### 幽灵空间与快照
查看 APFS 的“可清除”空间，以及占着已删除数据块的本地快照，并可在授权后请求时间机器精简快照。

</td>
</tr>
<tr>
<td valign="top">

### 隔离区与审计日志
每一次移动、恢复和清除都会写入只能追加的 SQLite 审计日志。恢复前会先检查所有原路径，确认无冲突后才开始移回。

</td>
<td valign="top">

### 菜单栏监测
常驻菜单栏，内存占用约 15–20 MB。显示磁盘余量，低于阈值时提醒，并提供两步确认的“快速隔离”。关闭工作台后，扫描数据会立即释放。

</td>
</tr>
</table>

<details>
<summary><b>更多截图</b></summary>
<br>

| 空间雷达 | 深度浏览 |
| :---: | :---: |
| <img src="docs/screenshots/zh-radar.png" alt="空间雷达"> | <img src="docs/screenshots/zh-explorer.png" alt="深度浏览"> |
| **幽灵空间与 APFS 快照** | **隔离区与审计日志** |
| <img src="docs/screenshots/zh-ghost.png" alt="幽灵空间与 APFS 快照"> | <img src="docs/screenshots/zh-vault.png" alt="隔离区与审计日志"> |

</details>

## 安装

### 下载 App

1. 从 [**Releases**](https://github.com/amemiya02/silt/releases) 下载最新的 `Silt-x.y.z-universal.dmg`（同时支持 Apple 芯片和 Intel）。
2. 把 **Silt** 拖进“应用程序”并打开。Silt 会出现在菜单栏，点击 **打开工作台** 即可开始。

> [!NOTE]
> 没有 Apple Developer ID 时构建的版本是 ad-hoc 签名。首次打开时请右键点击 Silt → **打开**，或者运行
> `xattr -dr com.apple.quarantine /Applications/Silt.app`。

### 命令行工具

每个版本还附带通用二进制的 `silt` 命令行工具和规则包：

```bash
gh release download --repo amemiya02/silt --pattern 'silt-*-macos-universal.tar.gz'
mkdir silt-cli && tar -xzf silt-*-macos-universal.tar.gz -C silt-cli
sudo mkdir -p /usr/local/bin /usr/local/share/silt
sudo cp silt-cli/bin/silt /usr/local/bin/ && sudo cp -R silt-cli/share/silt/Rules /usr/local/share/silt/
silt doctor
```

也可以[从源码构建](#从源码构建)。

### 系统要求

- macOS 14 Sonoma 或更高版本，APFS 卷
- Apple 芯片或 Intel

## 使用

### App

| 操作 | 方法 |
| --- | --- |
| 扫描个人目录 | 打开工作台，首次扫描会自动开始 |
| 扫描其他文件夹 | 点击工具栏的文件夹按钮，或 **文件 → 扫描文件夹…**（⌘O） |
| 重新扫描 | ⌘R |
| 回收 | 在 **智能回收** 中确认默认勾选的项目，然后点击 **隔离所选项** |
| 撤销 | **隔离与审计 → 撤销 / 恢复** |
| 彻底释放空间 | 对某个批次点击 **彻底清除**（在后台低优先级进行） |
| 重新打开工作台 | 点击菜单栏图标，或在访达 / 聚焦搜索中再次打开 Silt |

### 命令行

所有子命令都支持 `--format human`（默认）和 `--format json`。

```bash
silt doctor                                         # 检查完全磁盘访问权限、APFS 容量、数据库状态和规则
silt scan ~/Developer --stale-days 14 --min-size 50MB
silt reclaim ~/Developer --stale-days 30 --dry-run  # 预览；默认会交互式确认
silt reclaim --rule rust-cargo-target --stale-days 14 --yes
silt reclaim --category build_cache --stale-days 30 --purge-immediately --yes

silt quarantine list
silt quarantine restore <批次 ID 或前缀>
silt quarantine purge <批次 ID 或前缀>               # 或 --all

silt snapshots list
sudo silt snapshots thin --bytes 20GB

silt rules list
silt rules validate ~/Library/Application\ Support/Silt/Rules/custom.yaml
```

在非交互式 shell 中，`silt reclaim` 只有加上 `--yes` 才会修改文件。

## 工作原理

```mermaid
flowchart LR
    A["扫描<br/><sub>getattrlistbulk · 工作线程池</sub>"] --> B["匹配规则<br/><sub>YAML 规则包 · 闲置判断</sub>"]
    B --> C["安全检查<br/><sub>保护名单 · BSD 标志 · libproc 占用</sub>"]
    C --> D["隔离<br/><sub>renamex_np RENAME_EXCL</sub>"]
    D -->|撤销| E[恢复]
    D -->|清除| F["低优先级 unlinkat<br/><sub>O_NOFOLLOW · 不跨卷</sub>"]
```

- **扫描器**：用 `getattrlistbulk()` 以 128 KB 为一批读取目录元数据，运行在独立于 Swift Concurrency 协作线程池之外的有界工作线程池上。条目存进扁平的 `ContiguousArray` 和 UTF-8 字符串池，没有逐节点对象，也没有 ARC 开销。
- **空间统计**：同时记录物理大小（`ATTR_FILE_ALLOCSIZE`）和逻辑大小；64 分片的去重器保证每个 `(dev, inode)` 只算一次；可清除空间 = `volumeAvailableCapacityForImportantUsage` − `volumeAvailableCapacity`。
- **五层安全防护**
  1. 内置保护名单（`/System`、`/usr`、`~/.ssh`、`~/.gnupg`、`~/.aws`、`~/Documents`、`.git` 等），以及 `SF_RESTRICTED`、`SF_IMMUTABLE`、`UF_IMMUTABLE`、`SF_FIRMLINK` 标志。
  2. 用 `libproc` 实时索引所有打开的文件描述符和进程工作目录，正在使用的东西一律不碰。
  3. 结合 Git 的闲置判断（`.git/index`、`.git/logs/HEAD`、锁文件、源码）。
  4. 两阶段原子隔离：移入 `~/Library/Caches/io.github.silt.app/Quarantine/<批次>/` 并写入 `manifest.json`，每次移动前都会重新检查。
  5. 基于描述符的相对路径清除，以 `PRIO_DARWIN_BG` + `IOPOL_THROTTLE` 低优先级运行，不跟随符号链接，也不跨越挂载点。

<details>
<summary><b>仓库结构</b></summary>

```text
silt/
├── Package.swift            # SwiftPM：CSiltDarwin、SiltCore、SiltCLI、SiltCoreTests
├── Rules/                   # 内置 YAML 规则包（命令行和 App 共用）
├── Sources/
│   ├── CSiltDarwin/         # C11 桥接层：getattrlistbulk、libproc、fs_snapshot_list、renamex_np、unlinkat
│   ├── SiltCore/            # 核心引擎，不依赖 AppKit/SwiftUI
│   └── SiltCLI/             # `silt` 命令行（swift-argument-parser）
├── App/                     # SwiftUI/AppKit App，由 XcodeGen 根据 project.yml 生成
│   └── Resources/           # Info.plist、资源、Localizable.xcstrings（en、zh-Hans）
├── Tests/SiltCoreTests/     # 在真实 APFS 上运行的集成测试（稀疏文件、硬链接、克隆、打开的文件描述符）
├── scripts/                 # 应用图标渲染脚本
└── docs/                    # README 用到的图片和截图
```

</details>

## 权限

Silt 不在沙盒中运行，这样才能直接调用 `getattrlistbulk()`、`libproc` 和 `fs_snapshot_list()`。

**完全磁盘访问权限不是必需的。** 没有授权时，扫描会跳过 macOS 会逐个弹窗询问的文件夹：“桌面”“文稿”“下载”、iCloud 云盘以及其他 App 的容器，所以不会被权限弹窗打断。想扫描其中某个文件夹，把它选为扫描文件夹即可。如需授权，打开 **系统设置 → 隐私与安全性 → 完全磁盘访问权限**，点击 **+** 添加 Silt。窗口重新获得焦点时，Silt 会自动识别新的权限状态。

## 更新

Silt 使用 [Sparkle 2](https://sparkle-project.org) 自动更新：

- 每天检查一次[更新源](https://github.com/amemiya02/silt/releases/latest/download/appcast.xml)。可以在 **设置 → 软件更新** 中调整，也可以随时点击 **检查更新…**。
- Silt 是菜单栏 App，发现新版本时只会在菜单栏弹窗和设置中安静地提示，不会打断你。
- 点击 **安装** 后，Silt 会下载更新、校验 EdDSA 签名、替换 App 并自动重启。打开“自动下载并安装更新”后，更新会在退出 Silt 时自动完成。

## 多语言

Silt 跟随 macOS 的系统语言，目前支持 **English** 和 **简体中文**。如果只想让 Silt 使用某种语言，可以在 **系统设置 → 通用 → 语言与地区 → 应用程序** 中单独设置。

界面文案在 [`App/Resources/Localizable.xcstrings`](App/Resources/Localizable.xcstrings) 中。添加新语言：用 Xcode 打开这个文件，添加语言并翻译，然后把它加入 `Info.plist` 的 `CFBundleLocalizations`。规则名称和描述来自 YAML 规则包，目前只有英文。

## 编写规则

内置规则在 [`Rules/`](Rules) 目录。你自己的规则放在 `~/Library/Application Support/Silt/Rules/*.yaml`，`id` 相同的规则会覆盖内置规则。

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
    risk: safe                     # safe | moderate | caution（caution 永远不会被自动勾选）
    defaultStaleDays: 14
    match:
      directoryNames: [".zig-cache", "zig-out"]
      requiredSiblingFiles: ["build.zig"]
      excludedPaths: ["**/.zig-cache/**/.zig-cache"]
    reclaimMethod: quarantine_delete # quarantine_delete | external_command
    rebuildHint: "zig build"
```

`external_command` 规则必须使用 argv 数组，可执行文件必须在 Silt 的白名单中（`xcrun`、`docker`、`orb`、`colima`、`brew`、`go`、`cargo`、`uv`、`pip3`、`pnpm`、`yarn`、`npm`、`pod`），并且不允许出现 shell 元字符。提交 PR 前请先校验：

```bash
silt rules validate Rules/
```

## 从源码构建

不需要 Apple Developer 账号，本地构建使用 ad-hoc 签名。

```bash
brew install xcodegen just   # just 可选
just setup                   # 解析依赖
just test                    # 在真实 APFS 上运行集成测试
just build-cli               # 构建 release 版 `silt`
just build-app               # 生成 App/Silt.xcodeproj 并构建 Silt.app
```

如果想用自己的证书签名，把 `DEVELOPMENT_TEAM` 和 `CODE_SIGN_IDENTITY` 写进已被 git 忽略的 `App/Config/LocalOverride.xcconfig`。`just icon` 会根据 [`scripts/render-icon.swift`](scripts/render-icon.swift) 重新生成应用图标。

<details>
<summary><b>发布新版本（维护者）</b></summary>

推送形如 `v0.2.0` 的 tag 即可。[发布流程](.github/workflows/release.yml)会运行测试，构建通用二进制的 App 和命令行工具，打包 DMG；配置了 Developer ID 相关 secret 时还会签名和公证；然后用 `SPARKLE_EDDSA_KEY` secret 为更新签名，把 DMG、命令行压缩包、校验和、Homebrew cask/formula 和 `appcast.xml` 发布到 GitHub Releases。已安装的 Silt 通过 `releases/latest/download/appcast.xml` 发现新版本，更新说明取自上一个 tag 之后的提交记录。

Sparkle 私钥同时保存在维护者的登录钥匙串中（账户名 `io.github.silt.app`），对应的公钥是 `Info.plist` 里的 `SUPublicEDKey`。两者必须同时更换，否则已安装的版本会拒绝更新。

</details>

## 参与贡献

欢迎提交 Issue 和 PR，尤其是新的规则包和翻译。提交 PR 前请运行 `just test` 和 `just lint`。

## 许可证

[MIT](LICENSE)
