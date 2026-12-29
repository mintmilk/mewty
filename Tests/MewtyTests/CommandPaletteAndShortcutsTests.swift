import AppKit
import Foundation
import Testing
@testable import MewtyCore

@Suite("Ghostty-Aligned Shortcuts, Command Palette & Lifecycle Hygiene")
struct CommandPaletteAndShortcutsTests {
    // MARK: - 1. Ghostty Keybind Parity & Zero Diagnostics

    @Test("GhosttyConfigLoader aligns with Ghostty defaults: preserves ⌘K clear_screen and validates all host unbinds with 0 diagnostics")
    @MainActor
    func ghosttyKeybindAlignmentAndZeroDiagnostics() {
        // Ensure libghostty is initialized before live config validation.
        _ = GhosttyRuntime.shared

        let unbinds = Set(GhosttyConfigLoader.hostUnboundKeybinds)

        // Ghostty terminal-native keys MUST remain bound in Ghostty (NOT unbound!).
        #expect(!unbinds.contains("super+k=unbind"))
        #expect(!unbinds.contains("super+c=unbind"))
        #expect(!unbinds.contains("super+v=unbind"))
        #expect(!unbinds.contains("super+a=unbind"))
        #expect(!unbinds.contains("super+=unbind"))
        #expect(!unbinds.contains("super+-=unbind"))
        #expect(!unbinds.contains("super+0=unbind"))

        // Ghostty app/palette/tab shortcuts owned by Mewty MUST be unbound cleanly.
        #expect(unbinds.contains("super+shift+p=unbind"))
        #expect(unbinds.contains("super+9=unbind"))
        #expect(unbinds.contains("super+digit_1=unbind"))
        #expect(unbinds.contains("super+digit_8=unbind"))
        #expect(unbinds.contains("ctrl+tab=unbind"))
        #expect(unbinds.contains("ctrl+shift+tab=unbind"))
        #expect(unbinds.contains("super+shift+,=unbind"))
        #expect(unbinds.contains("super+shift+w=unbind"))
        #expect(unbinds.contains("super+ctrl+f=unbind"))

        // Validate every generated default + unbind line against real GhosttyKit C API.
        let built = GhosttyConfigLoader.buildMergedConfig(userFiles: [])
        let diagnostics = GhosttyConfigLoader.validateWithGhostty(built.mergedConfig)
        #expect(diagnostics.isEmpty, "Unexpected Ghostty diagnostics: \(diagnostics)")
    }

    @Test("GhosttyRuntime.reloadUserConfiguration hot-reloads without diagnostics")
    @MainActor
    func runtimeReloadConfigurationSucceeds() {
        let ok = GhosttyRuntime.shared.reloadUserConfiguration()
        #expect(ok == true)
        #expect(GhosttyRuntime.shared.controller.lastConfigurationIssue == nil)
    }

    // MARK: - 2. Ghostty ⌘1–8 + ⌘9 Last Tab & ⌘⇧U Waiting Subagent Jump

    @Test("selectTabShortcut implements Ghostty goto_tab:1..8 and ⌘9 last_tab, and ⌘⇧U finds waiting subagents")
    @MainActor
    func ghosttyTabSlotShortcutsAndWaitingSubagentJump() {
        final class SlotSession: TabSessionProviding {
            let id = UUID()
            var workingDirectory: String
            var resolvedWorkingDirectory: String
            var projectName: String
            var gitBranch: String?
            var agentKind: AgentKind = .claude
            var status: AgentStatus = .idle
            var displayTitle: String
            var ttyName: String?
            var foregroundPID: pid_t?
            var trackedAgentPID: pid_t?
            var sessionID: String?
            var transcriptPath: String?
            var promptHistory: [PromptHistoryEntry] = []
            var latestNotification: String?
            var hasUnreadNotification = false
            var isTabSelected = false
            var subagents: [SubagentNode] = []
            var isSubagentTreeExpanded = true
            var hasExited = false
            var onChange: ((any TabSessionProviding) -> Void)?
            var onExited: ((any TabSessionProviding) -> Void)?

            init(index: Int) {
                self.workingDirectory = "/tmp/tab-\(index)"
                self.resolvedWorkingDirectory = "/tmp/tab-\(index)"
                self.projectName = "tab-\(index)"
                self.displayTitle = "tab-\(index)"
            }

            func markNotificationsRead() { hasUnreadNotification = false }
            func jumpToPrompt(id _: String) -> Bool { false }
            func currentProcessTree() -> [ProcessDescriptor] { [] }
            func terminate() { hasExited = true }
        }

        var nextIdx = 0
        let store = TabStore { _ in
            nextIdx += 1
            return SlotSession(index: nextIdx)
        }

        var created: [SlotSession] = []
        for _ in 1 ... 10 {
            created.append(store.createTab() as! SlotSession)
        }

        // ⌘1 -> Tab 1, ⌘8 -> Tab 8, ⌘9 -> Tab 10 (last_tab, matching Ghostty!)
        store.selectTabShortcut(slot: 1)
        #expect(store.activeTabID == created[0].id)

        store.selectTabShortcut(slot: 8)
        #expect(store.activeTabID == created[7].id)

        store.selectTabShortcut(slot: 9)
        #expect(store.activeTabID == created[9].id)

        // Tab 4 is `.running` itself, but hosts a `.waitingInput` subagent -> `⌘⇧U` jumps right to it!
        created[3].status = .running
        created[3].subagents = [
            SubagentNode(id: "sub-wait", name: "Explore", task: "Need confirmation", status: .waitingInput),
        ]
        // Tab 6 hosts an errored subagent -> `⌘⇧U` also cycles to it and skips the currently active waiting tab!
        created[5].status = .idle
        created[5].subagents = [
            SubagentNode(id: "sub-err", name: "Builder", task: "Build failed", status: .idle, isFinished: true, isError: true),
        ]
        store.selectTabShortcut(slot: 1)
        #expect(store.selectNextWaitingTab() == true)
        #expect(store.activeTabID == created[3].id)
        #expect(store.selectNextWaitingTab() == true)
        #expect(store.activeTabID == created[5].id)
    }

