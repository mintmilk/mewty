# Mewty — Architecture & Implementation Plan

运行 `scripts/bundle-app.sh` 构建应用，使用 `open build/Mewty.app` 启动。应用标识为 `dev.mewty.terminal`。设置、配方和主题保存在 `~/.config/mewty/`。

构建后可将应用自带的 `mew` 链接到 PATH 中的目录。在项目根目录执行一次即可。

```sh
mkdir -p "$HOME/.local/bin"
ln -s "$PWD/build/Mewty.app/Contents/Resources/mew" "$HOME/.local/bin/mew"
```

`mew .` 或 `mew` 打开当前目录，`mew "项目路径"` 打开指定目录。已有窗口时，新建并选中一个标签页。移动应用后需要更新链接。

> macOS 原生极简多 Agent 终端（Otty 风格）：纯 Swift + AppKit + `libghostty`，零前端框架、零 Zig 本地编译链、零高频轮询。

---

## 1. 环境基线与架构约束

基于本机实测环境与 [spec.md](spec.md) 约束：

| 维度 | 事实 / 约束 | 架构决策 |
| --- | --- | --- |
| 编译工具链 | Apple Swift 6.4.2 + CommandLineTools（无 `Xcode.app`，无 `zig`） | **纯 SwiftPM (`Package.swift`)** 构建 + 轻量 `scripts/bundle-app.sh` 组装 `Mewty.app`，零 Xcode 工程与 Zig 依赖 |
| UI 栈 | 纯原生，AppKit 优先 | 窗口、Chrome、标签栏、快捷键、`⌘⇧P` 命令面板、终端宿主**全 AppKit**（不引入 WebView，也不为每个 Tab 套 SwiftUI `NSViewRepresentable`） |
| 权限模式 | 非沙盒（Sandbox Off） | `.exec` 真实登录 Shell/Agent PTY + `libproc` 跨子进程读取路径/CWD + Unix Socket 必需 |
| 性能红线 | 常驻内存 `< 60MB`，空闲 CPU `≈ 0%` | 单例共享 `TerminalController`；隐藏 Tab 停止 `DisplayLink`；全链路事件驱动（`kqueue` / OSC / Socket），禁止 `ps` 与高频轮询 |
| 目标 Agent | `claude`、`codex`、`pi`、`agy` 等 CLI | 支持普通 Shell 与直启 Agent Tab；统一事件协议 + 可插拔 JSONL 适配器 |

---

## 2. `libghostty` 最小集成方案（核心确认）

### 2.1 选型结论：直接复用 `Lakr233/libghostty-spm`

对比「自行封装 `GhosttyKit.xcframework` C API」与「引入 `Lakr233/libghostty-spm`」：

- **采用 `Lakr233/libghostty-spm` 作为 git submodule 放置在 `Vendor/libghostty-spm`（锁定 tag `2.2.2026122402`，对应上游 Ghostty `5123a918e0fc`）**，`Package.swift` 通过本地路径 `.package(path: "Vendor/libghostty-spm")` 引入，并依赖其导出的两个 Product：
  - **`GhosttyTerminal`**：直接提供 AppKit 原生 `AppTerminalView`（`NSView` 子类，内建 Metal Layer、`DisplayLink` 帧率控制、`NSTextInputClient` IME、鼠标/触控板/平滑滚动、剪贴板、`.exec` 真实 PTY、内置 `terminfo` 与 Shell Integration），以及经源码核实的真实进程查询属性 `terminalView.foregroundPid`（`ghostty_surface_foreground_pid` / `tcgetpgrp`）与 `terminalView.ttyName`。
  - **`GhosttyKit`**：直接暴露底层 `ghostty.h` C API，仅用于一处轻量需求——加载本机用户 Ghostty 配置前的诊断预校验（见 2.4）。
- **为什么最小**：无需安装 Zig、无需手写 ~2500 行 Metal + IME + 键盘映射样板代码；预编译 `GhosttyKit.xcframework` 由 SPM `binaryTarget` 自动拉取。

### 2.2 纯 SwiftPM 与 `.app` 资源路径契约

