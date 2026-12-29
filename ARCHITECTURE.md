# Mewty — Architecture

运行 `./scripts/bundle-app.sh` 构建应用，使用 `open build/Mewty.app` 启动；运行 `./scripts/test.sh` 执行全部 Swift Testing 单元测试。应用标识为 `dev.mewty.terminal`，用户配置、配方与自定义主题保存在 `~/.config/mewty/`。

构建后可将应用自带的 `mew` 命令链接到 `PATH`（在项目根目录执行一次即可）：

```sh
mkdir -p "$HOME/.local/bin"
ln -sf "$PWD/build/Mewty.app/Contents/Resources/mew" "$HOME/.local/bin/mew"
```

`mew .` 或 `mew` 打开当前目录，`mew "项目路径"` 打开指定目录；已有窗口时新建并选中一个标签页。移动应用位置后重新链接即可。

> macOS 原生极简多 Agent 终端：纯 Swift 6 + AppKit + `libghostty-spm`，完全只读观察（绝不修改外部 Agent 配置或注入私有环境变量），零前端框架、零 Zig 本地编译链、零高频轮询。

---

## 1. 架构基线与设计原则

| 维度 | 事实 / 约束 | 架构决策 |
| --- | --- | --- |
| 编译工具链 | Apple Swift 6.2 + CommandLineTools（无 `Xcode.app` / `zig`） | 纯 SwiftPM (`Package.swift`) + `scripts/bundle-app.sh` 组装并 Ad-hoc 签名 `build/Mewty.app` |
| UI 栈 | 纯原生 AppKit，极简纯色视觉 | 主窗口、左侧标签栏、可选右侧 Details 面板、Settings 窗口、`⌘⇧P` 命令面板全 AppKit，无毛玻璃/浮动卡片/WebView 冗余层 |
| Agent 观测原则 | **严格只读、零侵入** | 绝不安装 Hook、不启 Unix Socket、不写 `~/.claude` / `~/.pi` / `~/.gemini`，不注入 `MEWTY_*` 环境变量；启动时主动清理继承自外部终端（如 `OTTY_*`、`CW_TERM`）的污染变量 |
| 权限模式 | 非沙盒（Sandbox Off） | `.exec` 真实登录 Shell / Agent PTY + Darwin `libproc` 进程树/CWD 查询 + 只读 `kqueue` 日志 tail |
| 性能红线 | 常驻内存 `< 60MB`，空闲 CPU `≈ 0%` | 全局单 `TerminalController`；隐藏 Tab 停止 `DisplayLink`；事件驱动（OSC / `kqueue` / 按需 `libproc`），禁止 `ps` 与高频轮询 |
| 目标 Agent | `claude`、`pi`、`agy` | 支持普通 Shell 与直启 Agent Tab；统一状态机 + 可插拔只读 JSONL / SQLite 适配器 |

---

## 2. `libghostty-spm` 集成与 Ghostty 配置继承

### 2.1 单实例共享 `TerminalController`

- 通过本地 git submodule `Vendor/libghostty-spm` 引入 `GhosttyTerminal` 与 `GhosttyKit`：
  - `GhosttyTerminal`：提供 AppKit 原生 `AppTerminalView`（Metal 渲染、`DisplayLink`、`NSTextInputClient` IME、剪贴板、`.exec` PTY、内置 `terminfo` 与 Shell Integration），以及 `foregroundPid`（`tcgetpgrp`）和 `ttyName`。
  - `GhosttyKit`：底层 C API，用于 `GhosttyConfigLoader` 加载本机 Ghostty 配置前的诊断预校验与报错行剔除。
- 全应用仅持有一个共享 `TerminalController`（单 `ghostty_app_t`），避免每 Tab 复制字形缓存与配置内存。
- 所有存活 Tab 的 `MewtyTerminalView` 保持挂载在 `TerminalStageView` 上：
  - 失活 Tab：`setSurfaceVisible(false)` 停掉 `DisplayLink`（0 GPU 渲染、≈0% CPU）但继续排空后台 PTY 管道，避免后台 Agent 阻塞；
  - 激活 Tab：`setSurfaceVisible(true)` + `fitToSize()` + 聚焦，切屏无重建闪烁。

