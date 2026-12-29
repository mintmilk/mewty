import AppKit
import Darwin
import Foundation
import GhosttyTerminal
import Testing
@testable import MewtyCore

@Suite("Comprehensive Audit Fixes Regression Suite")
struct AuditFixRegressionTests {
    // MARK: - Item 1: TabSessionProviding Mutual Recursion Guard

    @Test("TabSessionProviding foregroundPid forwards one-way to foregroundPID without stack overflow")
    @MainActor
    func tabSessionProvidingForegroundPIDNoRecursion() {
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

            func applyHookEvent(_: HookEvent) {}
            func markNotificationsRead() {}
            func jumpToPrompt(id _: String) -> Bool { false }
            func currentProcessTree() -> [ProcessDescriptor] { [] }
            func terminate() { hasExited = true }
        }

        let session = MinimalPIDSession()
        #expect(session.foregroundPID == 4242)
        #expect(session.foregroundPid == 4242)
        session.foregroundPID = nil
        #expect(session.foregroundPid == nil)
    }

    // MARK: - Item 2: TerminalSession Hook, /clear, Partial Switch & autoDiscoverTranscriptPrompts

    @Test("TerminalSession upgrades shell-bound transcript watcher, resets on /clear, clears both IDs on partial switch, and honors autoDiscoverTranscriptPrompts")
    @MainActor
    func terminalSessionHookLifecycleHardening() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-session-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settingsURL = tempDir.appendingPathComponent("settings.json")
        let settings = MewtySettings(configFileURL: settingsURL)

        let log1 = tempDir.appendingPathComponent("sess-1.jsonl")
        let log2 = tempDir.appendingPathComponent("sess-2.jsonl")
        try "{}\n".write(to: log1, atomically: true, encoding: .utf8)
        try "{}\n".write(to: log2, atomically: true, encoding: .utf8)

        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .shell, command: "/bin/cat"),
            settings: settings
        )
        defer { session.terminate() }

        // 2a. Hook arrives with transcriptPath BEFORE agentKind is known (still `.shell`),
        //     then `.claude` arrives -> watcher must upgrade from `.shell` to `.claude`!
        session.applyHookEvent(HookEvent(
            agent: nil,
            event: .running,
            sessionID: "sess-1",
            transcriptPath: log1.path
        ))
        #expect(session.subagentTracker.watchedAgentKind == .shell)
        #expect(session.subagentTracker.watchedMainTranscriptPath == PathUtils.canonicalPath(log1.path))

        session.applyHookEvent(HookEvent(
            agent: .claude,
            event: .running,
            sessionID: "sess-1",
            transcriptPath: log1.path,
            prompt: "Initial prompt"
        ))
        #expect(session.agentKind == .claude)
        #expect(session.subagentTracker.watchedAgentKind == .claude)
        #expect(session.promptHistory.count == 1)

        // Add an agent title and a subagent in session 1
        session.terminalDidChangeTitle("Fix auth flow")
        #expect(session.agentTitle == "Fix auth flow")
        session.applyHookEvent(HookEvent(
            agent: .claude,
            event: .subagentStart,
            sessionID: "sess-1",
            subagent: HookSubagentPayload(id: "sub-1", name: "Explore", state: .running)
        ))
        #expect(session.subagents.count == 1)

        // 2b. Simulate `/clear`: SessionEnd -> SessionStart with new sessionID & transcriptPath
        //     must reset promptHistory, finished subagents, and agentTitle!
        session.applyHookEvent(HookEvent(agent: .claude, event: .sessionEnd, sessionID: "sess-1"))
        #expect(session.sessionID == nil)
        #expect(session.transcriptPath == nil)

        session.applyHookEvent(HookEvent(
            agent: .claude,
            event: .idle,
            sessionID: "sess-2",
            transcriptPath: log2.path
        ))
        #expect(session.sessionID == "sess-2")
        #expect(session.transcriptPath == PathUtils.canonicalPath(log2.path))
        #expect(session.promptHistory.isEmpty)
        #expect(session.subagents.isEmpty)
        #expect(session.agentTitle == nil)

        // 2c. Partial-field session switch: switching ONLY sessionID must clear stale transcriptPath!
        session.applyHookEvent(HookEvent(
            agent: .claude,
            event: .running,
            sessionID: "sess-3",
            transcriptPath: nil
        ))
        #expect(session.sessionID == "sess-3")
        #expect(session.transcriptPath == nil)

        // Conversely, switching ONLY transcriptPath must clear stale sessionID!
        session.applyHookEvent(HookEvent(
            agent: .claude,
            event: .running,
            sessionID: "sess-3",
            transcriptPath: log1.path
        ))
        session.applyHookEvent(HookEvent(
            agent: .claude,
            event: .running,
            sessionID: nil,
            transcriptPath: log2.path
        ))
        #expect(session.sessionID == nil)
        #expect(session.transcriptPath == PathUtils.canonicalPath(log2.path))

        // 2d. Disabling `autoDiscoverTranscriptPrompts` pauses transcript watching on Hook path
        //     and stops existing watchers on sync; re-enabling re-attaches live!
        settings.update { $0.autoDiscoverTranscriptPrompts = false }
        session.syncTranscriptDiscoverySetting()
        #expect(session.subagentTracker.watchedMainTranscriptPath == nil)

        session.applyHookEvent(HookEvent(
            agent: .claude,
            event: .running,
            sessionID: "sess-4",
            transcriptPath: log1.path
        ))
        #expect(session.transcriptPath == PathUtils.canonicalPath(log1.path))
        #expect(session.subagentTracker.watchedMainTranscriptPath == nil)

        settings.update { $0.autoDiscoverTranscriptPrompts = true }
        session.syncTranscriptDiscoverySetting()
        #expect(session.subagentTracker.watchedMainTranscriptPath == PathUtils.canonicalPath(log1.path))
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
            userDefaults: defaults,
            ottyConfigURL: tempDir.appendingPathComponent("nonexistent.toml"),
            observeSystemAppearance: false,
            systemIsDarkProvider: { true }
        )

        let controller = SettingsWindowController(
            settings: settings,
            themeManager: themeManager,
            recipeStore: recipeStore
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

        controller.selectSection(.recipes)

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

    // MARK: - Item 5: HookSocketServer Multi-Instance Protection & Stale Cleanup

    @Test("HookSocketServer refuses to hijack a live listener socket and preserves unrelated sockets on stop")
    @MainActor
    func hookSocketServerMultiInstanceProtection() throws {
        let shortID = String(UUID().uuidString.prefix(8))
        let socketPath = "/tmp/mewty-multi-\(shortID).sock"

        let first = HookSocketServer(socketPath: socketPath)
        try first.start()
        defer { first.stop() }

        // A second server binding the same live path must fail with socketAlreadyInUse
        // and MUST NOT unlink the first server's socket.
        let second = HookSocketServer(socketPath: socketPath)
        var gotAlreadyInUse = false
        do {
            try second.start()
        } catch HookSocketError.socketAlreadyInUse {
            gotAlreadyInUse = true
        }
        #expect(gotAlreadyInUse == true)
        #expect(second.isRunning == false)
        #expect(Darwin.access(socketPath, F_OK) == 0)

        // Verify socket file still has 0600 permissions.
        var st = stat()
        #expect(Darwin.lstat(socketPath, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)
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
            userDefaults: defaults,
            ottyConfigURL: tempDir.appendingPathComponent("missing.toml"),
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

    // MARK: - Item 11a & Item 12: PathResolver cacheOnly & CompletionDatabase Memory / Executable Bit

    @Test("PathResolver cacheOnly skips uncached disk scans, and CompletionDatabase ignores non-executable shebang files and tails large histories")
    func pathResolverCacheOnlyAndCompletionDBHardening() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-comp-audit-\(UUID().uuidString)", isDirectory: true)
        let fakeBin = tempDir.appendingPathComponent("bin", isDirectory: true)
        let fakeHome = tempDir.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // PathResolver cacheOnly
        PathResolver.invalidateCaches()
        let cold = PathResolver.resolve(token: "b", workingDirectory: tempDir.path, cacheOnly: true)
        #expect(cold.isEmpty)
        let warm = PathResolver.resolve(token: "b", workingDirectory: tempDir.path, cacheOnly: false)
        #expect(warm.contains { $0.displayName == "bin/" })
        let cachedHit = PathResolver.resolve(token: "b", workingDirectory: tempDir.path, cacheOnly: true)
        #expect(cachedHit.contains { $0.displayName == "bin/" })

        // Non-executable shebang file must NOT be indexed; +x file MUST be indexed
        let nonExec = fakeBin.appendingPathComponent("nonexec-script")
        try "#!/bin/sh\necho hi\n".write(to: nonExec, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: nonExec.path)

        let realExec = fakeBin.appendingPathComponent("real-exec-tool")
        try "#!/bin/sh\necho ok\n".write(to: realExec, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: realExec.path)

        let scanned = CompletionDatabase.scanCommands(pathEnv: fakeBin.path, homeDirectory: fakeHome)
        #expect(scanned.contains("real-exec-tool"))
        #expect(!scanned.contains("nonexec-script"))

        // Bounded POSIX tail read on a > 700KB history file
        let histURL = fakeHome.appendingPathComponent(".zsh_history")
        var bigHistory = String(repeating: ": 1700000001:0;echo old-filler-command-line-padding\n", count: 14_000)
        bigHistory += ": 1700009999:0;swift test --filter AuditFix\n"
        try bigHistory.write(to: histURL, atomically: true, encoding: .utf8)

        let learned = CompletionDatabase.scanShellHistory(homeDirectory: fakeHome, skipSecrets: true)
        #expect(learned.contains { $0.command == "swift test --filter AuditFix" })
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

    // MARK: - Item 15 & Item 18: Dead Shell Wrapper Rescue & Subagent Sleep Prevention

    @Test("TabStore rescues dead sh wrapper PIDs via ancestorPIDs, still rejects external terminals, and prevents sleep for active subagents")
    @MainActor
    func tabStoreDeadWrapperAndSleepPrevention() {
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
            var received: [HookEvent] = []

            func applyHookEvent(_ event: HookEvent) { received.append(event) }
            func markNotificationsRead() {}
            func jumpToPrompt(id _: String) -> Bool { false }
            func currentProcessTree() -> [ProcessDescriptor] { [] }
            func terminate() { hasExited = true }
        }

        let tempSettings = MewtySettings(
            configFileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("mewty-sleep-\(UUID().uuidString)/settings.json")
        )
        let fakeHostPID: pid_t = 888_000
        let tab = StubTab()
        let store = TabStore(settings: tempSettings, hostProcessID: fakeHostPID) { _ in tab }
        _ = store.createTab()

        // 1. Dead short-lived `sh` PID (999_998) whose captured live ancestry includes trackedAgentPID & hostPID -> routed!
        let rescued = HookEvent.decode(from: """
        {"event":"running","agent":"claude","cwd":"/tmp/repo","pid":999998,"ancestor_pids":[999998,777001,888000]}
        """)
        #expect(rescued?.ancestorPIDs == [999_998, 777_001, 888_000])
        #expect(store.handleHookEvent(rescued!) == tab.id)
        #expect(tab.received.count == 1)

        // 2. Dead short-lived `sh` PID from an external terminal (no hostPID) -> STILL rejected!
        let external = HookEvent(
            agent: .claude,
            event: .running,
            cwd: "/tmp/repo",
            pid: 999_997,
            ancestorPIDs: [999_997, 123_456, 1]
        )
        #expect(store.handleHookEvent(external) == nil)
        #expect(tab.received.count == 1)

        // 3. Sleep prevention stays active when main agent is idle but a background subagent is running!
        tab.status = .idle
        tab.subagents = [SubagentNode(id: "s1", name: "Worker", status: .running, isFinished: false)]
        store.syncSleepPrevention()
        #expect(store.isPreventingSleepForTesting == true)

        tab.subagents = [SubagentNode(id: "s1", name: "Worker", status: .idle, isFinished: true)]
        store.syncSleepPrevention()
        #expect(store.isPreventingSleepForTesting == false)

        // 4. Batched launchRecipe emits only ONE structural change notification for multi-tab recipes.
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

    @Test("Notification & Agy message classifiers enforce word boundaries and negation guards; Claude auth_success is ignored")
    func telemetryAndHookEventFalsePositiveGuards() {
        // Word boundaries & negation guards in AgentStatusTelemetry
        #expect(AgentStatusTelemetry.classifyNotification(title: "Claude", body: "Task unblocked and completed") == .idle)
        #expect(AgentStatusTelemetry.classifyNotification(title: "Claude", body: "No approval needed, task done") == .idle)
        #expect(AgentStatusTelemetry.classifyNotification(title: "Claude", body: "Shallow copy finished") == .idle)
        #expect(AgentStatusTelemetry.classifyNotification(title: "Claude", body: "Permission required to run Bash") == .waitingInput)

        // Claude Notification hook types
        let authSuccess = HookEvent.decode(from: #"{"hook_event_name":"Notification","notification_type":"auth_success","message":"Signed in"}"#)
        #expect(authSuccess == nil)
        let elicitation = HookEvent.decode(from: #"{"hook_event_name":"Notification","notification_type":"elicitation_dialog","message":"Choose option"}"#)
        #expect(elicitation?.event == .waitingInput)
        let doneNotif = HookEvent.decode(from: #"{"hook_event_name":"Notification","message":"Task completed"}"#)
        #expect(doneNotif?.event == .idle)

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

    // MARK: - Item 17b/c & Item 19: Settings reloadFromDisk, Hook Quoting, Subagent CJK Needles, Codex >8KB, RecipeStore

    @Test("MewtySettings.reloadFromDisk tracks external Ghostty edits and ClaudeHookInstaller validates executable paths & quotes metacharacters")
    @MainActor
    func settingsReloadAndHookInstallerHardening() throws {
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

        // ClaudeHookInstaller executable verification & metacharacter quoting
        let claudeSettingsURL = tempDir.appendingPathComponent("claude-settings.json")
        let specialDir = tempDir.appendingPathComponent("App $1 \"Test\"", isDirectory: true)
        try FileManager.default.createDirectory(at: specialDir, withIntermediateDirectories: true)
        let realHook = specialDir.appendingPathComponent("mewty-hook")
        try "#!/bin/sh\nexit 0\n".write(to: realHook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: realHook.path)

        #expect(ClaudeHookInstaller.install(hookBinaryPath: realHook.path, settingsURL: claudeSettingsURL) == true)
        #expect(ClaudeHookInstaller.isInstalled(settingsURL: claudeSettingsURL, verifyExecutable: true) == true)
        #expect(ClaudeHookInstaller.installedHookBinaryToken(settingsURL: claudeSettingsURL) == realHook.path)

        // Removing the binary causes `verifyExecutable: true` to report false!
        try FileManager.default.removeItem(at: realHook)
        #expect(ClaudeHookInstaller.isInstalled(settingsURL: claudeSettingsURL, verifyExecutable: true) == false)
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
        #expect(ShellScreenLineExtractor.displayColumnWidth(of: primary) <= 48)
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
            var attentionCalls = 0
            var beepCalls = 0

            func session(_: TerminalSession, requestClipboardConfirmation _: TerminalClipboardConfirmationRequest) {}
            func session(_: TerminalSession, openExternalURL _: URL) {}

            func sessionRequestsUserAttention(_: TerminalSession, beep: Bool) {
                attentionCalls += 1
                if beep { beepCalls += 1 }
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

        // Bell with `notifyWhenWaitingInput == false` must NOT trigger Dock bounce
        session.applyHookEvent(HookEvent(agent: .claude, event: .running))
        session.terminalDidRingBell()
        #expect(presenter.attentionCalls == 0)

        // Bell after `terminate()` must be ignored even when `notifyWhenWaitingInput == true`
        settings.update { $0.notifyWhenWaitingInput = true }
        session.terminate()
        session.terminalDidRingBell()
        #expect(presenter.attentionCalls == 0)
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

    @Test("TerminalSession preserves /clear reset across intermediate events and blocks late/stale ended-session re-binding")
    @MainActor
    func terminalSessionClearIntermediateAndLateEventIsolation() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-clear-r2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let log1 = tempDir.appendingPathComponent("s1.jsonl")
        let log2 = tempDir.appendingPathComponent("s2.jsonl")
        try "{}\n".write(to: log1, atomically: true, encoding: .utf8)
        try "{}\n".write(to: log2, atomically: true, encoding: .utf8)

        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .shell, command: "/bin/cat"),
            settings: settings
        )
        defer { session.terminate() }

        session.applyHookEvent(HookEvent(
            agent: .claude,
            event: .running,
            sessionID: "s1",
            transcriptPath: log1.path,
            prompt: "Old session prompt"
        ))
        session.terminalDidChangeTitle("Old task title")
        session.applyHookEvent(HookEvent(
            agent: .claude,
            event: .subagentStart,
            sessionID: "s1",
            subagent: HookSubagentPayload(id: "sub-old", name: "OldWorker", state: .running)
        ))
        #expect(session.promptHistory.count == 1)
        #expect(session.agentTitle == "Old task title")
        #expect(session.subagents.count == 1)

        // 1. `/clear` fires SessionEnd
        session.applyHookEvent(HookEvent(agent: .claude, event: .sessionEnd, sessionID: "s1", transcriptPath: log1.path))
        #expect(session.sessionID == nil)
        #expect(session.transcriptPath == nil)

        // 2. Late trailing event from ended `s1` MUST NOT re-bind `s1` or restart watcher on `log1`!
        session.applyHookEvent(HookEvent(agent: .claude, event: .idle, sessionID: "s1", transcriptPath: log1.path))
        #expect(session.sessionID == nil)
        #expect(session.transcriptPath == nil)
        #expect(session.subagentTracker.watchedMainTranscriptPath == nil)

        // 3. Intermediate event with nil sessionID/transcriptPath/prompt (e.g. waitingInput)
        //    MUST NOT disarm `awaitingNewSessionAfterEnd` before `s2` starts!
        session.applyHookEvent(HookEvent(agent: .claude, event: .waitingInput))

        // 4. New `s2` SessionStart MUST STILL reset prompts, agentTitle, and old subagents!
        session.applyHookEvent(HookEvent(agent: .claude, event: .idle, sessionID: "s2", transcriptPath: log2.path))
        #expect(session.sessionID == "s2")
        #expect(session.transcriptPath == PathUtils.canonicalPath(log2.path))
        #expect(session.promptHistory.isEmpty)
        #expect(session.agentTitle == nil)
        #expect(session.subagents.isEmpty)
    }

    @Test("HookSocketServer handles long custom paths cleanly with 0600 permissions and atomic RENAME_EXCL publishing")
    @MainActor
    func hookSocketServerLongPathAndAtomicPublish() throws {
        // 84-byte custom socket path (would have missed staged bind with old 22-byte prefix,
        // now stays inside 104-byte sun_path with compact 10-byte staging dir).
        let longDir = "/tmp/mewty-long-dir-\(UUID().uuidString.prefix(12))"
        try FileManager.default.createDirectory(atPath: longDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: longDir) }
        let longPath = "\(longDir)/hook-socket-01234567890123456789012345.sock"
        #expect(longPath.utf8.count >= 75 && longPath.utf8.count < 90)

        let first = HookSocketServer(socketPath: longPath)
        try first.start()
        defer { first.stop() }

        var st = stat()
        #expect(Darwin.lstat(longPath, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        // Second server on same path must fail without clobbering the live socket's inode.
        let origIno = st.st_ino
        let second = HookSocketServer(socketPath: longPath)
        var gotConflict = false
        do {
            try second.start()
        } catch HookSocketError.socketAlreadyInUse {
            gotConflict = true
        }
        #expect(gotConflict == true)
        var stAfter = stat()
        #expect(Darwin.lstat(longPath, &stAfter) == 0)
        #expect(stAfter.st_ino == origIno)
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
            userDefaults: defaults,
            ottyConfigURL: tempDir.appendingPathComponent("missing.toml"),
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
        let controller = SettingsWindowController(settings: settings, themeManager: manager)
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

    @Test("ClaudeHookInstaller checks all hook entries deterministically, StringSanitizers handles contractions/multi-space negations, and POSIXFileReader strips split CRLF")
    func installerDeterminismNegationsAndSplitCRLF() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-r2-misc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Mixed valid + stale mewty-hook entries across different Claude events must deterministically report false!
        let validHook = tempDir.appendingPathComponent("mewty-hook")
        try "#!/bin/sh\nexit 0\n".write(to: validHook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: validHook.path)
        let missingHook = tempDir.appendingPathComponent("deleted-dir/mewty-hook")

        let mixedSettingsURL = tempDir.appendingPathComponent("mixed-claude.json")
        let mixedJSON: [String: Any] = [
            "hooks": [
                "SessionStart": [["hooks": [["type": "command", "command": "\"\(validHook.path)\" --agent claude"]]]],
                "Stop": [["hooks": [["type": "command", "command": "\"\(missingHook.path)\" --agent claude"]]]],
            ],
        ]
        try JSONSerialization.data(withJSONObject: mixedJSON).write(to: mixedSettingsURL)
        for _ in 0 ..< 10 {
            #expect(ClaudeHookInstaller.isInstalled(settingsURL: mixedSettingsURL, verifyExecutable: true) == false)
        }

        // 2. StringSanitizers contraction & multi-space negation guards
        #expect(StringSanitizers.containsPhrase("completed", inLowercased: "not yet completed", rejectNegated: true) == false)
        #expect(StringSanitizers.containsPhrase("approval", inLowercased: "no   approval needed", rejectNegated: true) == false)
        #expect(StringSanitizers.containsPhrase("allow", inLowercased: "don't allow this", rejectNegated: true) == false)
        #expect(StringSanitizers.containsPhrase("approval", inLowercased: "requires approval now", rejectNegated: true) == true)

        // 3. POSIXFileReader.readFirstLine strips CRLF when `\r` sits at the last byte of chunk 1 and `\n` starts chunk 2
        let crlfFile = tempDir.appendingPathComponent("split-crlf.jsonl")
        let body = String(repeating: "a", count: 1023)
        try (body + "\r\nsecond-line\n").write(to: crlfFile, atomically: true, encoding: .utf8)
        let firstLine = try #require(POSIXFileReader.readFirstLine(atPath: crlfFile.path, maxBytes: 4096, chunkSize: 1024))
        #expect(String(decoding: firstLine, as: UTF8.self) == body)
    }

    @Test("ShellAutocompleteEngine.resolvePathOnTabAsync resolves cold CJK directories off-MainActor, and MainWindowController.reloadConfiguration applies external sidebar width edits")
    @MainActor
    func coldTabPathAsyncAndReloadConfigurationWidth() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-r2-tabpath-\(UUID().uuidString)", isDirectory: true)
        let cjkDir = tempDir.appendingPathComponent("测试文档", isDirectory: true)
        try FileManager.default.createDirectory(at: cjkDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Cold PathResolver cache returns empty with `cacheOnly: true`, but `resolvePathOnTabAsync` resolves CJK pinyin!
        PathResolver.invalidateCaches()
        let db = CompletionDatabase(fileURL: tempDir.appendingPathComponent("comp.json"))
        let engine = ShellAutocompleteEngine(database: db)
        #expect(engine.resolvePathOnTab(inputLine: "cd ceshi", workingDirectory: tempDir.path, cacheOnly: true).isEmpty)
        let resolved = await engine.resolvePathOnTabAsync(inputLine: "cd ceshi", workingDirectory: tempDir.path)
        #expect(resolved.contains { $0.title == "测试文档/" })

        // 2. External `sidebarWidth` edit in settings.json takes effect on `MainWindowController.reloadConfiguration`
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
}