    // MARK: - 3. QuickSwitcherSearchEngine (⌘⇧P Command Palette & Quick Switcher)

    @Test("QuickSwitcherSearchEngine ranks waiting items first, supports ! waiting and > command modes, and fuzzy-matches tabs/subagents/launchers")
    func searchEngineModesAndFuzzyRanking() {
        let tab1 = UUID()
        let tab2 = UUID()
        let snapshots = [
            TabSnapshot(
                id: tab1,
                displayTitle: "Mewty · claude",
                projectName: "Mewty",
                workingDirectory: "/Users/dev/Mewty",
                gitBranch: "main",
                agentKind: .claude,
                status: .running,
                subagents: [
                    SubagentNode(id: "s1", name: "Explore", task: "Audit Ghostty shortcuts", status: .waitingInput),
                    SubagentNode(id: "s2", name: "Tester", task: "Run suite", status: .idle, isFinished: true),
                    SubagentNode(id: "s3", name: "Builder", task: "Compile error", status: .idle, isFinished: true, isError: true),
                ],
                isSubagentTreeExpanded: true,
                isActive: true
            ),
            TabSnapshot(
                id: tab2,
                displayTitle: "Backend API",
                projectName: "api-server",
                workingDirectory: "/Users/dev/api-server",
                gitBranch: "feat/auth",
                agentKind: .codex,
                status: .waitingInput,
                subagents: [],
                isSubagentTreeExpanded: true,
                isActive: false
            ),
        ]

        let catalog = QuickSwitcherSearchEngine.buildCatalog(snapshots: snapshots, defaultAgent: .claude)

        // 1. Default (empty query) floats waiting & errored items (`Backend API`, `Explore`, `Builder`) to the top.
        let defaultResults = QuickSwitcherSearchEngine.filter(items: catalog, query: "")
        #expect(defaultResults.count >= 10)
        #expect(defaultResults[0].isWaitingForInput == true)
        #expect(defaultResults[1].isWaitingForInput == true)
        #expect(defaultResults[2].isWaitingForInput == true)

        // 2. `!` prefix filters strictly to waiting/errored tabs & subagents.
        let waitingOnly = QuickSwitcherSearchEngine.filter(items: catalog, query: "!")
        #expect(waitingOnly.count == 3)
        #expect(waitingOnly.allSatisfy { ($0.status == .waitingInput && !$0.isFinished) || $0.isError })

        // 3. `>` prefix filters strictly to commands & launchers (Command Palette mode).
        let commandsOnly = QuickSwitcherSearchEngine.filter(items: catalog, query: "> clear")
        #expect(commandsOnly.first?.action == .runCommand(.clearScreen))
        #expect(commandsOnly.first?.shortcutHint == "⌘K")
        #expect(commandsOnly.allSatisfy { $0.category == .command || $0.category == .launch })

        let zoomInResults = QuickSwitcherSearchEngine.filter(items: catalog, query: "> increase font")
        #expect(zoomInResults.first?.shortcutHint == "⌘=")

        // Exact subtitle token (`feat/auth`) ranks Backend API at the top.
        let branchResults = QuickSwitcherSearchEngine.filter(items: catalog, query: "feat/auth")
        #expect(branchResults.first?.action == .selectTab(tab2))

        // 4. Fuzzy search finds Reload Configuration (`⌘⇧,`), subagent by task, and agent launchers.
        let reloadResults = QuickSwitcherSearchEngine.filter(items: catalog, query: "relcfg")
        #expect(reloadResults.contains { $0.action == .runCommand(.reloadConfig) && $0.shortcutHint == "⌘⇧," })

        let subResults = QuickSwitcherSearchEngine.filter(items: catalog, query: "audit ghostty")
        #expect(subResults.first?.action == .selectSubagent(tabID: tab1, subagentID: "s1"))

        let launchPi = QuickSwitcherSearchEngine.filter(items: catalog, query: "new pi")
        #expect(launchPi.first?.action == .launchTab(.agent(.pi)))
    }