### 2.2 无损继承本机 Ghostty 配置

1. **配置加载**：`GhosttyConfigLoader` 按原版 Ghostty macOS 顺序合并 `~/.config/ghostty/config(.ghostty)` 与 `~/Library/Application Support/com.mitchellh.ghostty/config(.ghostty)`，递归展开 `config-file`；通过 `GhosttyKit` 预检并仅剔除产生诊断错误的行，避免单行不兼容导致整份配置被丢弃。
2. **精确叠加**：`GhosttyRuntime` 按 `本机用户配置 -> 当前实色 MewtyTheme -> 用户在 Mewty Settings 中显式修改过的键 (customizedGhosttyKeys)` 叠加生效；未在 Mewty 中修改的项（如字体、行高、终端能力）无损继承用户本机 Ghostty 配置。与 Ghostty 对应的设置在 `GhosttySetting` 里各占一行。
3. **定向解绑宿主快捷键**：保留原版 Ghostty 的终端快捷键（`⌘K` 清屏、`⌘=`/`⌘-`/`⌘0` 缩放、`⌘↑`/`⌘↓` 跳提示符、`⌘C`/`⌘V`/`⌘A`），仅在尾部 `unbind` 由 Mewty 宿主窗口/标签栏接管的快捷键（`⌘T`、`⌘⇧T`、`⌘W`、`⌘⇧W`、`⌘N`、`⌘1–9`、`⌘⇧P`、`⌘⇧E`、`⌘⇧R`、`⌘⇧I`、`⌘⇧U`、`⌘\`、`⌘,`、`⌘⇧,`、`⌘⌃F`、`⌃⇥`/`⌃⇧⇥`）。快捷键只在 `Shortcut` 里定义，菜单、命令面板、提示文字、设置页与解绑列表都从那里取。

---

## 3. 目录结构

```text
mewty/
├── Package.swift                       # SwiftPM: MewtyCore (lib), Mewty (app), MewtyTests
├── ARCHITECTURE.md
├── Vendor/
│   └── libghostty-spm/                 # git submodule (GhosttyTerminal + GhosttyKit)
├── scripts/
│   ├── bundle-app.sh                   # 编译、组装并 Ad-hoc 签名 build/Mewty.app
│   ├── mew                             # 命令行启动器（打入 Mewty.app/Contents/Resources/mew）
│   └── test.sh                         # 运行 Swift Testing 测试套件；不带参数时再编译一次正式版
├── Resources/
│   ├── Info.plist                      # dev.mewty.terminal
│   ├── Mewty.svg                       # 图标矢量源文件
│   └── Mewty.icns                      # macOS 多尺寸图标
├── Sources/
│   ├── Mewty/                          # main.swift, AppDelegate.swift, MainMenu.swift
│   └── MewtyCore/
│       ├── Commands/                   # QuickSwitcherEngine（⌘⇧P 模糊检索与命令目录）, Shortcut
│       ├── Discovery/                  # AgentDescriptor, AgentClassifier, AgentStatusTelemetry,
│       │                               # ForegroundProbe, ProcessInspector, ProcessExitWatcher,
│       │                               # TranscriptFileSearch, PromptRecord, GitInfoReader, CLIBinaryLocator
│       ├── Ghostty/                    # GhosttyConfigLoader, GhosttyRuntime, MewtyTerminalView
│       ├── IO/                         # VnodeMonitor, LogTailWatcher, DirectoryFileWatcher, SessionTitleMonitor
│       ├── Notifications/              # AgentNotificationCenter（UNUserNotificationCenter + Dock 徽标）
│       ├── Settings/                   # MewtySettings, MewtySettings+AppKit, GhosttySetting, RecipeStore,
│       │                               # AgentIntegrationSnapshot
│       ├── Subagents/                  # AgentLogFollower, SubagentTracker, SubagentState,
│       │                               # Adapters/{AgentLog,Claude,Pi,Agy}LogAdapter,
│       │                               # Adapters/ClaudeProcessRecords
│       ├── Support/                    # PathUtils, DateParsing, KeyCode, POSIXFileReader,
│       │                               # SQLiteReadOnly, StringSanitizers
│       ├── Tabs/                       # TabModels, TabStore, TerminalSession, TerminalSession+Surface,
│       │                               # TerminalSessionPresenter, TabLocation, TabAlerts,
│       │                               # AgentRun, AgentSessionStateMachine, InspectionPolicy, RetrySchedule,
│       │                               # ScreenTurnMonitor, ScreenIdleConfirmation, PromptHistoryController,
│       │                               # TerminalLaunchConfiguration, TerminalScreenTextHelper
│       ├── Theme/                      # MewtyTheme, MewtyTheme+Platform, ThemeParser,
│       │                               # ThemeManager, TOMLScanner
│       └── UI/                         # MainWindowController, WindowColumnsView, CloseConfirmation,
│                                       # ClipboardConfirmation, LocalKeyMonitor, TabRailView, TabRailContent,
│                                       # TabGroupHeaderView, TabGroupMenu, TabRowView,
│                                       # SubagentRowView, TerminalStageView, DetailsPanelView, QuickSwitcherPanel,
│                                       # ChromeDisplayPreferences, Details/, DesignSystem/, Settings/, Themes/
└── Tests/
    └── MewtyTests/                     # 35 个 Swift Testing 测试套件，按被测对象分文件；共用替身在 TestSupport.swift
