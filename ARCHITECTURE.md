# Mewty — Architecture

运行 `./scripts/bundle-app.sh` 构建调试版 `build/Mewty Dev.app`（`dev.mewty.terminal.dev`），运行 `./scripts/bundle-app.sh install` 构建并安装正式版到 `/Applications/Mewty.app`（`dev.mewty.terminal`）；运行 `./scripts/test.sh` 执行全部 Swift Testing 单元测试与 Release 构建。两个版本共用 `~/.config/mewty/settings.json`。

构建安装后可将应用自带的 `mew` 命令链接到 `PATH`（执行 `./scripts/bundle-app.sh install` 时若 `$HOME/.local/bin` 已存在会自动更新）：

```sh
mkdir -p "$HOME/.local/bin"
ln -sf /Applications/Mewty.app/Contents/Resources/mew "$HOME/.local/bin/mew"
```

`mew .` 或 `mew` 打开当前目录，`mew "项目路径"` 打开指定目录；已有窗口时新建并选中一个标签页。移动应用位置后重新链接即可。

> macOS 14+ 原生极简多 Agent 终端：纯 Swift 6 + AppKit + `libghostty-spm`，完全只读观察（绝不修改外部 Agent 配置或注入私有环境变量），零前端框架、零 Zig 本地编译链、零高频轮询。

---

## 1. 架构基线与产品边界

| 维度 | 事实 / 约束 | 架构决策 |
| --- | --- | --- |
| 编译工具链 | Apple Swift 6.2 + CommandLineTools（无 `Xcode.app` / `zig`） | 纯 SwiftPM (`Package.swift`) + `scripts/bundle-app.sh` 组装并 Ad-hoc 签名 `build/Mewty Dev.app` / `/Applications/Mewty.app` |
| UI 栈 | 纯原生 AppKit + 系统语义色（Settings） | 主窗口、左栏、精简 Details（`Info` + `Prompts`）、单一 Settings 窗口（`AppDelegate` 唯一持有）、`⌘⇧P` 命令面板全 AppKit，无 WebView / 私有 API |
| 主题与材质 | **恰好两款暗色主题** | 保留纯色 **One Dark**（默认与回退）；原创 **Ink Mist（墨雾）** 是唯一使用原生 `NSVisualEffectView` 毛玻璃的主题（仅主窗口左栏、Details、设置侧栏、命令面板，且响应“减少透明度 / 增强对比度”自动回退实色）；两款主题下终端 Metal 画布均恒为实色 `background-opacity = 1` |
| Agent 观测原则 | **严格只读、零侵入** | 绝不安装 Hook、不启监听服务、不写 `~/.claude` / `~/.pi` / `~/.gemini`，不注入 `MEWTY_*` 环境变量；启动时主动清理继承自外部终端的污染变量 |
| 性能红线 | 常驻内存 `< 60MB`，空闲 CPU `≈ 0%` | 全局单 `TerminalController`；隐藏 Tab 与遮挡窗口停掉 `DisplayLink`；事件驱动（OSC / `kqueue` / 按需 `libproc`），无高频轮询 |
| 目标 Agent | `claude`、`pi`、`agy` | 支持普通 Shell 与直启 Agent Tab；真实进程优先识别 + 精确会话恢复 + 统一状态机与只读日志适配器 |
| 已下线功能与旧数据保护 | 删除 Details FILES 列表、配方 / 工作区快照、多编辑器与点击偏好、3 套状态点样式、5 款旧内置主题 / 自动深浅槽位 / 外部主题扫描与 TOML 解析 | 移除全部 UI、入口、回调与代码；**绝不扫描、删除或改写**用户磁盘上已有的 `~/.config/mewty/themes/`、`~/.config/mewty/recipes/`，启动时不重写旧版 `settings.json` 并容错解析旧键 |

---

## 2. `libghostty-spm` 集成与 4 项配置优先级

### 2.1 单实例共享 `TerminalController`