`Lakr233/libghostty-spm` 的 `GhosttyRuntimeResources.swift` 已原生兼容 `swift build` 产物组装 `.app`：它会优先从 `Bundle.main.resourceURL` 查找 `*_GhosttyTerminal.bundle`（内含 `Ghostty/shell-integration` 与 `terminfo`），再回退到 `Bundle.module`。

因此最小构建闭环为：
1. `Package.swift` 定义两个可执行 Target：
   - `Mewty`（AppKit GUI 主程序，依赖 `GhosttyTerminal` + `GhosttyKit`）
   - `mewty-hook`（极小纯 Foundation/Darwin CLI，**不链接** AppKit/GhosttyKit，启动 `< 3ms`，供 Agent Hooks 向 Unix Socket 发事件）
2. `scripts/bundle-app.sh`：执行 `swift build` → 组装 `build/Mewty.app/Contents/{MacOS/Mewty, Helpers/mewty-hook, Resources/Mewty.icns, Resources/GhosttyKit_GhosttyTerminal.bundle, Info.plist}` → Ad-hoc 签名（无 Sandbox Entitlement），保证正常获焦、菜单栏、`⌘Tab` 与 Shell Integration 生效。

### 2.3 单实例共享 `TerminalController` + 纯 AppKit 多标签托管

> 与 `0x96f/justty` 的关键差异：`justty` 为每个 Tab 创建一个 `TerminalController`（即每个 Tab 一个 `ghostty_app_t`）并用 SwiftUI `TerminalParkingView` 做离屏停放；Mewty 面向 `< 60MB` 内存目标，做两项精简：

1. **全局单 `TerminalController`（单 `ghostty_app_t`）**
   - 所有 Tab 的 `AppTerminalView` 共享同一个 `TerminalController` 实例，避免每 Tab 重复持有配置、字形缓存与 runtime。
   - 每个 Tab 拥有独立的 `AppTerminalView` 与 `TerminalSurfaceOptions`：
     ```swift
     TerminalSurfaceOptions(
         backend: .exec,
         workingDirectory: launchCwd,
         envVars: [
             "MEWTY_TAB_ID": tab.id.uuidString,
             "MEWTY_SOCKET": HookSocketServer.socketPath,
             "TERM_PROGRAM": "Mewty",
             "COLORTERM": "truecolor",
         ],
         command: launchCommand // nil 表示默认登录 Shell，或直启 "claude" / "pi" / ...
     )
     ```
   - 每个标签页通过 `MEWTY_TAB_ID` 标识自己，通过 `MEWTY_SOCKET` 接收 Agent 事件。找到 `mewty-hook` 时，终端会把它的路径写入 `MEWTY_HOOK_BIN`。

2. **纯 AppKit 多 Tab 容器（`TerminalStageView`）**
   - 所有存活 Tab 的 `AppTerminalView` 均保持挂载在窗口内的 `TerminalStageView` 上（`window != nil`），保证 `TerminalController` 的 `wakeupObserver` 持续排空后台 Tab 的 PTY IO 队列，防止后台 Agent 写满管道阻塞。
   - 切 Tab 时的精确生命周期切换：
     - 失活 Tab：`view.setSurfaceVisible(false)`（触发 `ghostty_surface_set_occlusion(false)` 并立即停掉其 `DisplayLink` → **0 GPU 渲染，≈0% CPU**）+ `view.isHidden = true`。
     - 激活 Tab：`view.isHidden = false` + `view.setSurfaceVisible(true)` + `view.fitToSize()` + `window.makeFirstResponder(view)`（瞬间切屏、无重建闪烁）。

### 2.4 无损继承本机 Ghostty 配置（避开 3 个上游坑点）

经审阅 `libghostty-spm` 源码，直接加载本机 Ghostty 配置有 3 个必须规避的陷阱：

1. **配置查找顺序（与原版 Ghostty macOS 一致）**
   - 按序合并 `~/.config/ghostty/config(.ghostty)` 与 `~/Library/Application Support/com.mitchellh.ghostty/config(.ghostty)`（均支持可选存在）。
2. **坑点 1：`TerminalTheme.default` 会静默覆盖用户配色**
   - `TerminalController` 默认参数 `theme: .default` 会追加 Alabaster/Afterglow 调色板，覆盖用户配置中的 `foreground`/`background`/`palette`。
   - **解法**：`GhosttyRuntime` 通过 `ThemeManager.activeTheme.makeGhosttyConfiguration(...)` 与 `MewtySettingsValues.makeGhosttyOverrides(respectingUserConfig:)` 精确叠加当前 Mewty 主题与用户显式修改的键，未修改项无损继承用户本机 Ghostty 配置（含字体与 `adjust-cell-height` 等）。
