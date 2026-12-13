# Silt — 品牌标志使用规范（Logo Guidelines）

## 1. 标志释义与版本

- **核心概念（Strata S）**：由精确 45° 地质断层切口一分为二的几何字母 **S** —— 上段「海洋青」象征雷达扫出并释放的清澈空间，下段「矿砂赭」象征静静沉降于磁盘底部的可回收构建缓存。16 锚点极简几何，严格 180° 中心对称，单色下仅靠负空间断层通道即可完整传达概念。
- **官方组合版本**（矢量源文件位于 [`masters/`](masters/)）：
  - **横版主锁合（Horizontal）**：`silt-horizontal-color.svg`（浅底） / `silt-horizontal-on-dark.svg`（深底）—— 用于 GitHub README、文档页眉、官网与发布会页头。
  - **竖版锁合（Stacked）**：`silt-stacked-color.svg` / `silt-stacked-on-dark.svg` —— 用于方形卡片、社媒封面与周边贴纸。
  - **独立图形标（Symbol）**：`silt-symbol-color.svg` / `silt-symbol-on-dark.svg` —— 用于应用图标、终端徽章与头像。
  - **小尺寸光学精简版（Small-size cut）**：`silt-symbol-small.svg` —— 扩大 45° 断层缝隙（25.5 单位）与内腔半径，专用于 16–24 px favicon 与 macOS 菜单栏模板图（[`macos/silt-menubar-template.svg`](macos/silt-menubar-template.svg)）。
  - **反白防溢光版（White thinned）**：`silt-symbol-white-thinned.svg` —— 笔画向内收细约 3%，抵消深底白字的光学膨胀效应（irradiation）。
  - **纯字标（Wordmark）**：`silt-wordmark-color.svg` —— 纯几何路径定制绘制（无实时 `<text>` 字体依赖）。

## 2. 安全留白（Clear Space）

在标志四周始终保留至少 **`1 × u`** 的净空区，其中 **`u` = 图形标 `S` 单条横杠厚度**（在 256×256 画布上 `u = 42`，约等于标志高度的 20%）。该间距随标志等比缩放，禁止使用固定像素值；任何文字、边框或邻近图标不得侵入净空区。

## 3. 最小使用尺寸

| 版本 | 屏幕最小尺寸 | 印刷最小尺寸 | 备注 |
| --- | --- | --- | --- |
| 横版主锁合 | 宽 108 px（高 50 px） | 宽 26 mm | 低于此尺寸改用独立图形标 |
| 竖版锁合 | 宽 72 px | 宽 18 mm | — |
| 独立图形标 | 16 × 16 px | 6 × 6 mm | ≤ 24 px 请使用 `silt-symbol-small.svg` 或 `web-icons/` 与 `macos/silt-menubar-template` |

## 4. 品牌色彩体系

### 浅底主色（Light Mode / 文档 / 印刷）

| 名称 | 角色 | HEX | RGB | CMYK（参考） | Pantone（近似） | 对比度（对白） |
| --- | --- | --- | --- | --- | --- | --- |
| **Silt Teal**（深海青） | 图形标上段、主交互强调色 | `#157A9E` | `21 122 158` | `87 23 0 38` | 7705 C | 4.88 : 1（WCAG AA） |
| **Silt Ochre**（矿砂赭） | 图形标下段、沉降层级强调 | `#C87D32` | `200 125 50` | `0 38 75 22` | 7564 C | 3.43 : 1（图形/大字） |
| **Deep Basin Ink**（深盆墨蓝） | 字标、深色容器底色、单色深版 | `#0D1B2A` | `13 27 42` | `85 68 45 68` | 539 C | 17.3 : 1（WCAG AAA） |

### 深底发光色（Dark Mode / macOS Dock 图标 / 深底 README）