- 通过 SwiftPM 远程依赖 [`mintmilk/libghostty-spm`](https://github.com/mintmilk/libghostty-spm)（由其 GitHub Actions 直接从上游 Ghostty 构建，仅 macOS arm64；版本由 `Package.resolved` 锁定，用 `swift package update libghostty-spm` 升级）引入 `GhosttyTerminal` 与 `GhosttyKit`：
  - `GhosttyTerminal`：提供 AppKit 原生 `AppTerminalView`（Metal 渲染、`DisplayLink`、`NSTextInputClient` IME、剪贴板、`.exec` PTY、内置 `terminfo` 与 Shell Integration），以及 `foregroundPid`（`tcgetpgrp`）和 `ttyName`。
  - `GhosttyKit`：底层 C API，用于预检、报错行剔除与运行时有效值读回验证。
- 全应用仅持有一个共享 `TerminalController`（单 `ghostty_app_t`）。失活 Tab 调用 `setSurfaceVisible(false)` 停帧但继续排空后台 PTY；激活 Tab 立即恢复渲染并聚焦。

### 2.2 递归引用展开与叠加优先级

`GhosttyConfigLoader` 对用户基础配置文件（`~/.config/ghostty/config(.ghostty)` 与 `~/Library/Application Support/com.mitchellh.ghostty/config(.ghostty)`）按与 `libghostty` 一致的规则 **先加载全部根配置、再按 BFS 展开 `config-file` 引用且每文件至多加载一次**（支持相对引用文件目录、引号与空格、可选 `?` 前缀、嵌套、环路与深度/数量上限保护；缺失引用写入日志），保留来源文件与行号，再按以下严格顺序合成最终配置：

1. **用户基础 Ghostty 配置及其递归 `config-file` 引用**（不含 `theme` 行，配色由 Mewty 主题决定；有错行按行号剔除后重新校验，保留所有有效行）。
2. **活动主题终端配色**（`One Dark` 或 `Ink Mist` 的背景、前景、光标、选区与 16 色 ANSI，始终 `background-opacity = 1`）。
3. **Mewty 与 Ghostty 重叠的 4 项设置**：
   - **`fontFamily` / `fontSize`（可继承）**：未设置（`""` / `nil`）时不输出对应键，完整继承用户 Ghostty 主文件与引用文件的值；显式设置才覆盖；在 Settings 中显示有效值与来源（`Mewty` / `Ghostty` / `Default`），提供显式 `Inherit Ghostty` 恢复继承。
   - **`cursorBlink` / `scrollbackLimitMB`（始终由 Mewty 独立控制）**：无论是否存在 Ghostty 配置，总在外部配置与引用之后显式写入 `cursor-style-blink` 与滚动历史上限（支持 `1–50 MB` 以及 `0` = `Unlimited`，不限制时输出 `scrollback-limit-bytes = unlimited` 与 `scrollback-limit-lines = unlimited`；范围约束防整数溢出，新装默认 `false` / `5 MB`），仅提供 `Reset` 回到 Mewty 默认值。
4. **宿主约束与定向解绑**：强制保留中键粘贴保护、剪贴板确认与宿主快捷键解绑，确保子文件无法抢回 Mewty 快捷键；保留 Ghostty 原生终端快捷键（`⌘K` 清屏、`⌘=`/`⌘-`/`⌘0` 缩放、`⌘↑`/`⌘↓` 跳提示符、`⌘C`/`⌘V`/`⌘A`）。

---

## 3. 目录结构

```text
mewty/
├── Package.swift                       # SwiftPM: MewtyCore (lib), Mewty (app), MewtyTests
├── ARCHITECTURE.md
├── spec.md
├── scripts/
│   ├── bundle-app.sh                   # 编译、组装并 Ad-hoc 签名 debug（Mewty Dev.app）/ release / install（/Applications/Mewty.app）
│   ├── mew                             # 命令行启动器（打入 Mewty.app/Contents/Resources/mew）
│   └── test.sh                         # 运行 Swift Testing 测试套件；不带参数时同步编译 Release
├── Resources/
│   ├── Info.plist                      # dev.mewty.terminal
│   ├── Mewty.svg / Mewty.icns
├── Sources/
│   ├── Mewty/                          # main.swift, AppDelegate.swift（唯一 Settings 宿主）, MainMenu.swift
│   └── MewtyCore/
│       ├── Commands/                   # QuickSwitcherEngine（统一 PaletteCommand 描述表与模糊搜索）, Shortcut
│       ├── Discovery/                  # AgentDescriptor, AgentClassifier（真实进程优先）, AgentStatusTelemetry,
│       │                               # ForegroundProbe, ProcessInspector, ProcessExitWatcher,
│       │                               # TranscriptFileSearch, PromptRecord, GitInfoReader, CLIBinaryLocator
│       ├── Ghostty/                    # GhosttyConfigLoader（递归 config-file 展开 + libghostty 读回）,
│       │                               # GhosttyRuntime, MewtyTerminalView
│       ├── IO/                         # VnodeMonitor（共享祖先等待/重绑）, LogTailWatcher,
│       │                               # DirectoryFileWatcher, SessionTitleMonitor
│       ├── Notifications/              # AgentNotificationCenter（按槽位防竞态投递与分范围撤回 + Dock 徽标）
│       ├── Settings/                   # MewtySettings, MewtySettings+AppKit, AgentIntegrationSnapshot
│       ├── Subagents/                  # AgentLogFollower（单批合并提交）, SubagentTracker（单层列表 + 别名合并）,
│       │                               # SubagentState, Adapters/{AgentLog,Claude,Pi,Agy}LogAdapter,
│       │                               # Adapters/ClaudeProcessRecords
│       ├── Support/                    # PathUtils（保留合法首尾空格）, DateParsing, KeyCode,
│       │                               # POSIXFileReader, SQLiteReadOnly, StringSanitizers
│       ├── Tabs/                       # TabModels（StatusDotTone/Presentation, TabAttentionState）, TabStore,
│       │                               # TerminalSession, TerminalSession+Surface, TerminalSessionPresenter,
│       │                               # TabLocation, TabAlerts, AgentRun, AgentSessionStateMachine,
│       │                               # InspectionPolicy, RetrySchedule, ScreenTurnMonitor,
│       │                               # ScreenIdleConfirmation, PromptHistoryController,
│       │                               # TerminalLaunchConfiguration, TerminalScreenTextHelper
│       ├── Theme/                      # MewtyTheme（ThemeSurfaceMaterial / 辅助功能材质解析）,
│       │                               # MewtyTheme+Platform, ThemeManager（One Dark + Ink Mist）
│       └── UI/                         # MainWindowController（终端优先列布局 + 先定位后已读导航）,
│                                       # WindowColumnsView, CloseConfirmation, ClipboardConfirmation,
│                                       # LocalKeyMonitor, TabRailView, TabRailContent, TabRailSharedHelpers
│                                       # （共享 InlineRenameController）, TabGroupHeaderView（原生 NSMenu.palette）,
│                                       # TabGroupMenu, TabRowView, SubagentRowView, TerminalStageView,
│                                       # DetailsPanelView, QuickSwitcherPanel, ChromeDisplayPreferences,
│                                       # Details/{DetailsInfoTabView,DetailsPromptsTabView},
│                                       # DesignSystem/, Settings/（原生 AppKit 控件与语义色）
└── Tests/
    └── MewtyTests/                     # Swift Testing 套件；共用替身在 TestSupport.swift
```

---

## 4. 会话发现、状态机与统一待处理模型

### 4.1 真实进程优先、精确恢复与生命周期分离

- **真实进程优先**：`AgentClassifier` 与 `ProcessInspector` 只识别真正执行 Agent 的二进制、Node/Bun 运行时或直接脚本进程；外层包装命令（`sh -c`、`env`、`npx` 等）不再提供启动线索，等真正的 Agent 进程出现后由标题、进度或按键触发识别，PID、环境变量（如子进程自己的 `CLAUDE_CONFIG_DIR`）、CWD 与 `ProcessExitWatcher` 始终绑定到真实进程。
- **精确恢复不猜日志**：区分“被其他标签/进程占用”与“本标签曾离开、禁止按时间猜回”；显式 ID 缺失或被占用时等待，不误绑到同目录更新更晚的其他会话；Claude 进程记录与 Agy 打开会话目录作为权威证据。
- **会话切换彻底重置**：同 PID 从会话 A 切往 B（含 B 尚未落盘）时保留 B 的身份，统一停止 A 的跟踪、搜索与待执行回调，清空派生标题、状态所有权、完成标记、提示词、子任务、未读与通知去重，按身份拒绝 A 的迟到结果。

### 4.2 统一 ~6 pt 状态点与单源 `TabAttention`

- **单一状态点 (`StatusDotTone` / `StatusDotPresentation`)**：
  - 黄色轻呼吸：`.running`（开启“减少动态效果”时停止呼吸）
  - 红色静态：`.attention`（等待输入或报错）
  - 绿色静态：`.completed`（**仅**确认完成回合；普通 Shell、新开空闲 Agent 与取消操作均为中性点）
  - 无装饰性光晕、无多套样式配置与条形分支；选中交由圆角行背景表达。
  - **Pi 请求失败判定**：Pi 日志中的 `stopReason: "error"` 不直接视为取消，仅记为“上次请求失败”并交由屏幕状态判定——仍在转圈（自动重试期间）保持 `.running`；连续两次读屏无转圈后转为红点（`.waitingInput`）并提醒 `Stopped on an error`；此后按任意键即视为已看到并清除红点。
  - **Claude 请求失败判定**：Claude 日志中带 `isApiErrorMessage: true` 且为终止 `stop_reason`（如 `stop_sequence`）的记录发出 `.sessionStoppedOnError`（`tool_use` 时 Claude 会自行继续，不标红）；无论日志、标题 spinner 或进度条谁先到达，结束时均转为红点（`.waitingInput`）并提示 `Stopped on an error` 而不记为完成；子任务日志中的同类记录在结束时记为 `isError: true`。
- **单一待处理模型 (`TabAttention` / `TabAttentionState`)**：
  - 统一驱动 **Inbox**、**Dock 徽标**（按标签去重）、**`⌘⇧U`（Next Tab Needing Attention）** 与命令面板 **`!`（Needs Attention）**。
  - 严格按 `mainWaiting > subagentIntervention > unread` 排序并保留同级稳定顺序。
  - **Inbox** 仅列需要干预或有未读的标签，运行中与已读完成留在普通列表；父任务已完成且子任务等待审批时，Inbox 显示红点与子任务具体请求（绝不出现红色 `Task completed`），普通列表独立表达父子状态。
- **先定位，再确认已读**：通知点击、`⌘⇧U`、命令面板与标签快捷键共用 `MainWindowController.navigateToTarget(tabID:subagentID:)`：先展开折叠分组与子任务树、若目标被 Inbox 过滤则退出筛选、滚动露出目标行，最后再确认已读（清除未读完成与已结束失败，仍等待输入项保留待办）。
- **侧栏拖动排序**：普通侧栏支持拖动标签与分组头调整顺序（原行/整组变淡，松手才移动）：拖动分组头可在顶层（分组与无分组标签之间）重排整个分组；拖动标签支持组内排序、拖入展开分组任意位置（缩进分组色插入线 + 标题轻高亮）、拖入折叠分组（中间区域胶囊高亮，仅激活标签自动展开）、跨组移动及拖出到组外（全宽强调线，空组自动清理）；Inbox 按待处理优先级排序，不可拖动。
- **视口稳定与终端优先布局**：`QuickSwitcherPanel` 后台刷新保留选中 ID 与滚动锚点（仅查询变更时回顶）；`WindowColumnsView` 按可用宽度与字体列宽动态分配，窄屏先自动收 Details、再自动收左栏，不污染用户偏好，拉宽自动恢复；用户通过按钮、菜单或快捷键手动打开的面板优先显示，在窗口宽度不变时由另一侧让位，窗口宽度变化后恢复“先收 Details、再收左栏”。

---

## 5. 两款主题与快捷键总览

### 5.1 两款暗色主题

- **One Dark**（`one-dark`，默认与回退）：保留经典纯色配色与 16 色 ANSI，全窗口实色，完全移除毛玻璃视图。
- **Ink Mist · 墨雾**（`ink-mist`）：取样自 `Resources/Mewty.svg` 黑猫剪影与暖象牙白（终端 `#24272B` / `#F6F1E9`，冷青强调 `#A6D2DE`），仅在左栏、Details、Settings 侧栏和命令面板使用单层原生 `NSVisualEffectView` + `#1B2025` 着色层（侧栏 0.86 / 命令面板 0.90）；开启“减少透明度”或“增强对比度”时自动切换 `#20252A` 实色回退。

### 5.2 最新快捷键

| 快捷键 | 功能 | 说明 |
| --- | --- | --- |
| `⌘T` / `⌘N` | New Tab | 单主窗口下 `⌘N` 为 `⌘T` 兼容别名，共用目录策略与分组继承 |
| `⌘⇧T` | New Default Agent Tab | 启动默认 Coding Agent 标签 |
| `⌘W` / `⌘⇧W` | Close Tab / Close Window | 关闭当前标签 / 窗口（遵循活跃关闭确认） |
| `⌘1`–`⌘9` | Switch Tab | 跳转标有该数字的标签（前 9 个，并滚动露出） |
| `⌘⇧[` / `⌘⇧]` / `⌃⇥` / `⌃⇧⇥` | Previous / Next Tab | 循环切换标签 |
| `⌘⇧P` | Command Palette | 模糊搜索标签、子任务、启动项与命令（`!` Needs Attention、`>` Commands） |
| `⌘⇧U` | Next Tab Needing Attention | 按优先级跳转下一个待处理标签或子任务 |
| `⌘⇧I` | Toggle Inbox | 过滤仅需干预或未读的标签 |
| `⌘\` / `⌘⇧E` / `⌘⇧R` | Sidebar / Subagents / Details | 开关左栏、展开/折叠子任务、开关右侧 Details（`Info` + `Prompts`） |
| `⌘,` / `⌘⇧,` | Settings / Reload Configuration | 打开单一 Settings 窗口 / 热重载 Ghostty 与 Mewty 配置 |
| `⌘K` / `⌘=` `⌘-` `⌘0` / `⌘↑` `⌘↓` | Clear / Zoom / Prompt Jump | 保留 Ghostty 原生终端绑定 |
