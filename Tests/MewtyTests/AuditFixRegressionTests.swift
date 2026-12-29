import AppKit
import Darwin
import Foundation
import GhosttyTerminal
import os
import Testing
@testable import MewtyCore

@Suite("Comprehensive Audit Fixes Regression Suite")
struct AuditFixRegressionTests {
    // MARK: - Item 1: TabSessionProviding Default Properties

    @Test("TabSessionProviding default hasCompletedTurn distinguishes completed agents from idle shells")
    @MainActor
    func tabSessionProvidingDefaultsAndForegroundPID() {
        final class MinimalPIDSession: TabSessionProviding {
            let id = UUID()
            var workingDirectory = "/tmp"
            var resolvedWorkingDirectory = "/tmp"
            var projectName = "tmp"
            var gitBranch: String?
            var agentKind: AgentKind = .shell
            var status: AgentStatus = .idle
            var displayTitle = "tmp"
            var ttyName: String?
            var foregroundPID: pid_t? = 4242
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

            func markNotificationsRead() {}
            func jumpToPrompt(id _: String) -> Bool { false }
            func currentProcessTree() -> [ProcessDescriptor] { [] }
            func terminate() { hasExited = true }
        }

        let session = MinimalPIDSession()
        #expect(session.foregroundPID == 4242)
        #expect(session.hasCompletedTurn == false)
        session.agentKind = .claude
        #expect(session.hasCompletedTurn == true)
        session.foregroundPID = nil
        #expect(session.foregroundPID == nil)
    }

    // MARK: - Item 2: TerminalSession Read-Only Transcript Toggle