```

---

## 4. 全只读事件驱动架构与状态融合

```mermaid
flowchart LR
    subgraph Terminal["Tab PTY (libghostty .exec)"]
        Shell["Shell / Agent CLI"]
        OSC["OSC 9;4 (Progress)\nOSC 0/2 (Title)\nOSC 7 (CWD) / OSC 133\nOSC 9/777 (Notification)"]
    end

    subgraph Triggers["只读事件层（零高频轮询）"]
        ProcWatch["ProcessExitWatcher\n(kqueue NOTE_EXIT)"]
        ProcInspect["ProcessInspector\n(Darwin libproc 按需触发)"]
        LogTail["LogTailWatcher + DirectoryFileWatcher\n(kqueue EVFILT_VNODE 增量 tail)"]
        Sidecar["SessionTitleMonitor\n(只读 SQLite / index kqueue)"]
    end

    subgraph Core["@MainActor 状态中心"]
        SM["AgentSessionStateMachine\n(OSC 9;4 > Title Spinner > Log > Screen)"]
        Tracker["AgentLogFollower → SubagentTracker\n+ PromptHistoryController"]
        Store["TabStore"]
        Notify["AgentNotificationCenter"]
    end

    subgraph UI["纯 AppKit 极简视图层"]
        Rail["TabRailView\n(有色小标题分组 + Tab + 折叠 Subagent 树 + Inbox)"]
        Stage["TerminalStageView\n(仅激活 Tab 渲染)"]
        Details["DetailsPanelView\n(可选 Info & Prompts)"]
        Palette["QuickSwitcherPanel (⌘⇧P)"]
    end

    OSC --> SM
    OSC --> ProcInspect
    Shell -.->|"输入防抖 / 进程退出"| ProcWatch
    ProcWatch --> ProcInspect
    Shell -->|"本地只读 .jsonl / sqlite"| LogTail
    Shell -->|"侧边标题库"| Sidecar
    LogTail --> Tracker
    Sidecar --> Tracker
    ProcInspect --> Store
    SM --> Store
    Tracker --> Store
    Store --> Notify
    Store --> Rail
    Store --> Stage
    Store --> Details
    Store --> Palette