3. **坑点 2：单条诊断错误或跨行冲突会导致整份配置被拒绝**
   - `TerminalController.prepareConfig` 在 `ghostty_config_diagnostics_count(cfg) > 0` 时会直接抛错回退到 `.none`。例如本机配置中的 `keybind = global:cmd+ctrl+t=new_window` 或跨行冲突可能产生诊断警告。
   - **解法**：`GhosttyConfigLoader` 先用 `GhosttyKit` C API（`ghostty_config_new` / `ghostty_config_load_file` / `ghostty_config_finalize`）预检合并后的配置；若存在诊断，采用分治 + 跨行冲突收敛循环剔除报错行（仅丢弃报错行并记日志），再以 `.generated(mergedConfig)` 交给 `TerminalController`。
4. **坑点 3：`AppTerminalView.performKeyEquivalent` 会先于菜单拦截 Ghostty 绑定键**
   - `AppTerminalView` 收到主机管理的窗口/标签快捷键时，若 `keyIsBinding` 为真就会吃掉事件。
   - **解法**：**不做** `keybind = clear`（保留原版 Ghostty 的 `⌘K` 清屏、`⌘=`/`⌘+`/`⌘-`/`⌘0` 缩放、`⌘↑`/`⌘↓` 跳提示符、`⌘C`/`⌘V`/`⌘A` 等终端快捷键），仅在配置尾部精准追加主机接管键的解除绑定：
     ```ini
     keybind = super+t=unbind
     keybind = super+shift+t=unbind
     keybind = super+w=unbind
     keybind = super+shift+w=unbind
     keybind = super+n=unbind
     keybind = super+shift+p=unbind
     keybind = super+1=unbind
     ...
     keybind = super+9=unbind
     keybind = super+shift+e=unbind
     keybind = super+shift+r=unbind
     keybind = super+shift+i=unbind
     keybind = super+shift+u=unbind
     keybind = super+backslash=unbind
     keybind = super+,=unbind
     keybind = super+shift+,=unbind
     ```
     同时保留 Ghostty 内置 Shell Integration（`shell-integration = detect`），以获得零轮询的 `OSC 7`（CWD）与 `OSC 133`（命令完成）回调。

---

## 3. 目录结构设计

```text
mewty/
├── Package.swift                      # SwiftPM: MewtyCore (lib), Mewty (app), mewty-hook (CLI), MewtyTests
├── spec.md
├── ARCHITECTURE.md
├── Vendor/
│   └── libghostty-spm/                # git submodule (pinned tag 2.2.2026122402)
├── scripts/
│   ├── bundle-app.sh                  # 编译、组装并签名 build/Mewty.app
│   ├── install-hooks.sh               # 安装或移除 Claude Code 的 mewty-hook
│   └── test.sh                        # 运行 Swift Testing 测试
├── Resources/
│   ├── Info.plist                     # dev.mewty.terminal
│   ├── Mewty.svg                      # 黑猫图标矢量源文件
│   └── Mewty.icns                     # macOS 多尺寸图标
├── Sources/
│   ├── Mewty/                         # main.swift、AppDelegate.swift、MainMenu.swift
│   ├── MewtyHook/                     # mewty-hook，向本地 Unix Socket 转发 Agent 事件
│   └── MewtyCore/
│       ├── Autocomplete/              # 补全、路径匹配与命令历史
│       ├── Commands/                  # QuickSwitcherEngine 命令面板引擎
│       ├── Discovery/                 # 进程检测、Agent 状态与对话记录
│       ├── Ghostty/                   # 共享终端控制器、配置和 MewtyTerminalView
│       ├── Hooks/                     # HookEvent、HookSocketServer、HookBinaryLocator
│       ├── IO/                        # kqueue 文件/目录增量监听原语（VnodeMonitor、LogTailWatcher）
│       ├── Settings/                  # MewtySettings、AgentIntegrationDescriptor、配方与 Claude Hook 安装
│       ├── Subagents/                 # 各 Agent 日志适配器与 Subagent 任务树
│       ├── Support/                   # 日期解析、键码、路径与文本清洗公共工具
│       ├── Tabs/                      # TabStore、TerminalSession、状态机与子控制器
│       ├── Theme/                     # MewtyTheme、TOML/主题解析和切换
│       └── UI/                        # 主窗口、侧栏、DesignSystem、Details 与 Settings
└── Tests/
    └── MewtyTests/
```