| 名称 | 角色 | HEX | RGB | 对比度（对 `#0D1B2A`） |
| --- | --- | --- | --- | --- |
| **Radar Cyan**（声呐青） | 深底图形标上段（呼应 App `AccentColor` 深色模式） | `#45C4E0` | `69 196 224` | 9.2 : 1 |
| **Mineral Sand**（矿砂金） | 深底图形标下段 | `#E5A95C` | `229 169 92` | 8.5 : 1 |
| **Pure White**（纯白） | 深底字标、单色反白版 | `#FFFFFF` | `255 255 255` | 17.3 : 1 |

> *注：Pantone 色号为近似推荐，批量印刷前请对照实体色卡打样确认。灰阶与常见色觉缺陷下，上下两段不仅有明度/冷暖区分，更有 45° 负空间通道做硬性区隔。*

**标准背景搭配**：
- **白底 / 浅灰底**：全彩浅底版（`*-color`）、单色深盆墨蓝版（`*-mono-0d1b2a`）或纯黑版（`*-black`）。
- **深盆墨蓝底（`#0D1B2A`）/ 深色模式**：全彩深底版（`*-on-dark`）或防溢光纯白版（`silt-symbol-white-thinned.svg` / `*-white`）。
- **杂乱照片 / 复杂背景**：使用带 `#0D1B2A` 圆角容器的 `silt-symbol-app-icon.svg`，或在干净低对比区域使用纯白/纯黑单色版。

## 5. 字体搭配建议

- **标志字标 `Silt`**：已完全转为几何矢量路径，**禁止使用系统字体重新键入替代**。
- **macOS App 界面与标题**：沿用 macOS 原生 **SF Pro**（正文 Regular / Medium，标题 Semibold）与 **SF Mono**（路径、字节数、重建命令与 CLI 输出）。
- **Web / 文档回退栈**：`system-ui, -apple-system, BlinkMacSystemFont, "Inter", "PingFang SC", sans-serif`（Inter 采用 SIL Open Font License，可免费商用）。

## 6. 禁止事项（Don'ts）

- 禁止非等比拉伸、压缩或倾斜标志。
- 禁止使用色板之外的配色，或在矢量主标上随意叠加发光、描边、投影、立体斜面等特效（macOS 1024 px 桌面图标的轻微质感仅限 `scripts/render-icon.swift` 专用渲染器）。
- 禁止旋转标志或改变 45° 断层通道的宽度与角度。
- 禁止私自移动、缩放锁合中图形标与字标的相对位置。
- 禁止直接用普通字体打出 "Silt" 来拼凑锁合。

## 7. 文件目录与开发集成

```text
docs/brand/
├── GUIDELINES.md                 # 本使用规范
├── presentation-board.html       # 完整视觉提案展示板（含 GitHub/App/Terminal/Web/贴纸等 6 个真实场景）
├── masters/                      # 9 个核心矢量源文件（全部 100/100 审计通过，零实时字体）
├── exports/                      # 单色黑/白/品牌单色/方形/App 图标 SVG + 512/1024/1200px 透明 PNG
├── web-icons/                    # favicon.ico, favicon.svg, 16/32/48/180/192/512/maskable PNG, site.webmanifest, head-snippet.html
└── macos/                        # macOS 1024px 应用图标副本 + 18/36/54px 菜单栏模板图标（silt-menubar-template）
```

- **重建 macOS App 图标**：运行 `just icon`（调用 [`scripts/make-appiconset.sh`](../../scripts/make-appiconset.sh) 与 [`scripts/render-icon.swift`](../../scripts/render-icon.swift)），会自动重新生成 `docs/assets/icon.png` 及 `App/Resources/Assets.xcassets/AppIcon.appiconset/` 下全部 10 个分辨率。
- **可选：接入 macOS 菜单栏自定义模板图标**：将 `docs/brand/macos/silt-menubar-template*.png`（或矢量 `silt-menubar-template.svg`）加入 `App/Resources/Assets.xcassets/MenuBarIcon.imageset`（设置 `Render As: Template Image`），再将 `App/Sources/App/SiltApp.swift` 中的 `Image(systemName: "internaldrive")` 替换为 `Image("MenuBarIcon")` 即可。
- **合规提醒**：本规范不包含商标法律检索服务；公开大范围推广前建议执行商标库检索与反向以图搜图。
