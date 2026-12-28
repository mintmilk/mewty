# 项目需求：macOS 原生极简多 Agent 终端（Otty 风格）

## 1. 核心目标
从零构建一个类似 Alma（多 Agent/Subagent 管理 + 对话标签导航）但交互与视觉极其克制、媲美 Otty 的 macOS 原生独立终端工具。打开这一个应用即可完成新建终端标签、运行多个 Coding Agent、查看 Subagent 状态以及秒切对话。

## 2. 硬性技术约束
- **纯原生技术栈**：仅使用 Swift + AppKit / SwiftUI（优先用 AppKit 管窗口、标签切换、快捷键和 `libghostty` 视图托管，SwiftUI 仅用于局部轻量组件）。
- **终端渲染底座**：集成 `libghostty`（架构与接入方式优先参考开源项目 `0x96f/justty` 和 `Lakr233/libghostty-spm`，尽量复用现成 SPM 封装，避免手工维护复杂的 Zig 编译链）。
- **严禁重型框架**：绝对不要使用 Electron、Tauri、WebView、xterm.js 或任何前端打包方案。
- **极致轻量**：常驻内存目标 < 60MB，空闲时 CPU 占用接近 0%（禁止高频 `ps` 轮询，必须事件驱动）。
- **Otty 极简美学**：无冗余侧边栏、无装饰性面板、无多余按钮；隐藏标准标题栏（`.fullSizeContentView`），键盘优先。

## 3. 核心功能模块
1. **原生多标签终端（基于 `libghostty`）**
   - 支持新建普通终端标签或直接启动指定 Agent 的标签（支持 `claude`、`codex`、`pi`、`agy` 等 CLI）。
   - 自动读取本机现有的 Ghostty 配置（字体、配色、基本快捷键），保证渲染手感和原版 Ghostty 一致。
2. **Agent 自动发现与状态接入**
   - 利用本应用天然持有每个 Tab PTY 的优势，通过 macOS 原生 `libproc` 监听子进程树与工作目录（CWD），自动识别当前标签正在运行的 Agent 与项目名。
   - 提供本地 Unix Domain Socket，接收来自 Agent Hooks 的轻量 JSON 状态事件（`running` / `waiting_input` / `idle`）。
3. **Subagent 层级展示**
   - 识别主 Agent 派生的 Subagent（通过 Hooks 事件 + `DispatchSourceFileSystemObject` / kqueue 增量 tail 本地会话 `.jsonl` 日志）。
   - 在极简导航区以可折叠树形结构展示 `Main Agent -> Subagent` 及当前任务状态，不遮挡主终端视野。
4. **对话标签导航栏（核心交互）**
   - 顶部或极窄侧边对话标签栏，每个标签仅显示：项目/任务名 + 极简 3 态指示点（运行中 / 等待确认 / 空闲）。
   - 全键盘驱动：`⌘T` 新建标签、`⌘1–9` 秒切标签、`⌘K` 快速跳转面板、快捷键展开/折叠 Subagent 树。

## 4. 执行规则（非常重要）
1. **不要直接开始写全部代码**。
2. 先基于以上需求，输出一份简洁的 `ARCHITECTURE.md`（目录结构、`libghostty` 集成方案、核心数据流、关键 macOS API 选型）以及分 4 个阶段的实施计划：
   - **Phase 1**：最小可编译工程 + `libghostty` 单窗口多标签终端壳子（先跑通渲染与基本输入）。
   - **Phase 2**：Otty 风格极简对话标签栏 + PTY 进程/CWD 识别 + 本地 Unix Socket 接收 Hook 状态。
   - **Phase 3**：Subagent 解析（Hooks + kqueue 增量日志监听）与极简折叠树 UI。
   - **Phase 4**：全键盘交互（`⌘1–9`、`⌘K` 面板）与内存/CPU 占用优化。
3. 等我确认方案后，再逐个阶段编码和编译验证。