---

## 4. 核心数据流与状态融合

### 4.1 全链路事件驱动架构

```mermaid
flowchart LR
    subgraph Terminal["Tab PTY (libghostty .exec)"]
        Shell["Shell / Agent CLI\n(env: MEWTY_TAB_ID, MEWTY_SOCKET)"]
        OSC["OSC 7 (CWD)\nOSC 133 (Cmd Done)\nOSC 2 (Title)"]
    end

    subgraph Triggers["事件触发层（零高频轮询）"]
        Sock["HookSocketServer\n(AF_UNIX + DispatchSourceRead)"]
        ProcWatch["ProcessExitWatcher\n(kqueue NOTE_EXIT)"]
        ProcInspect["ProcessInspector\n(libproc 1-shot 按需触发)"]
        LogTail["LogTailWatcher\n(kqueue EVFILT_VNODE 增量 tail)"]
    end

    subgraph Core["@MainActor 状态中心"]
        Store["TabStore\n(优先级融合: Hook > JSONL > libproc/OSC)"]
    end

    subgraph UI["纯 AppKit 极简视图层"]
        Rail["TabRailView\n(项目名 + 3态点 + 折叠树)"]
        Stage["TerminalStageView\n(仅激活 Tab 开启渲染)"]
        Palette["QuickSwitcherPanel (⌘⇧P)"]
    end

    Shell -->|"mewty-hook NDJSON"| Sock
    Shell -->|"追加写入 .jsonl"| LogTail
    OSC -->|"TerminalSurfaceDelegate"| ProcInspect
    Shell -.->|"Enter 防抖 / 进程退出"| ProcWatch
    ProcWatch --> ProcInspect
    Sock --> Store
    ProcInspect --> Store
    LogTail --> Store
    Store --> Rail
    Store --> Stage
    Store --> Palette
```

### 4.2 核心领域模型（精简）

- **`AgentStatus`（3 态指示点）**：
  - `.running`：黄色缓慢呼吸（Agent / Subagent 正在工作）
  - `.idle`：绿色（Agent / Subagent 已完成；纯 Shell 空闲保持静默灰点）
  - `.waitingInput`：红色（需要用户干预 / 权限确认 / Subagent 出错）
- **状态融合优先级（避免抖动与冲突）**：
  1. **强信号（Hook Socket）**：直接驱动 `.running` / `.waitingInput` / `.idle` 与 Subagent 增删，并直接提供 `session_id` / `transcript_path`。
  2. **中信号（JSONL 增量 Tail）**：当 Agent 未配置 Hook（或需补充 Subagent 实时任务描述）时，解析增量日志中的工具调用 / Subagent 派生 / 回合结束。
  3. **兜底信号（`libproc` + OSC 133 + kqueue `NOTE_EXIT`）**：
     - 即使完全未配置任何 Hook，只要前台进程识别为 Agent → 自动显示项目名 + `.running`；
     - kqueue 监听到 Agent 进程退出或收到 OSC 133 命令结束 → 立即强制归位 `.idle`（天然防 Hook 丢失导致的假死状态）。

### 4.3 Unix Socket Hook 协议（NDJSON）

- **Socket 路径**：`/tmp/mewty-<uid>.sock`（权限 `0600`，长度远小于 macOS `sun_path` 104 字节上限，启动时清理陈旧句柄），并通过 `MEWTY_SOCKET` 环境变量透传到每个 Tab。
- **单行 JSON 格式**：
  ```json
  {
    "v": 1,
    "tab_id": "550E8400-E29B-41D4-A716-446655440000",
    "agent": "claude",
    "event": "running | waiting_input | idle | subagent_start | subagent_stop | session_end",
    "session_id": "abc123",
    "transcript_path": "/Users/.../.claude/projects/.../abc123.jsonl",
    "cwd": "/Users/.../mewty",
    "subagent": {
      "id": "agent-adad2916",
      "name": "Explore",
      "task": "Analyze libghostty API",
      "state": "running | waiting_input | done | error",
      "transcript_path": "/Users/.../subagents/agent-adad2916.jsonl"
    }
  }
  ```