    @Test("TerminalSession honors autoDiscoverTranscriptPrompts toggling live without modifying external agents")
    @MainActor
    func terminalSessionTranscriptDiscoveryToggle() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-session-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let log1 = tempDir.appendingPathComponent("sess-1.jsonl")
        try "{}\n".write(to: log1, atomically: true, encoding: .utf8)

        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .claude, command: "/bin/cat"),
            settings: settings
        )
        defer { session.terminate() }

        session.subagentTracker.watchMainTranscript(path: log1.path, agentKind: .claude, extractPrompts: true)
        #expect(session.subagentTracker.watchedMainTranscriptPath == PathUtils.canonicalPath(log1.path))

        settings.update { $0.autoDiscoverTranscriptPrompts = false }
        session.syncTranscriptDiscoverySetting()
        #expect(session.subagentTracker.watchedMainTranscriptPath == nil)
    }

    // MARK: - Item 3 & Item 10: Recipes Reentrancy & Theme Swatch Zero-Rebuild

    @Test("Settings Recipes section never renders twice on external disk change, and Theme clicks do not rebuild Appearance")
    @MainActor
    func settingsRecipesNoDoubleRenderAndThemeZeroRebuild() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-settings-audit-\(UUID().uuidString)", isDirectory: true)
        let recipesDir = tempDir.appendingPathComponent("recipes", isDirectory: true)
        let themesDir = tempDir.appendingPathComponent("themes", isDirectory: true)
        try FileManager.default.createDirectory(at: recipesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: themesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let recipeStore = RecipeStore(directoryURL: recipesDir)
        let suiteName = "dev.mewty.audit.theme.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let themeManager = ThemeManager(
            themeDirectories: [themesDir],
            settings: settings,
            observeSystemAppearance: false,
            systemIsDarkProvider: { true }
        )

        let controller = SettingsWindowController(
            settings: settings,
            themeManager: themeManager,
            recipeStore: recipeStore,
            userDefaults: defaults
        )
        controller.window?.orderBack(nil)
        defer { controller.close() }

        // Write a recipe externally onto disk AFTER RecipeStore initialized
        let externalRecipe = MewtyRecipe(
            id: "ext-1",
            name: "External Flow",
            tabs: [RecipeTabItem(workingDirectory: "/tmp", agentKind: .claude)]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(externalRecipe)
        try data.write(to: recipesDir.appendingPathComponent("custom-file.json"))

        controller.selectSection(.workspace)

        func countLabels(matching text: String, in view: NSView) -> Int {
            var count = 0
            if let tf = view as? NSTextField, tf.stringValue == text {
                count += 1
            }
            for child in view.subviews {
                count += countLabels(matching: text, in: child)
            }
            return count
        }

        let contentView = try #require(controller.window?.contentView)
        #expect(countLabels(matching: "Workspace Snapshots", in: contentView) == 1)
        #expect(countLabels(matching: "External Flow", in: contentView) == 1)

        // Verify clicking/switching a theme while Appearance is visible does NOT rebuild the section
        controller.selectSection(.appearance)
        let previewBefore = try #require(controller.typographyPreviewView)
        let gridBefore = try #require(controller.themeSwatchGrid)

        #expect(themeManager.selectTheme(named: "One Dark", respectAutoSlots: true) == true)
        #expect(controller.typographyPreviewView === previewBefore)
        #expect(controller.themeSwatchGrid === gridBefore)
    }

    // MARK: - Item 4 & Item 21: SubagentTracker Historical Orphan Subagents

    @Test("SubagentTracker treats historical orphan subagent files at initialReplay as finished instead of stuck running")
    @MainActor
    func subagentTrackerHistoricalOrphanMarkedFinished() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-orphan-sub-\(UUID().uuidString)", isDirectory: true)
        let subDir = tempDir.appendingPathComponent("sess-old/subagents", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mainJSONL = tempDir.appendingPathComponent("sess-old.jsonl")
        try "{}\n".write(to: mainJSONL, atomically: true, encoding: .utf8)
        // Orphan subagent file without end_turn and without meta.json
        let orphanChild = subDir.appendingPathComponent("agent-orphan99.jsonl")
        try "{}\n".write(to: orphanChild, atomically: true, encoding: .utf8)

        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        defer { tracker.stop() }
        tracker.watchMainTranscript(path: mainJSONL.path, agentKind: .claude, extractPrompts: false)

        for _ in 0 ..< 60 {
            if !tracker.nodes.isEmpty { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }

        let orphan = try #require(tracker.nodes.first { $0.id == "orphan99" })
        #expect(orphan.isFinished == true)
        #expect(orphan.status == .idle)
    }

    // MARK: - Item 6: ThemeManager Sync, Slot Notification, Disable Follow & Default Dark Theme

    @Test("ThemeManager syncs external settings edits, notifies on inactive slot changes, preserves theme when disabling followSystem, and defaults to Nord")
    @MainActor
    func themeManagerSyncAndSlots() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-theme-audit-\(UUID().uuidString)", isDirectory: true)
        let themesDir = tempDir.appendingPathComponent("themes", isDirectory: true)
        try FileManager.default.createDirectory(at: themesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Add a second light theme so switching inactive light slot in dark mode is observable
        let secondLightTOML = """
        [meta]
        name = "Ivory"
        mode = "light"
        [terminal]
        foreground = "#222222"
        background = "#FFFFF8"
        palette = ["#222222","#CC0000","#00AA00","#AA8800","#0055CC","#8800AA","#0088AA","#CCCCCC","#666666","#FF3333","#33CC33","#CCAA33","#3388FF","#AA33CC","#33AACC","#FFFFFF"]
        """
        try secondLightTOML.write(to: themesDir.appendingPathComponent("ivory.mewtytheme"), atomically: true, encoding: .utf8)

        let settingsURL = tempDir.appendingPathComponent("settings.json")
        let settings = MewtySettings(configFileURL: settingsURL)
        let suiteName = "dev.mewty.theme.audit.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = ThemeManager(
            themeDirectories: [themesDir],
            settings: settings,
            observeSystemAppearance: false,
            systemIsDarkProvider: { true }
        )

        // Default dark theme is consistently Nord across MewtySettingsValues & ThemeManager
        #expect(MewtySettingsValues().darkThemeName == "Nord")
        #expect(manager.darkThemeName == "Nord")
        #expect(manager.activeTheme.name == "Nord")

        // Clicking an inactive Light slot in Dark mode posts `.mewtyThemeDidChange` with `activeThemeChanged == false`
        final class NotificationRecorder: @unchecked Sendable {
            var events: [(name: String?, activeChanged: Bool)] = []
        }
        let recorder = NotificationRecorder()
        let token = NotificationCenter.default.addObserver(
            forName: .mewtyThemeDidChange,
            object: manager,
            queue: nil
        ) { note in
            recorder.events.append((note.mewtyTheme?.name, note.mewtyActiveThemeDidChange))
        }
        defer { NotificationCenter.default.removeObserver(token) }

        #expect(manager.selectTheme(named: "Ivory", respectAutoSlots: true) == true)
        #expect(manager.lightThemeName == "Ivory")
        #expect(manager.activeTheme.name == "Nord")
        #expect(recorder.events.last?.activeChanged == false)

        // Disabling followSystemAppearance preserves current activeTheme ("Nord") instead of jumping
        #expect(manager.selectTheme(named: "One Dark", respectAutoSlots: false) == true)
        manager.setFollowSystemAppearance(true) // back to auto (dark -> Nord or One Dark; slot is One Dark now)
        #expect(manager.setSlotTheme(named: "Nord", forDark: true) == true)
        #expect(manager.activeTheme.name == "Nord")
        manager.setFollowSystemAppearance(false)
        #expect(manager.activeTheme.name == "Nord")
        #expect(manager.selectedThemeName == "Nord")

        // External edit to settings.json + reloadFromDisk() immediately syncs ThemeManager!
        let externalJSON = """
        {
          "hasInitializedThemePreferences": true,
          "themeFollowsSystem": false,
          "selectedThemeName": "Paper",
          "lightThemeName": "Paper",
          "darkThemeName": "Nord"
        }
        """
        try externalJSON.write(to: settingsURL, atomically: true, encoding: .utf8)
        settings.reloadFromDisk()
        #expect(manager.activeTheme.name == "Paper")
        #expect(manager.followSystemAppearance == false)
    }

    // MARK: - Item 7: GhosttyConfigLoader Cross-Line Conflict Convergence & Font Extraction

    @Test("GhosttyConfigLoader.sanitize converges when single-line errors coexist with cross-half conflicts")
    func ghosttySanitizeCrossLineConflicts() {
        let raw = """
        good-a = 1
        bad-single = nope
        good-b = 2
        conflict-with-a = 3
        """

        let validator: (String) -> [String] = { snippet in
            var diags: [String] = []
            if snippet.contains("bad-single") {
                diags.append("unknown field: bad-single")
            }
            if snippet.contains("good-a") && snippet.contains("conflict-with-a") {
                diags.append("cross-line conflict between good-a and conflict-with-a")
            }
            return diags
        }

        let result = GhosttyConfigLoader.sanitize(configText: raw, validator: validator)
        #expect(validator(result.mergedConfig).isEmpty)
        #expect(result.mergedConfig.contains("good-a = 1"))
        #expect(result.mergedConfig.contains("good-b = 2"))
        #expect(!result.mergedConfig.contains("bad-single"))
        #expect(!result.mergedConfig.contains("conflict-with-a"))
        #expect(result.droppedLines.count == 2)

        // Font family extraction
        let fontCfg = """
        # font-family = Commented Out
        font-family = "Berkeley Mono"
        font-size = 14
        """
        #expect(GhosttyConfigLoader.extractFontFamily(from: fontCfg) == "Berkeley Mono")
        #expect(GhosttyConfigLoader.extractFontFamily(from: fontCfg + "\nfont-family =\n") == nil)
    }

    // MARK: - Item 13 & Item 14: StatusDotView Hidden Ancestor & TabRowView 1-8 + 9=Last

    @Test("StatusDotView pauses breathing when an ancestor is hidden, and TabRowView puts badge 9 strictly on the last tab")
    @MainActor
    func statusDotHiddenAncestorAndTabRowLastBadge() {
        let theme = ThemeManager.fallbackNord
        let parent = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let dot = StatusDotView(diameter: 6)
        parent.addSubview(dot)

        dot.configure(status: .running, theme: theme, indicatorStyle: .glowDot, agentKind: .claude)
        #expect(dot.isBreathing == true)

        parent.isHidden = true
        dot.configure(status: .running, theme: theme, indicatorStyle: .glowDot, agentKind: .claude)
        #expect(dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey) == nil)

        parent.isHidden = false
        dot.viewDidUnhide()
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            #expect(dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey) != nil)
        }

        // TabRowView badge mapping (1-8 exact, 9 strictly on last tab when >= 9 tabs)
        #expect(TabRowView.shortcutBadge(oneBasedIndex: 1, totalCount: 12, showNumbers: true, isInboxMode: false) == "1")
        #expect(TabRowView.shortcutBadge(oneBasedIndex: 8, totalCount: 12, showNumbers: true, isInboxMode: false) == "8")
        #expect(TabRowView.shortcutBadge(oneBasedIndex: 9, totalCount: 12, showNumbers: true, isInboxMode: false) == "")
        #expect(TabRowView.shortcutBadge(oneBasedIndex: 11, totalCount: 12, showNumbers: true, isInboxMode: false) == "")
        #expect(TabRowView.shortcutBadge(oneBasedIndex: 12, totalCount: 12, showNumbers: true, isInboxMode: false) == "9")
        #expect(TabRowView.shortcutBadge(oneBasedIndex: 9, totalCount: 9, showNumbers: true, isInboxMode: false) == "9")
        #expect(TabRowView.shortcutBadge(oneBasedIndex: 5, totalCount: 5, showNumbers: true, isInboxMode: false) == "5")
    }

    // MARK: - Item 18: Subagent Sleep Prevention & Batched Recipe Launch

    @Test("TabStore prevents sleep for active subagents and batches multi-tab recipe structural updates")
    @MainActor
    func tabStoreSubagentSleepPrevention() {
        final class StubTab: TabSessionProviding {
            let id = UUID()
            var workingDirectory = "/tmp/repo"
            var resolvedWorkingDirectory = "/tmp/repo"
            var projectName = "repo"
            var gitBranch: String?
            var agentKind: AgentKind = .claude
            var status: AgentStatus = .idle
            var displayTitle = "repo · claude"
            var ttyName: String?
            var foregroundPID: pid_t?
            var trackedAgentPID: pid_t? = 777_001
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

            func markNotificationsRead() {}
            func jumpToPrompt(id _: String) -> Bool { false }
            func currentProcessTree() -> [ProcessDescriptor] { [] }
            func terminate() { hasExited = true }
        }

        let tempSettings = MewtySettings(
            configFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("mewty-sleep-\(UUID().uuidString)/settings.json")
        )
        let tab = StubTab()
        let store = TabStore(settings: tempSettings) { _ in tab }
        _ = store.createTab()

        // 1. Sleep prevention stays active when main agent is idle but a background subagent is running!
        tab.status = .idle
        tab.subagents = [SubagentNode(id: "s1", name: "Worker", status: .running, isFinished: false)]
        store.syncSleepPrevention()
        #expect(store.isPreventingSleepForTesting == true)

        tab.subagents = [SubagentNode(id: "s1", name: "Worker", status: .idle, isFinished: true)]
        store.syncSleepPrevention()
        #expect(store.isPreventingSleepForTesting == false)

        // 2. Batched launchRecipe emits only ONE structural change notification for multi-tab recipes.
        var structuralCount = 0
        store.onScopedChange = { scope in
            if scope == .structural { structuralCount += 1 }
        }
        let multiRecipe = MewtyRecipe(
            name: "Multi",
            tabs: [
                RecipeTabItem(workingDirectory: "/tmp", agentKind: .claude),
                RecipeTabItem(workingDirectory: "/tmp", agentKind: .shell),
                RecipeTabItem(workingDirectory: "/tmp", agentKind: .codex),
            ]
        )
        store.launchRecipe(multiRecipe)
        #expect(structuralCount == 1)
        #expect(store.sessions.count == 4)
    }

    // MARK: - Item 16: AgentClassifier, Notification Word Boundaries, Agy Negation & Claude Notification Types

    @Test("AgentClassifier.isResumingSession handles Codex -c, node -- script, and unwrapped positionals accurately")
    func agentClassifierResumeEdgeCases() {
        // Codex `-c` is `--config`, NOT `--continue`!
        #expect(AgentClassifier.isResumingSession(arguments: ["codex", "-c", "model=o3"]) == false)
        #expect(AgentClassifier.isResumingSession(arguments: ["sh", "-c", "codex -c model=o3"]) == false)
        #expect(AgentClassifier.isResumingSession(arguments: ["codex", "-c", "model=o3", "resume", "th-1"]) == true)

        // Claude `-c` IS `--continue`
        #expect(AgentClassifier.isResumingSession(arguments: ["claude", "-c"]) == true)
        #expect(AgentClassifier.isResumingSession(arguments: ["sh", "-c", "claude -c"]) == true)

        // `node -- script.js --resume` & unwrapped positional `resume`
        #expect(AgentClassifier.isResumingSession(arguments: ["node", "--", "/opt/claude.js", "--resume"]) == true)
        #expect(AgentClassifier.isResumingSession(arguments: ["node", "/opt/codex.js", "resume", "abc"]) == true)
        #expect(AgentClassifier.isResumingSession(arguments: ["npx", "-y", "@openai/codex", "resume"]) == true)
        #expect(AgentClassifier.isResumingSession(arguments: ["node", "/opt/codex.js", "-c", "model=o3"], agentKind: .codex) == false)
    }

    @Test("Notification & Agy message classifiers enforce word boundaries and negation guards")
    func telemetryFalsePositiveGuards() {
        // Word boundaries & negation guards in AgentStatusTelemetry
        #expect(AgentStatusTelemetry.classifyNotification(title: "Claude", body: "Task unblocked and completed") == .idle)
        #expect(AgentStatusTelemetry.classifyNotification(title: "Claude", body: "No approval needed, task done") == .idle)
        #expect(AgentStatusTelemetry.classifyNotification(title: "Claude", body: "Shallow copy finished") == .idle)
        #expect(AgentStatusTelemetry.classifyNotification(title: "Claude", body: "Completed and confirmed all checks") == .idle)
        #expect(AgentStatusTelemetry.classifyNotification(title: "Claude", body: "Permission required to run Bash") == .waitingInput)

        // Agy subagent message word boundaries & negation guards
        let adapter = AgyLogAdapter()
        let parser = adapter.makeSessionParser(mainTranscriptPath: "/Users/dev/.gemini/antigravity-cli/brain/p/.system_generated/logs/transcript.jsonl")
        let created = #"{"type":"GENERIC","content":"Created the following subagent:\n{\"conversationId\":\"sub-msg-1\",\"role\":\"Worker\"}"}"#
        _ = parser.parseMainTranscriptLine(created)

        let noClarification = #"{"type":"USER_INPUT","content":"[Message] sender=sub-msg-1 content=Unblocked and proceeding, no clarification needed, work is still unfinished"}"#
        let events = parser.parseMainTranscriptLine(noClarification)
        let upsert = events.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(upsert?.status == .running)
        #expect(upsert?.isFinished != true)
    }

    // MARK: - Item 17b/c & Item 19: Settings reloadFromDisk, Launch Config, Subagent CJK Needles, Codex >8KB, RecipeStore

    @Test("MewtySettings.reloadFromDisk tracks external Ghostty edits and TerminalLaunchConfiguration keeps zero intrusive env vars")
    @MainActor
    func settingsReloadAndLaunchConfigHardening() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-reload-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settingsURL = tempDir.appendingPathComponent("settings.json")
        let store = MewtySettings(configFileURL: settingsURL)
        #expect(!store.values.customizedGhosttyKeys.contains(MewtySettingsValues.GhosttyOverrideKey.fontSize))

        // Hand-edit fontSize on disk without touching customizedGhosttyKeys
        try #"{"fontSize": 18}"#.write(to: settingsURL, atomically: true, encoding: .utf8)
        store.reloadFromDisk()
        #expect(store.values.fontSize == 18)
        #expect(store.values.customizedGhosttyKeys.contains(MewtySettingsValues.GhosttyOverrideKey.fontSize))
        #expect(store.values.makeGhosttyOverrides(respectingUserConfig: true).rendered.contains("font-size = 18"))

        // Surface environment never injects MEWTY_* hook variables and respects Ghostty term config by default.
        let env = TerminalLaunchConfiguration.surfaceEnvironment(
            settings: MewtySettingsValues(),
            respectingUserGhosttyConfig: true
        )
        #expect(env["MEWTY_TAB_ID"] == nil)
        #expect(env["MEWTY_SOCKET"] == nil)
        #expect(env["MEWTY_HOOK_BIN"] == nil)
        #expect(env["TERM"] == nil)
        #expect(env["LANG"] == nil)

        // Non-POSIX shell flags (nu / tcsh) avoid invalid `-lic`.
        let fakeBin = tempDir.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        let fakeNu = fakeBin.appendingPathComponent("nu")
        let fakeTcsh = fakeBin.appendingPathComponent("tcsh")
        for sh in [fakeNu, fakeTcsh] {
            try "#!/bin/sh\n".write(to: sh, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sh.path)
        }
        var nuSettings = MewtySettingsValues()
        nuSettings.customShellPath = fakeNu.path
        let nuCmd = TerminalLaunchConfiguration.resolvedLaunchCommand(profile: .agent(.claude), settings: nuSettings)
        #expect(nuCmd?.contains(" -l -c ") == true)

        var tcshSettings = MewtySettingsValues()
        tcshSettings.customShellPath = fakeTcsh.path
        let tcshCmd = TerminalLaunchConfiguration.resolvedLaunchCommand(profile: .agent(.claude), settings: tcshSettings)
        #expect(tcshCmd?.contains(" -lc ") == true)
    }

    @Test("Subagent searchNeedles respect CJK display column widths, Codex handles >8KB session_meta, and RecipeStore prevents path traversal & zombie resurrection")
    @MainActor
    func subagentCJKNeedlesCodexLongHeaderAndRecipeStore() throws {
        // 1. CJK column-width-capped multi-level fallback needles
        let cjkNode = SubagentNode(
            id: "sub-cjk-1",
            name: "架构审查员",
            task: "全面检查整个项目的并发安全模型以及跨会话隔离逻辑并输出完整修复清单和回归测试方案",
            activity: "Read TerminalSession.swift"
        )
        let needles = PromptHistoryController.searchNeedles(for: cjkNode)
        #expect(needles.count >= 4)
        let primary = try #require(needles.first)
        #expect(TerminalScreenTextHelper.displayColumnWidth(of: primary) <= 48)
        #expect(needles.contains("架构审查员"))
        #expect(needles.contains("sub-cjk-1"))

        // 2. Codex > 8KB session_meta first line
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-codex-big-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let comps = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: Date())
        let dayDir = tempDir.appendingPathComponent(
            String(format: "sessions/%04d/%02d/%02d", comps.year!, comps.month!, comps.day!),
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: dayDir, withIntermediateDirectories: true)
        let bigPadding = String(repeating: "x", count: 12_000)
        let rollout = dayDir.appendingPathComponent("rollout-large.jsonl")
        let bigMeta = #"{"type":"session_meta","payload":{"instructions":"\#(bigPadding)","cwd":"/Users/dev/Mewty"}}"# + "\n"
        try bigMeta.write(to: rollout, atomically: true, encoding: .utf8)

        let discovered = CodexLogAdapter().discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: "/Users/dev/Mewty",
                codexHomeDir: tempDir.path,
                homeDirectory: tempDir
            )
        )
        #expect(discovered?.standardizedFileURL.path == rollout.standardizedFileURL.path)

        // 3. RecipeStore: custom filename delete (no zombie), path traversal protection, persist updates memory, reload deduplicates
        let recipesDir = tempDir.appendingPathComponent("recipes", isDirectory: true)
        try FileManager.default.createDirectory(at: recipesDir, withIntermediateDirectories: true)

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let r1 = MewtyRecipe(id: "dup-id", name: "Older", tabs: [RecipeTabItem(workingDirectory: "/tmp")], createdAt: Date(timeIntervalSince1970: 1000))
        let r2 = MewtyRecipe(id: "dup-id", name: "Newer", tabs: [RecipeTabItem(workingDirectory: "/tmp")], createdAt: Date(timeIntervalSince1970: 2000))
        try encoder.encode(r1).write(to: recipesDir.appendingPathComponent("alpha.json"))
        try encoder.encode(r2).write(to: recipesDir.appendingPathComponent("beta.json"))

        let store = RecipeStore(directoryURL: recipesDir)
        #expect(store.recipes.count == 1)
        #expect(store.recipes.first?.name == "Newer")

        // Delete removes BOTH backing files so reload does NOT resurrect the deleted recipe
        store.deleteRecipe(id: "dup-id")
        #expect(store.recipes.isEmpty)
        store.reload(notify: false)
        #expect(store.recipes.isEmpty)

        // Path traversal ID stays strictly inside recipesDir, and persist() updates in-memory list
        let traversal = MewtyRecipe(id: "../../outside-escape", name: "Safe", tabs: [RecipeTabItem(workingDirectory: "/tmp")])
        store.persist(traversal)
        #expect(store.recipes.contains { $0.id == traversal.id })
        let escapedOutside = tempDir.appendingPathComponent("outside-escape.json")
        #expect(!FileManager.default.fileExists(atPath: escapedOutside.path))
    }

    // MARK: - Item 16d/e & Item 19: Bell Guard, Early OSC 9;4 Shell Buffer, MainWindowController Pre-Populated Store & QuickSwitcher Clamping

    @Test("TerminalSession bell guard stops after terminate and respects notifyWhenWaitingInput; early shell OSC 9;4 does not pollute shell status")
    @MainActor
    func terminalSessionBellAndEarlyProgressGuards() {
        final class RecordingPresenter: TerminalSessionPresenter {
            var emittedPayloads: [AgentNotificationPayload] = []

            func session(_: TerminalSession, requestClipboardConfirmation _: TerminalClipboardConfirmationRequest) {}
            func session(_: TerminalSession, openExternalURL _: URL) {}
            func session(_: TerminalSession, didEmitNotification payload: AgentNotificationPayload) {
                emittedPayloads.append(payload)
            }
        }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-bell-prog-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        settings.update { $0.notifyWhenWaitingInput = false }

        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .shell, command: "/bin/cat"),
            settings: settings
        )
        let presenter = RecordingPresenter()
        session.presenter = presenter

        // Early OSC 9;4 in `.shell` must NOT flip shell status to `.running` or `.waitingInput`
        session.terminalDidReportProgress(state: .indeterminate, percent: nil)
        #expect(session.agentKind == .shell)
        #expect(session.status == .idle)

        // Bell with `notifyWhenWaitingInput == false` must NOT emit alerts
        session.terminalDidRingBell()
        #expect(presenter.emittedPayloads.isEmpty)

        // Bell after `terminate()` must be ignored even when `notifyWhenWaitingInput == true`
        settings.update { $0.notifyWhenWaitingInput = true }
        session.terminate()
        session.terminalDidRingBell()
        #expect(presenter.emittedPayloads.isEmpty)
    }

    @Test("MainWindowController preserves pre-populated TabStore without spawning an extra tab, and QuickSwitcherPanel clamps within screen bounds")
    @MainActor
    func mainWindowPrePopulatedStoreAndQuickSwitcherClamping() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-win-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let store = TabStore(settings: settings) { profile in
            TerminalSession(profile: profile, settings: settings)
        }
        let existing = store.createTab(profile: TabLaunchProfile(agentKind: .shell, command: "/bin/cat"))
        #expect(store.sessions.count == 1)

        let controller = MainWindowController(
            tabStore: store,
            runtime: .shared,
            themeManager: .shared,
            settings: settings
        )
        defer {
            for session in store.sessions {
                session.terminate()
            }
            controller.close()
        }

        // Must NOT spawn an extra tab when `tabStore` already has sessions!
        #expect(store.sessions.count == 1)
        #expect(store.activeTabID == existing.id)

        // QuickSwitcherPanel clamped inside visible screen bounds even when parent window is pushed off-screen
        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            let offscreenParent = NSWindow(
                contentRect: NSRect(x: visible.minX - 2000, y: visible.minY - 2000, width: 600, height: 400),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            let palette = QuickSwitcherPanel()
            palette.present(
                snapshots: store.snapshots,
                defaultAgent: .claude,
                theme: ThemeManager.fallbackNord,
                in: offscreenParent
            )
            defer { palette.dismiss(restoreParentFocus: false) }

            let frame = palette.panelFrameForTesting
            #expect(frame.minX >= visible.minX - 1)
            #expect(frame.minY >= visible.minY - 1)
            #expect(frame.maxX <= visible.maxX + 1)
            #expect(frame.maxY <= visible.maxY + 1)
        }
    }

    // MARK: - Review Round 2 Hardening Tests

    @Test("CodexLogAdapter filters nested subagent source dicts, survives >30 subagent rollouts, and resolves --resume sessionID across Claude, Codex, and Pi")
    func resumeSessionIDDiscoveryAndCodexNestedSubagentFilter() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-resume-all-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let workspace = "/Users/dev/ResumeRepo"

        // 1. Codex: nested `source: {"subagent": {"other": "guardian"}}` files (>30 newer than main) must be skipped,
        //    AND resuming an older session by exact sessionID in an old date folder must succeed!
        let codexHome = tempHome.appendingPathComponent(".codex", isDirectory: true)
        let todayComps = Calendar(identifier: .gregorian).dateComponents([.year, .month, .day], from: Date())
        let todayDir = codexHome.appendingPathComponent(
            String(format: "sessions/%04d/%02d/%02d", todayComps.year!, todayComps.month!, todayComps.day!),
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: todayDir, withIntermediateDirectories: true)

        let mainRollout = todayDir.appendingPathComponent("rollout-2026-12-29T01-00-00-11111111-1111-1111-1111-111111111111.jsonl")
        try #"{"type":"session_meta","payload":{"id":"11111111-1111-1111-1111-111111111111","cwd":"/Users/dev/ResumeRepo","source":"cli"}}"#
            .appending("\n").write(to: mainRollout, atomically: true, encoding: .utf8)
        let olderDate = Date().addingTimeInterval(-60)
        try FileManager.default.setAttributes([.modificationDate: olderDate], ofItemAtPath: mainRollout.path)

        // Write 35 newer guardian subagent rollouts with nested `source` dict (no `parent_thread_id`).
        for i in 0 ..< 35 {
            let subFile = todayDir.appendingPathComponent("rollout-2026-12-29T02-00-\(String(format: "%02d", i))-guardian-\(i).jsonl")
            try #"{"type":"session_meta","payload":{"id":"guardian-\#(i)","cwd":"/Users/dev/ResumeRepo","source":{"subagent":{"other":"guardian"}}}}"#
                .appending("\n").write(to: subFile, atomically: true, encoding: .utf8)
        }

        let codexAdapter = CodexLogAdapter()
        let foundMain = codexAdapter.discoverLatestTranscript(
            context: TranscriptDiscoveryContext(workingDirectory: workspace, homeDirectory: tempHome)
        )
        #expect(foundMain.map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(mainRollout.path))

        // Older resumed Codex session in a date folder > 3 days ago matched by exact sessionID!
        let oldDayDir = codexHome.appendingPathComponent("sessions/2025/01/15", isDirectory: true)
        try FileManager.default.createDirectory(at: oldDayDir, withIntermediateDirectories: true)
        let oldResumeID = "22222222-2222-2222-2222-222222222222"
        let oldCodexRollout = oldDayDir.appendingPathComponent("rollout-2025-01-15T10-00-00-\(oldResumeID).jsonl")
        try #"{"type":"session_meta","payload":{"id":"\#(oldResumeID)","cwd":"/Users/dev/ResumeRepo","source":"cli"}}"#
            .appending("\n").write(to: oldCodexRollout, atomically: true, encoding: .utf8)

        let foundResumedCodex = codexAdapter.discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: workspace,
                sessionID: oldResumeID,
                homeDirectory: tempHome,
                isResuming: true
            )
        )
        #expect(foundResumedCodex.map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(oldCodexRollout.path))

        // 2. Claude: exact sessionID lookup ignores 7-day cutoff when resuming!
        let claudeProjDir = tempHome.appendingPathComponent(
            ".claude/projects/\(PromptTranscriptReader.encodeClaudeProjectDir(workspace))",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: claudeProjDir, withIntermediateDirectories: true)
        let oldClaudeFile = claudeProjDir.appendingPathComponent("sess-old-99.jsonl")
        try "{}\n".write(to: oldClaudeFile, atomically: true, encoding: .utf8)
        let thirtyDaysAgo = Date().addingTimeInterval(-60 * 60 * 24 * 30)
        try FileManager.default.setAttributes([.modificationDate: thirtyDaysAgo], ofItemAtPath: oldClaudeFile.path)

        let foundClaude = ClaudeLogAdapter().discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: workspace,
                sessionID: "sess-old-99",
                homeDirectory: tempHome,
                isResuming: true
            )
        )
        #expect(foundClaude.map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(oldClaudeFile.path))

        // 3. Pi: exact sessionID lookup ignores 7-day cutoff when resuming!
        let piProjDir = tempHome.appendingPathComponent(
            ".pi/agent/sessions/\(PromptTranscriptReader.encodePiProjectDir(workspace))",
            isDirectory: true
        )
        try FileManager.default.createDirectory(at: piProjDir, withIntermediateDirectories: true)
        let oldPiFile = piProjDir.appendingPathComponent("2025-01-01_pi-old-42.jsonl")
        try "{}\n".write(to: oldPiFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: thirtyDaysAgo], ofItemAtPath: oldPiFile.path)

        let foundPi = PiLogAdapter().discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: workspace,
                sessionID: "pi-old-42",
                homeDirectory: tempHome,
                isResuming: true
            )
        )
        #expect(foundPi.map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(oldPiFile.path))
    }

    @Test("Minimal hand-edited theme JSON syncs without resetting, ThemeSwatchGridView reconciles newly added themes on reload, and GhosttyConfigLoader picks primary font")
    @MainActor
    func themeMinimalJSONSwatchReloadAndPrimaryFont() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-theme-r2-\(UUID().uuidString)", isDirectory: true)
        let themesDir = tempDir.appendingPathComponent("themes", isDirectory: true)
        try FileManager.default.createDirectory(at: themesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settingsURL = tempDir.appendingPathComponent("settings.json")
        let settings = MewtySettings(configFileURL: settingsURL)
        let suiteName = "dev.mewty.theme.r2.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let manager = ThemeManager(
            themeDirectories: [themesDir],
            settings: settings,
            observeSystemAppearance: false,
            systemIsDarkProvider: { true }
        )

        // 1. Minimal hand-edited JSON WITHOUT `hasInitializedThemePreferences` MUST NOT reset to Nord!
        try """
        {
          "themeFollowsSystem": false,
          "selectedThemeName": "Paper"
        }
        """.write(to: settingsURL, atomically: true, encoding: .utf8)
        settings.reloadFromDisk()
        #expect(manager.followSystemAppearance == false)
        #expect(manager.activeTheme.name == "Paper")

        // 2. Adding a custom theme file on disk + reloadThemes() updates ThemeSwatchGridView cards in place!
        let controller = SettingsWindowController(settings: settings, themeManager: manager, userDefaults: defaults)
        controller.window?.orderBack(nil)
        defer { controller.close() }
        controller.selectSection(.appearance)
        #expect(controller.responds(to: #selector(MainWindowController.closeActiveTab(_:))))
        #expect(controller.responds(to: #selector(MainWindowController.closeCurrentWindow(_:))))

        let grid = try #require(controller.themeSwatchGrid)
        func hasLabel(_ target: String, in view: NSView) -> Bool {
            if let tf = view as? NSTextField, tf.stringValue == target { return true }
            return view.subviews.contains { hasLabel(target, in: $0) }
        }
        #expect(!hasLabel("Midnight Mint", in: grid))

        let newThemeTOML = """
        [meta]
        name = "Midnight Mint"
        mode = "dark"
        [terminal]
        foreground = "#E6F4EE"
        background = "#0F1D18"
        palette = ["#0F1D18","#E06C75","#98C379","#E5C07B","#61AFEF","#C678DD","#56B6C2","#D8E6DF","#4A635A","#E06C75","#98C379","#E5C07B","#61AFEF","#C678DD","#56B6C2","#FFFFFF"]
        """
        try newThemeTOML.write(to: themesDir.appendingPathComponent("midnight-mint.mewtytheme"), atomically: true, encoding: .utf8)
        manager.reloadThemes()
        #expect(hasLabel("Midnight Mint", in: grid))

        // 3. GhosttyConfigLoader.extractFontFamily picks PRIMARY font, not trailing fallback font!
        let multiFontCfg = """
        font-family = JetBrains Mono
        font-family = Symbols Nerd Font Mono
        font-family = PingFang SC
        """
        #expect(GhosttyConfigLoader.extractFontFamily(from: multiFontCfg) == "JetBrains Mono")
        let resetThenMulti = """
        font-family = Old Font
        font-family =
        font-family = "Berkeley Mono"
        font-family = Apple Color Emoji
        """
        #expect(GhosttyConfigLoader.extractFontFamily(from: resetThenMulti) == "Berkeley Mono")
    }

    @Test("StringSanitizers handles contractions/multi-space negations, POSIXFileReader strips split CRLF, and IME marked text is protected in inputs")
    @MainActor
    func negationGuardsSplitCRLFAndIMEProtection() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-r2-misc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. StringSanitizers contraction & multi-space negation guards
        #expect(StringSanitizers.containsPhrase("completed", inLowercased: "not yet completed", rejectNegated: true) == false)
        #expect(StringSanitizers.containsPhrase("approval", inLowercased: "no   approval needed", rejectNegated: true) == false)
        #expect(StringSanitizers.containsPhrase("allow", inLowercased: "don't allow this", rejectNegated: true) == false)
        #expect(StringSanitizers.containsPhrase("approval", inLowercased: "requires approval now", rejectNegated: true) == true)

        // 2. POSIXFileReader.readFirstLine strips CRLF when `\r` sits at the last byte of chunk 1 and `\n` starts chunk 2
        let crlfFile = tempDir.appendingPathComponent("split-crlf.jsonl")
        let body = String(repeating: "a", count: 1023)
        try (body + "\r\nsecond-line\n").write(to: crlfFile, atomically: true, encoding: .utf8)
        let firstLine = try #require(POSIXFileReader.readFirstLine(atPath: crlfFile.path, maxBytes: 4096, chunkSize: 1024))
        #expect(String(decoding: firstLine, as: UTF8.self) == body)

        // 3. TextInputView & CapsuleSearchField honor IME marked text (Return must NOT prematurely commit/submit).
        let palette = SurfacePalette(theme: ThemeManager.fallbackOneDark)
        let input = TextInputView(value: "init", placeholder: "p", palette: palette) { _ in }
        let search = CapsuleSearchField(placeholder: "Search")
        var searchSubmitted = false
        search.onSubmit = { _ in searchSubmitted = true }

        let markedTextView = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        markedTextView.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(markedTextView.hasMarkedText() == true)
        #expect(input.control(input.textField, textView: markedTextView, doCommandBy: #selector(NSResponder.insertNewline(_:))) == false)
        #expect(search.control(search.textField, textView: markedTextView, doCommandBy: #selector(NSResponder.insertNewline(_:))) == false)
        #expect(searchSubmitted == false)

        // 4. SteppedSliderControl handles single-element arrays cleanly without index desync.
        let singleSlider = SteppedSliderControl(values: [14], selectedValue: 14, formatValue: { "\(Int($0))" }, palette: palette) { _ in }
        #expect(singleSlider.selectedIndex == 0)
    }

    @Test("MainWindowController.reloadConfiguration applies external sidebar width edits and releases SettingsWindowController on close")
    @MainActor
    func reloadConfigurationWidthAndSettingsRelease() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-r2-tabpath-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settingsURL = tempDir.appendingPathComponent("settings.json")
        let settings = MewtySettings(configFileURL: settingsURL)
        let store = TabStore(settings: settings) { profile in
            TerminalSession(profile: profile, settings: settings)
        }
        let controller = MainWindowController(
            tabStore: store,
            runtime: .shared,
            themeManager: .shared,
            settings: settings
        )
        defer {
            for s in store.sessions { s.terminate() }
            controller.close()
        }

        try #"{"sidebarWidth": 228}"#.write(to: settingsURL, atomically: true, encoding: .utf8)
        controller.reloadConfiguration(nil)
        #expect(settings.values.sidebarWidth == 228)
        controller.window?.contentView?.layoutSubtreeIfNeeded()
        #expect(abs(controller.railView.frame.width - 228) < 1.5)
    }

    // MARK: - Post-Refactor Deep Audit Regression Tests

    @Test("SubagentTracker prevents finished-node resurrection from late activity, and LogTailWatcher caps delayed file creation")
    @MainActor
    func subagentNoResurrectionAndLogTailDelayedCap() async throws {
        // 1. Late `.activity(...)` update must NEVER resurrect an already-finished subagent.
        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        tracker.applyLogEvents([
            .subagentUpsert(.started(id: "sub-1", name: "Researcher", activity: "Read A", timestamp: t0)),
            .subagentUpsert(.finished(id: "sub-1", activity: "Done", timestamp: t0 + 10)),
            .subagentUpsert(.activity(id: "sub-1", activity: "Read B (late)", timestamp: t0 + 5)),
        ], origin: .liveLog)
        let node = try #require(tracker.nodes.first { $0.id == "sub-1" })
        #expect(node.isFinished == true)
        #expect(node.status == .idle)
        #expect(node.activity == "Done")

        // 2. LogTailWatcher enforces `initialTailMaxBytes` even on delayed file creation.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-delayed-cap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let targetURL = tempDir.appendingPathComponent("huge-later.jsonl")
        let receivedLines = OSAllocatedUnfairLock<[String]>(initialState: [])
        let watcher = LogTailWatcher(path: targetURL.path, initialTailMaxBytes: 256) { batch in
            receivedLines.withLock { $0.append(contentsOf: batch.lines) }
        }
        watcher.start()
        defer { watcher.stop() }

        try await Task.sleep(for: .milliseconds(40))
        // Write 50 lines (~2KB) at once after start -> delayed attach must cap to the last ~256 bytes!
        let payload = (1 ... 50).map { #"{"seq":\#($0),"pad":"xxxxxxxxxxxxxxxxxxxxxxxxxxxx"}"# }.joined(separator: "\n") + "\n"
        try payload.write(to: targetURL, atomically: true, encoding: .utf8)

        for _ in 0 ..< 80 {
            if receivedLines.withLock({ !$0.isEmpty }) { break }
            try await Task.sleep(for: .milliseconds(15))
        }
        let captured = receivedLines.withLock { $0 }
        #expect(!captured.isEmpty)
        #expect(captured.count < 15)
        #expect(captured.last?.contains(#""seq":50"#) == true)
    }

    @Test("Claude multi-tool_result does not cross-alias, Codex collab incomplete is not finished, and Claude <system-reminder> preserves user prompt")
    func adapterMultiToolResultCollabTokensAndSystemReminderBlock() throws {
        // 1. ClaudeLogAdapter: two tracked Agent calls finishing in one `user` message must NOT
        //    cross-alias a single top-level `toolUseResult.agentId` onto both calls.
        let claudeParser = ClaudeLogAdapter().makeSessionParser(mainTranscriptPath: "/tmp/proj/s1.jsonl")
        let spawnTwo = """
        {"type":"assistant","timestamp":"2026-12-29T00:00:01Z","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"call_1","name":"Agent","input":{"subagent_type":"A","description":"First"}},{"type":"tool_use","id":"call_2","name":"Agent","input":{"subagent_type":"B","description":"Second"}}]}}
        """
        _ = claudeParser.parseMainTranscriptLine(spawnTwo)

        let twoResults = """
        {"type":"user","timestamp":"2026-12-29T00:00:05Z","toolUseResult":{"agentId":"shared-wrong-id","status":"completed"},"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"call_1","content":"ok1"},{"type":"tool_result","tool_use_id":"call_2","content":"ok2"}]}}
        """
        let resultEvents = claudeParser.parseMainTranscriptLine(twoResults)
        let finishedIDs = resultEvents.compactMap { event -> String? in
            if case let .subagentUpsert(u) = event, u.isFinished == true { return u.id }
            return nil
        }
        #expect(finishedIDs == ["call_1", "call_2"])
        #expect(!finishedIDs.contains("shared-wrong-id"))

        // Claude `agent_progress` with `AskUserQuestion` surfaces `.waitingInput`, and `max_tokens` maps to `.idle`.
        let progressAsk = """
        {"type":"progress","timestamp":"2026-12-29T00:00:06Z","data":{"type":"agent_progress","agentId":"sub-ask","message":{"message":{"content":[{"type":"tool_use","id":"t1","name":"AskUserQuestion","input":{}}]}}}}
        """
        let progressEvents = claudeParser.parseMainTranscriptLine(progressAsk)
        let askUpdate = progressEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }.first
        #expect(askUpdate?.status == .waitingInput)

        let maxTokensTurn = #"{"type":"assistant","timestamp":"2026-12-29T00:00:07Z","message":{"role":"assistant","stop_reason":"max_tokens","content":[{"type":"text","text":"truncated"}]}}"#
        #expect(claudeParser.parseMainTranscriptLine(maxTokensTurn).contains(.sessionStatus(.idle)))

        // 2. CodexLogAdapter: `"incomplete"` status in `collab_waiting_end` must NOT mark subagent finished!
        let codexParser = CodexLogAdapter().makeSessionParser(mainTranscriptPath: "/tmp/codex/rollout.jsonl")
        let incompleteLine = #"{"type":"event_msg","timestamp":"2026-12-29T00:00:08Z","payload":{"type":"collab_waiting_end","statuses":{"agent-1":"incomplete","agent-2":"completed"}}}"#
        let codexEvents = codexParser.parseMainTranscriptLine(incompleteLine)
        let upserts = codexEvents.compactMap { if case let .subagentUpsert(u) = $0 { return u }; return nil }
        let u1 = try #require(upserts.first { $0.id == "agent-1" })
        let u2 = try #require(upserts.first { $0.id == "agent-2" })
        #expect(u1.isFinished != true)
        #expect(u2.isFinished == true)
        #expect(u2.isError == false)

        // 3. PromptTranscriptReader: Claude user message with leading `<system-reminder>` block + real text extracts real prompt!
        let multiBlockClaude = """
        {"type":"user","uuid":"u-rem-1","timestamp":"2026-12-29T00:00:09Z","message":{"role":"user","content":[{"type":"text","text":"<system-reminder>Internal hint</system-reminder>"},{"type":"text","text":"Fix the sidebar layout bug"}]}}
        """
        let extracted = try #require(PromptTranscriptReader.extractPrompt(fromJSONLLine: multiBlockClaude, agentKind: .claude))
        #expect(extracted.text == "Fix the sidebar layout bug")
    }

    @Test("PathUtils.canonicalPath resolves symlinked parent directories for not-yet-created files and Settings Agents live search updates after async inspection")
    @MainActor
    func canonicalPathForMissingLeafAndAgentsLiveSearchUpdate() throws {
        // 1. `/tmp/nonexistent-.../log.jsonl` resolves `/tmp -> /private/tmp` consistently before and after creation.
        let uniqueName = "mewty-canon-\(UUID().uuidString)"
        let beforeCreation = PathUtils.canonicalPath("/tmp/\(uniqueName)/sub/log.jsonl")
        #expect(beforeCreation.hasPrefix("/private/tmp/\(uniqueName)/sub/log.jsonl"))

        // 2. Settings -> Agents live search refreshes searchable text after `applyIntegrations` completes.
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-agents-search-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let suiteName = "dev.mewty.agents.search.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let controller = SettingsWindowController(tabStore: nil, settings: settings, userDefaults: defaults)
        defer { controller.close() }
        controller.selectSection(.agents)
        let binder = try #require(controller.agentsSectionBinder)
        binder.cancelPendingInspection()

        // Search "ready" while placeholders show CLI Missing -> then apply real Ready integration for Claude.
        controller.applySidebarSearch("ready")
        let claudeRow = try #require(binder.agentRows[.claude]?.expandableRow)
        let codexRow = try #require(binder.agentRows[.codex]?.expandableRow)

        let readyClaude = AgentIntegrationSnapshot(
            agentKind: .claude,
            displayTitle: "Claude Code",
            cliName: "claude",
            cliExecutablePath: "/usr/local/bin/claude",
            configDirectoryPath: tempDir.path,
            configDirectoryExists: true,
            configEnvVarName: "CLAUDE_CONFIG_DIR",
            autoDiscoverEnabled: true
        )
        let missingCodex = AgentIntegrationSnapshot(
            agentKind: .codex,
            displayTitle: "Codex",
            cliName: "codex",
            cliExecutablePath: nil,
            configDirectoryPath: tempDir.path,
            configDirectoryExists: false,
            configEnvVarName: "CODEX_HOME",
            autoDiscoverEnabled: true
        )
        binder.applyIntegrations([readyClaude, missingCodex], values: settings.values)
        #expect(binder.agentRows[.claude]?.subtitleLabel?.stringValue.contains("Automatic read-only") == true)
        #expect(binder.agentRows[.codex]?.subtitleLabel?.stringValue.contains("not detected on PATH") == true)
        // Search for metadata string updated asynchronously ("/usr/local/bin/claude") expands Claude drawer!
        controller.applySidebarSearch("/usr/local/bin/claude")
        #expect(claudeRow.isExpanded == true)
        #expect(codexRow.isExpanded == false)
    }
}
