# Mewty 产品与技术规格

## 1. 定位与技术栈

Mewty 是一款基于 `libghostty` 的 macOS 14+ 原生极简多 Agent 终端（纯 Swift 6 + AppKit），聚焦于在一个轻量终端中同时运行和导航多个 Coding Agent（`claude`、`pi`、`agy`）及普通 Shell 会话。

- **纯原生实现**：Swift 6 + AppKit + `mintmilk/libghostty-spm`（全局单 `TerminalController`，隐藏 Tab / 遮挡窗口停帧），禁止 Electron / WebView / 私有 API / 高频轮询。
- **严格只读观测**：仅通过 Darwin `libproc`、`sysctl(KERN_PROCARGS2)`、`kqueue`（`EVFILT_PROC` / `EVFILT_VNODE`）与只读 SQLite 观测进程与日志，不安装 Hook、不启监听服务、不改动任何第三方 Agent 或 Ghostty 配置。
- **性能目标**：常驻内存 `< 60 MB`，空闲 CPU `≈ 0%`。

## 2. 产品边界与已定行为

| 模块 | 规格 |
| --- | --- |
| **主题（恰好两款）** | 均为暗色：**One Dark**（纯色默认与回退）与 **Ink Mist（墨雾）**（唯一使用原生 `NSVisualEffectView` 毛玻璃的主题，仅作用于左栏、Details、Settings 侧栏与命令面板；开启“减少透明度/增强对比度”时自动回退 `#20252A` 实色）。两款主题下终端 Metal 画布均恒为 `background-opacity = 1`。 |
| **Ghostty 重叠设置（仅 4 项）** | `fontFamily`、`fontSize` 未设置时无损继承 Ghostty（含递归 `config-file` 引用），显式设置才覆盖并支持一键 `Inherit Ghostty`；`cursorBlink`（`cursor-style-blink`）与 `scrollbackLimitMB`（支持 `1–50 MB` 与 `0` = `Unlimited`，不限制时输出 `scrollback-limit-bytes = unlimited` + `scrollback-limit-lines = unlimited`）始终由 Mewty 独立控制，提供 `Reset` 回到 Mewty 默认（新装关闭 / 5 MB）。终端配色由活动主题负责，其余终端配置完全交由 Ghostty。 |
| **原生 Settings** | 由 `AppDelegate` 唯一持有单一窗口，无主窗口亦可打开。采用原生 AppKit 控件（`NSSwitch`、`NSButton`、`NSTextField`、`NSPopUpButton`、`NSSegmentedControl`、`NSSlider`、`NSSearchField`、`NSBox`）与系统语义色；最小化/隐藏时跳过重建，恢复即同步最新主题与设置。 |
| **精简 Details 面板** | 保留 `Info` 与 `Prompts` 两页：`Info` 展示单行真实工作目录与有值时才显示的 Git 分支（单击复制精确路径，右键支持该目录新建标签或用 VS Code 打开、未安装时回退 Finder）及默认折叠的按需 `Session & Processes`；`Prompts` 保留检索、跳转、定位与高亮。 |
| **统一状态点与单源待处理** | 单一 ~6 pt 状态点（黄点轻呼吸=运行，红点=等待/错误，绿点=仅确认完成，中性点=Shell/新开空闲/取消），无装饰性光晕。`TabAttention` 统一驱动 Inbox、Dock 去重计数、`⌘⇧U`（Next Tab Needing Attention）与命令面板 `!`（Needs Attention）；Inbox 仅列干预与未读，按 `主等待 > 子任务干预 > 未读` 排序。 |
| **导航与布局** | 通知点击、`⌘⇧U`、命令面板与标签快捷键共用“先定位（展开组/子任务、必要时退出 Inbox、滚动露出），再确认已读”；侧栏支持拖动分组头在顶层重排整个分组，以及拖动标签进行组内排序、拖入展开/折叠分组（缩进分组色线或胶囊高亮）、跨组移动与拖出分组（松手才移动，空组自动清理，Inbox 按优先级排序不可拖动）；后台刷新不抢命令面板或侧栏视口；`WindowColumnsView` 终端优先分配宽度，窄屏先自动收 Details、再自动收左栏，不污染用户偏好并支持拉宽自动恢复；用户手动打开的面板在窗口宽度不变时优先显示并由另一侧让位，窗口宽度变化后恢复默认收起顺序；`⌘N` 作为 `⌘T` 兼容别名共用创建与分组继承。 |
| **已移除功能与旧数据保护** | 移除 Details FILES 列表、配方/工作区快照、多编辑器/文件点击偏好、3 套指示点样式、5 款旧主题/自动深浅槽位/外部主题扫描与 TOML 解析。应用绝不扫描、删除或改写磁盘上遗留的 `~/.config/mewty/themes/` 与 `~/.config/mewty/recipes/`，启动时不重写旧版 `settings.json`。 |