- **健壮性**：若 `tab_id` 缺失（如手动在外部配置触发），服务端可按 `cwd` + `pid` 匹配活跃 Tab；`mewty-hook` 在 Socket 不存在时静默 `exit 0`，绝不阻塞用户正常的终端 CLI 体验。

---

## 5. 关键 macOS API 选型

| 模块 | 选用的原生 API | 选型原因与防坑说明 |
| --- | --- | --- |
| 窗口与无边框 Chrome | `NSWindow`（`.fullSizeContentView`、`titleVisibility = .hidden`、`titlebarAppearsTransparent = true`） | 还原 Otty 极简质感；窗口背景色同步 `TerminalController.backgroundColor` 消除色差 |
| 终端渲染与 PTY | `GhosttyTerminal.AppTerminalView` + `.exec` + `GhosttyKit` C API | 原生 Metal 渲染与 `DisplayLink` 自适应休眠；隐藏 Tab 调用 `setSurfaceVisible(false)` 停帧 |
| 前台进程与 CWD | `terminalView.foregroundPid` + Darwin `libproc` (`proc_pidinfo` `PROC_PIDVNODEPATHINFO` / `PROC_PIDTBSDINFO`、`proc_pidpath`、`proc_listchildpids`) + `sysctl(KERN_PROCARGS2)` | 进程内系统调用（`< 0.1ms`），**零 `ps` 子进程**；`KERN_PROCARGS2` 可穿透 `node`/`bun` 包装精确识别 `claude`/`codex`/`pi` |
| 进程退出监听 | `DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit)` | 内核 `kqueue EVFILT_PROC / NOTE_EXIT` 推送，进程运行期间 0 轮询 |
| 本地 IPC | POSIX `socket(AF_UNIX, SOCK_STREAM)` + `DispatchSource.makeReadSource` | 零第三方网络库，非阻塞事件唤醒，空闲 0% CPU |
| JSONL 增量监听 | `open(..., O_EVTONLY)` + `DispatchSource.makeFileSystemObjectSource(eventMask: [.extend, .write, .delete, .rename])` | 内核 `kqueue EVFILT_VNODE` 推送；仅维护字节偏移 `offset` 增量读取，绝不全量重读大日志 |
| 全局快捷键与 `⌘⇧P` | `NSApp.mainMenu` + `NSEvent` 本地窗口路由 + 非激活抢占式浮动 `NSPanel` | 与 `libghostty` 定向 `unbind` 配合，保证 `⌘T`/`⌘N`/`⌘W`/`⌘1–9`/`⌘⇧P`/`⌘⇧E` 零延迟、不与终端原生 `⌘K` 清屏冲突 |

---

## 6. Phase 1–4 具体实现方案

### Phase 1：最小可编译工程 + `libghostty` 单窗口多标签壳子

- **目标**：验证零 Zig / 零 Xcode 的纯 SwiftPM 构建链，跑通本机 Ghostty 配置加载、Metal 渲染、中文/IME 输入、基础多标签切换与真实 Shell/Agent 启动。
- **核心交付**：
  1. `Package.swift`（锁定 `Lakr233/libghostty-spm` `2.2.2026122402`）与 `scripts/bundle-app.sh`、`Resources/Info.plist`。
  2. `GhosttyConfigLoader` + `GhosttyRuntime`（单共享 `TerminalController`，读取本机 Ghostty 配置、预检过滤诊断、定向 `unbind`、传入 `TerminalTheme()`）。
  3. `TerminalSession` + `TabStore`（最小骨架）+ `TerminalStageView`（纯 AppKit 多 `AppTerminalView` 托管与 `setSurfaceVisible` 显隐切换）。
  4. `MainWindowController`（`.fullSizeContentView` 透明标题栏）+ `MainMenu`（`⌘T` 新建普通 Tab、`⌘W` 关闭、`⌘⇧[`/`⌘⇧]` 切换、基础退出确认）。