    // MARK: - 4. End-to-End QuickSwitcherPanel, Occlusion & Deinit Hygiene

    @Test("MainWindowController executes Command Palette actions (launch agent, expand subagent, toggle sidebar) and pauses rendering when occluded")
    @MainActor
    func commandPaletteIntegrationAndWindowOcclusion() throws {
        final class PaletteStubSession: TabSessionProviding {
            let id = UUID()
            var workingDirectory: String
            var resolvedWorkingDirectory: String
            var projectName = "Mewty"
            var gitBranch: String? = "main"
            var agentKind: AgentKind
            var status: AgentStatus = .idle
            var displayTitle: String
            var ttyName: String?
            var foregroundPID: pid_t?
            var trackedAgentPID: pid_t?
            var sessionID: String?
            var transcriptPath: String?
            var promptHistory: [PromptHistoryEntry] = []
            var latestNotification: String?
            var hasUnreadNotification = false
            var isTabSelected = false
            var subagents: [SubagentNode] = []
            var isSubagentTreeExpanded = false
            var hasExited = false
            var onChange: ((any TabSessionProviding) -> Void)?
            var onExited: ((any TabSessionProviding) -> Void)?

            init(profile: TabLaunchProfile) {
                let dir = profile.workingDirectory ?? "/tmp/Mewty"
                self.workingDirectory = dir
                self.resolvedWorkingDirectory = dir
                self.agentKind = profile.agentKind
                self.displayTitle = profile.agentKind == .shell ? "Mewty" : "Mewty · \(profile.agentKind.displayName)"
            }

            func markNotificationsRead() { hasUnreadNotification = false }
            func jumpToPrompt(id _: String) -> Bool { false }
            func currentProcessTree() -> [ProcessDescriptor] { [] }
            func terminate() { hasExited = true }
        }

        let store = TabStore { PaletteStubSession(profile: $0) }
        let controller = MainWindowController(tabStore: store)
        defer { controller.close() }

        let first = try #require(store.sessions.first as? PaletteStubSession)
        first.subagents = [SubagentNode(id: "sub-1", name: "Explore", status: .running)]
        first.isSubagentTreeExpanded = false

        // 1. Toggle Command Palette on & off
        controller.toggleCommandPalette(nil)
        #expect(controller.isCommandPaletteVisibleForTesting == true)
        controller.toggleCommandPalette(nil)
        #expect(controller.isCommandPaletteVisibleForTesting == false)

        // 2. Selecting a subagent via palette activates parent tab and expands its collapsed tree!
        controller.executeQuickSwitcherAction(.selectSubagent(tabID: first.id, subagentID: "sub-1"))
        #expect(store.activeTabID == first.id)
        #expect(first.isSubagentTreeExpanded == true)

        // 3. Launching Codex via palette creates a new Codex tab
        controller.executeQuickSwitcherAction(.launchTab(.agent(.codex)))
        #expect(store.sessions.count == 2)
        #expect(store.activeSession?.agentKind == .codex)

        // 4. Running reloadConfig command succeeds without error
        controller.executeQuickSwitcherAction(.runCommand(.reloadConfig))
        #expect(GhosttyRuntime.shared.controller.lastConfigurationIssue == nil)

        // 5. Window miniaturization pauses stage rendering & dismisses palette; deminiaturization restores it.
        controller.toggleCommandPalette(nil)
        #expect(controller.isCommandPaletteVisibleForTesting == true)
        let window = try #require(controller.window)
        controller.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification, object: window))
        #expect(controller.stageView.isWindowOccluded == true)
        #expect(controller.isCommandPaletteVisibleForTesting == false)

        controller.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: window))
        #expect(controller.stageView.isWindowOccluded == false)
    }

    @Test("TabStore, TerminalSession, MewtyTerminalView, and QuickSwitcherPanel deallocate cleanly with zero retain cycles")
    @MainActor
    func zeroRetainCyclesOnTeardown() {
        weak var weakStore: TabStore?
        weak var weakSession: TerminalSession?
        weak var weakView: MewtyTerminalView?
        weak var weakPalette: QuickSwitcherPanel?

        autoreleasepool {
            let store = TabStore { profile in
                TerminalSession(profile: TabLaunchProfile(
                    agentKind: profile.agentKind,
                    command: "/bin/cat",
                    workingDirectory: profile.workingDirectory
                ))
            }
            let session = store.createTab(profile: .shell()) as! TerminalSession
            let palette = QuickSwitcherPanel()

            weakStore = store
            weakSession = session
            weakView = session.terminalView
            weakPalette = palette

            palette.applyQuery("claude")
            palette.dismiss()
            store.terminateAll()
        }

        #expect(weakStore == nil)
        #expect(weakSession == nil)
        #expect(weakView == nil)
        #expect(weakPalette == nil)
    }
}