```

### 4.1 3 态指示点与权限分级融合

- **3 态语义指示点 (`AgentStatus`)**：
  - `.running`：黄色缓慢呼吸（Agent / Subagent 正在工作）
  - `.idle`：绿色（已完成回合的 Agent / Subagent；纯 Shell 空闲为静默灰点）
  - `.waitingInput`：红色（需要用户确认 / 审批 / Subagent 报错）
- **权威层级 (`AgentSessionStateMachine`)**：
  1. **OSC 9;4 Progress Report**（最高优先级）：直接驱动 `.running` / `.waitingInput` / `.idle`，`.remove` 时自动释放所有权，避免单次工具进度条锁死后续信号；未持有所有权时收到的 `.remove` 会被忽略。
  2. **OSC 0/2 窗口标题 Spinner**（次优先级）：识别盲文/旋转字符、`✳` 就绪标记与注意力标题（如 Agy 提问或等待审批时的 `⚑ 1 needs you`，它不向 Mewty 发送 OSC 9;4），同时提取净化后的两行 Tab 会话标题（Line 1 固定工作目录/项目名，Line 2 展示实时任务标题）。
  3. **会话日志**（JSONL 增量流 + 侧边标题库）：决定一个回合何时开始、何时结束。
     - `AgentLogFollower` 跟踪一个会话的全部日志文件：主会话 `.jsonl` 每行只解析一次，同时得到提示词、会话状态、标题与 Subagent 记录；Subagent 的日志按上限 (`maxSubagentLogs`) 跟踪，每批记录处理完后再决定开关哪些文件：优先跟踪仍在运行的，已结束的保持打开，直到名额要让给别人，这样被唤起时能立即看到；
     - 开始跟踪一个已有会话时，Subagent 的日志若在它结束之后又写过，就读一遍，看它是否正在新的一轮；若最后一次写入早于当前 Agent 进程启动，运行它的进程已经不在，直接算作结束；
     - Claude 的 `<task-notification>` 以入队时间为准，出队和送达时的重复记录不算又一次结束；后台命令也发这种通知，但没有 Subagent 日志，因此不列入；
     - Claude 在 `~/.claude/sessions/<pid>.json` 里写明每个进程当前是哪个会话，以此认定日志：同一目录里同时开几个也不会认错，`/clear`、`/resume` 换了会话就改为跟踪新的那个，还没有日志时宁可等待也不猜。读不到这份记录（旧版本，或还停在信任目录的提示上）时才按工作目录与时间判断，并排除其他 Claude 进程正在用的日志；
     - 同一目录里同时开着几个 Agy 时，以进程自己打开着的会话目录 (`brain/<id>`) 认定日志，并排除别的 Agy 进程打开着的会话；认不出时才按工作目录与时间判断；
     - Agy 的创建结果不写明属于哪次调用：同一条 `PLANNER_RESPONSE` 里的 `invoke_subagent` 按顺序与结果配对，到下一条仍没有结果的视为未创建；`swarm` 的 worker 按名字绑定会话 ID；
     - Agy 的 Subagent 由 `[Message]` 开始新的一轮：主会话的 `Message sent to` 或它自己日志里收到的消息都算；它发回的消息以发送时间为准，因为主 Agent 忙时会晚些才收到；
     - `SubagentTracker` 不读文件，只把这些记录合并成每个 Subagent 一个节点，并管理侧栏的展开与自动折叠。每个节点记住上次结束的时间，不晚于它的记录属于已结束的那一轮，既不能重新打开该 Subagent，也不能结束之后被唤起的新一轮；
     - `AgyLogAdapter` 使用 `SQLiteReadOnly`（`SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX`）和 `kqueue` 实时读取会话标题；
  4. **屏幕推断**（可见屏幕底部 6 行、响铃、用户提交）：没有日志时独立判断；有日志时只在回合内区分 `.running` 与 `.waitingInput`，因为审批弹窗不会写进日志。
     - 屏幕不能结束日志认为仍在进行的回合，也不能重新打开日志认为已结束的回合；用户提交或按 Esc / Ctrl+C 后，日志的旧结论作废，直到它再次更新。
     - 日志漏记结束时，屏幕连续 30 秒看起来空闲且日志没有新状态，才判定回合结束（`ScreenIdleConfirmation`）。
     - 持续读屏（`ScreenTurnMonitor`）只在回合进行中运行，间隔 1.2–5 秒，超过 3 分钟的回合降到 8 秒；回合结束即停止。此外只在识别进程、响铃和用户按键时各读一两次。
  - 桌面通知（OSC 9 / 777）是 Agent 的明确表态，不参与上述排序，始终生效。
  - Agent 进程退出由 `kqueue NOTE_EXIT` 触发归位。
- **Subagent 状态 (`SubagentState`)**：运行中、等待输入、完成、失败（未读 / 已读）是同一个枚举的取值；日志记录用 `SubagentChange` 描述发生了什么，只有“开始”和“等待输入”能重开已结束的节点，迟到的进度记录不能。
- **一次 Agent 运行 (`AgentRun`)**：`TerminalSession` 把 PID、启动时间、会话 ID、日志路径与日志查找节奏集中放在一个值里；Agent 退出或被另一个进程替换时整体换新，上一个 Agent 的状态不会带到下一个。跨运行的状态（如已停用的日志路径、终端标题）仍由 `TerminalSession` 与状态机持有。
- **Agent 之间的差异**：名称、安装路径、配置目录、环境变量与标题前缀集中在 `AgentDescriptor`；日志格式、日志存放方式与提示词提取由各自的 `LogAdapter` 负责，共用的查找与文本处理在 `TranscriptFileSearch` 和 `PromptRecord`。
- **配置目录**：找日志时以正在运行的 Agent 进程自己的环境变量（`CLAUDE_CONFIG_DIR` / `HOME`，经 `KERN_PROCARGS2` 只读获取）为准，因此只写在 `.zshrc` 里的设置也有效；读不到时才依次使用 Mewty 设置、Mewty 自己的环境变量和默认目录。
- **前台探测 (`ForegroundProbe`)**：一次后台只读检查，得到前台进程、工作目录、项目信息与日志路径；`InspectionPolicy` 列出各种事件之后何时去看，`RetrySchedule` 负责重试，`TerminalSession` 只负责应用结果。回合开始时若还没找到日志，30 秒内再找几次，因为命令行自带提示词的 Agent（如 `agy -i`）开工后才创建日志。

### 4.2 主题系统（纯色极简）

- 内置 6 套纯色主题：暗色 `Nord`（默认）、`One Dark`、`Tokyo Night`、`Catppuccin Mocha`；亮色 `Paper`（默认）、`Solarized Light`。
- 支持跟随系统深浅色自动切换槽位，以及在 `~/.config/mewty/themes/*.mewtytheme` 中加载用户自定义 TOML 纯色主题（不读取第三方主题目录，无透明/毛玻璃/浮动卡片层级）。

---

## 5. 关键 macOS API 与性能保障

| 模块 | 原生 API | 保障点 |
| --- | --- | --- |
| 窗口与 Chrome | `NSWindow`（`.fullSizeContentView`、`unifiedCompact` 标题栏） | 左栏、Stage 标题、右栏按钮与原生交通灯像素级对齐；无多余分隔线与透明叠加层 |
| 终端渲染 | `GhosttyTerminal.AppTerminalView` + `.exec` | 隐藏 Tab 与窗口最小化/遮挡时立即停帧；中键粘贴在终端表面禁用以免误触 |
| 进程与 CWD | Darwin `libproc` (`PROC_PIDTBSDINFO` / `PROC_PIDVNODEPATHINFO` / `proc_pidpath` / `proc_listchildpids`) + `sysctl(KERN_PROCARGS2)` | 命中 Agent 即终止 BFS、跳过非包装子进程的 `argv` 读取、检测 `SZOMB` 僵尸态，零 `/bin/ps` 子进程 |
| 退出与文件监听 | `kqueue` (`EVFILT_PROC / NOTE_EXIT` + `EVFILT_VNODE`) | 退出与文件监听不使用轮询定时器（回合中的读屏见 4.1）；`LogTailWatcher` 复用 64KB 缓冲并限制首次/延迟创建/轮转读取上限，关闭 Tab 同步回收全部 fd |
| 通知与焦点 | `UNUserNotificationCenter` + `NSApp.dockTile` | 按 Tab/Subagent 槽位代际去重与自动撤回；Dock 徽标、Inbox 提示点、`⌘⇧U` 与命令面板 `!` 共用 `TabAttention` 判断，Subagent 报错在查看该 Tab 后不再计入；点击通知或 `⌘⇧U` 精准定位到目标 Tab / 展开折叠 Subagent 树 |