- **验证标准**：
  - `swift build && ./scripts/bundle-app.sh` 一次通过，无警告错误。
  - 启动 `build/Mewty.app`：字体/行高（`adjust-cell-height = 20%`）/前景色与原版 Ghostty 一致；可流畅运行 `zsh`、`claude`、`pi`、`agy`；开 3 个 Tab 切换无闪烁、后台 Tab 输出不卡死、关闭 Tab 进程干净退出无僵尸进程。

### Phase 2：Otty 极简对话标签栏 + 事件驱动进程/CWD 识别 + Unix Socket Hook

- **目标**：成型 Otty 风格对话标签栏（项目名 + 3 态点），自动感知每个 Tab 的 Agent 与项目目录，并打通本地 Unix Socket 实时状态推送。
- **核心交付**：
  1. `TabRailView` / `TabRowView`：极窄可折叠左侧对话标签栏（默认宽度 `188pt`，`⌘\` 收起/展开；右侧可选 `DetailsPanelView` 默认 `220pt`，`⌘⇧R` 切换），仅展示「项目/任务名 + 3 态指示点」，无多余按钮和装饰线。
  2. `ProcessInspector` + `AgentClassifier` + `ProcessExitWatcher`：
     - 响应 `OSC 7` / `OSC 133` / `OSC 2` / Enter 防抖一次性触发 `libproc` + `KERN_PROCARGS2`；
     - 识别 `claude` / `codex` / `pi` / `agy`，提取 Git 仓库根目录名或目录 basename；
     - 识别到 Agent PID 即挂 `kqueue NOTE_EXIT`，退出瞬间复原 `.idle`。
  3. `HookSocketServer` + `MewtyHook`（`mewty-hook` CLI）+ `scripts/install-hooks.sh`：
     - 启动 `/tmp/mewty-<uid>.sock` 并通过 `MEWTY_SOCKET` + `MEWTY_TAB_ID` 注入 Tab；
     - 实现 Claude Code（`PreToolUse` / `Notification` / `Stop` / `SessionStart`）及通用 JSON Hook 协议接入，驱动 3 态指示点毫秒级切换。
  4. 单元测试：`AgentClassifierTests`、`HookEventTests`、`TabStoreTests`。
- **验证标准**：
  - 在 Tab 中 `cd` 切换目录，标签项目名即时更新；输入 `claude` 或 `pi` 自动识别为对应 Agent。
  - 用 `echo '{"tab_id":"...","event":"waiting_input"}' | mewty-hook` 或真实 Claude Hook 触发，指示点在 `< 20ms` 内切换 `running` / `waiting_input` / `idle`。
  - 空闲放置 60 秒，`Activity Monitor` / `top` 下 Mewty CPU 占用 `≈ 0.0%`。

### Phase 3：Subagent 发现（Hooks + kqueue 增量日志）与极简折叠树 UI

- **目标**：实时捕捉主 Agent 派生的 Subagent（如 Claude `Agent` 工具 / Agy `invoke_subagent`），以不遮挡终端视野的极简折叠树呈现 `Main Agent -> Subagent` 及各自任务状态。
- **核心交付**：
  1. `LogTailWatcher`：基于 `DispatchSourceFileSystemObject`（`kqueue EVFILT_VNODE`）的文件增量 tail + 目录新增文件监听；仅存 `offset`，按行增量解析，Tab 关闭/Agent 退出立即释放 fd。
  2. `AgentLogAdapter` 与实现：
     - 优先完善 `ClaudeLogAdapter`（监听主会话 `.jsonl` 中的 `Agent`/`Task` 调用与 `<session>/subagents/agent-*.jsonl` 增量状态，并结合 `SubagentStart` / `SubagentStop` Hook）；
     - 接入 `AgyLogAdapter`（`transcript.jsonl` 中的 `invoke_subagent`）及 `PiLogAdapter` / `CodexLogAdapter` 骨架与测试夹具。
  3. `SubagentTracker`：将 Hook 与 JSONL 增量流归并为稳定的 `TabState.subagents: [SubagentNode]` 树（支持自动折叠已完成项、高亮 `running` / `waiting_input` 子项）。
  4. `TabRailView` 折叠树扩展：在有 Subagent 的 Tab 下方极简缩进展示子项（名称/简短任务 + 3 态点），支持键盘展开/折叠，不遮挡右侧终端区域。
- **验证标准**：
  - 在 Mewty 内运行 Claude 派生 Subagent（或通过集成测试向模拟 `.jsonl` 追加事件），折叠树实时出现并更新状态，完成后自动标记完成/收起。
  - 验证大 `.jsonl`（> 10MB）增量追加时单次解析 `< 2ms`、内存无增长、关闭 Tab 后 `lsof` 无泄漏 fd。

### Phase 4：全键盘交互（`⌘1–9`、`⌘⇧P` 命令面板）与内存/CPU 极致优化

- **目标**：打磨全键盘零鼠标工作流与直启 Agent 入口，完成严格的内存（`< 60MB`）与 CPU（空闲 `≈ 0%`）基准实测与调优。
- **核心交付**：
  1. 完整键盘映射（与原版 Ghostty 对齐）：
     - `⌘N`：新建/重开主窗口（或新建 Tab）
     - `⌘T`：新建普通终端 Tab（继承当前 Tab 的 CWD）
     - `⌘⇧T`（或 `⌘⇧P` 内直启）：快速新建默认 Agent Tab（`claude` / `codex` / `pi` / `agy`）
     - `⌘1–8` / `⌘9`：秒切第 1–8 个对话 Tab，`⌘9` 跳至最后一个 Tab（Ghostty `last_tab`）
     - `⌘⇧P`：`QuickSwitcherPanel`（极简无边框浮动 `NSPanel`，支持模糊匹配已有 Tab、Subagent、`!` 等待过滤、`>` 命令模式，以及直启新 Agent 会话）
     - `⌘K`：保留原版 Ghostty `clear_screen` 清屏；`⌘=`/`⌘+`/`⌘-`/`⌘0` 字体缩放；`⌘,` 设置；`⌘⇧,` 热重载配置
     - `⌘⇧E`：展开/折叠当前 Tab 的 Subagent 树；`⌘\`：收起/展开左侧标签栏；`⌘⇧R`：展开/收起右侧 Details 面板；`⌘⇧I`：切换 Inbox 过滤
     - `⌘⇧[` / `⌘⇧]` 与 `⌃⇥` / `⌃⇧⇥`：上/下一个 Tab；`⌘⇧U`：一键跳到下一个 `waiting_input`（等待确认）的 Tab
  2. 性能 Profiling 与收敛：
     - 使用 `vmmap` / `footprint` / `sample` 实测 1 / 3 / 5 Tab 下的真实物理内存（Physical Footprint）；
     - 控制默认未显式配置时的 `scrollback-limit`（避免单 Tab 占用过高）；
     - 确保窗口最小化/切到后台（`NSApplication.didResignActiveNotification` / `occlusionState`）时所有次级观察者休眠；
     - 校验无循环引用（`TabStore` / `TerminalSession` / `AppTerminalView` 关闭后完整 `deinit`）。
- **验证标准**：
  - 全流程脱离鼠标可完成：新建 Agent Tab → 跑任务 → 查看/折叠 Subagent → `⌘⇧P` / `⌘1–9` / `⌘⇧U` 秒切响应。
  - Release 构建（3–5 个并发 Tab）：物理内存 `< 60MB`，空闲 30 秒平均 CPU `< 0.2%`（趋近 `0%`）。

---

## 7. 性能与资源红线保障清单

1. **单 `TerminalController` 共享**：全应用仅初始化 1 个 `ghostty_app_t`，杜绝每 Tab 复制字形/配置内存。
2. **隐藏 Tab 停帧不停 IO**：`setSurfaceVisible(false)` 停 `DisplayLink`，但保持视图在窗口树内排空 PTY，兼顾低功耗与后台 Agent 稳定运行。
3. **零高频轮询**：不使用 `Timer` 高频扫描进程，绝不调用 `/bin/ps`；全部由 `OSC` + `Unix Socket` + `kqueue (NOTE_EXIT / EVFILT_VNODE)` 驱动。
4. **增量流解析**：`LogTailWatcher` 仅保留 `UInt64` 偏移量与单行缓冲，不在内存中缓存完整历史 `.jsonl`。
5. **纯 AppKit 视图树**：避免为每个 Tab 叠加 `NSHostingView` 与 SwiftUI 状态图开销。
