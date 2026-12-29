import AppKit
import Darwin
import Foundation
import os
import Testing
@testable import MewtyCore

@Suite("Refactoring Regression Suite: Session Isolation, L1 Navigation & Hardening")
struct RefactoringRegressionTests {
    // MARK: - 1. Cross-Session Subagent Isolation

    @Test("TabStore rejects external non-Mewty process Hooks from CWD fallback and prevents cross-session bleed")
    @MainActor
    func hookRoutingRejectsExternalPIDAndCrossSessionConflict() {
        final class RoutingStubSession: TabSessionProviding {
            let id = UUID()
            var workingDirectory: String
            var resolvedWorkingDirectory: String
            var projectName = "Mewty"
            var gitBranch: String?
            var agentKind: AgentKind = .claude
            var status: AgentStatus = .idle
            var displayTitle = "Mewty · claude"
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
            var receivedEvents: [HookEvent] = []

            init(cwd: String, sessionID: String? = nil) {
                self.workingDirectory = cwd
                self.resolvedWorkingDirectory = cwd
                self.sessionID = sessionID
            }

            func applyHookEvent(_ event: HookEvent) {
                receivedEvents.append(event)
                if let sid = event.sessionID { sessionID = sid }
                if let path = event.transcriptPath { transcriptPath = path }
            }

            func markNotificationsRead() { hasUnreadNotification = false }
            func jumpToPrompt(id _: String) -> Bool { false }
            func currentProcessTree() -> [ProcessDescriptor] { [] }
            func terminate() { hasExited = true }
        }

        let repoPath = "/tmp/mewty-isolation-repo"
        let tabA = RoutingStubSession(cwd: repoPath, sessionID: "sess-A")
        let tabB = RoutingStubSession(cwd: repoPath, sessionID: "sess-B")
        var created = [tabA, tabB]
        let store = TabStore(hostProcessID: 999_999) { _ in
            created.removeFirst()
        }
        _ = store.createTab(profile: .agent(.claude, workingDirectory: repoPath))
        _ = store.createTab(profile: .agent(.claude, workingDirectory: repoPath))

        // 1. External terminal process (PID 1 / unrelated PID not descended from hostProcessID 999_999)
        //    with matching CWD MUST be dropped and NOT leak into either tab!
        store.handleHookEvent(HookEvent(
            agent: .claude,
            event: .subagentStart,
            sessionID: "external-sess",
            cwd: repoPath,
            pid: getpid(), // real live process, NOT a descendant of fake hostProcessID 999_999
            subagent: HookSubagentPayload(id: "ext-sub", name: "External", state: .running)
        ))
        #expect(tabA.receivedEvents.isEmpty)
        #expect(tabB.receivedEvents.isEmpty)

        // 2. Hook carrying sessionID "sess-A" (without tabID) routes specifically to tabA, never tabB.
        store.handleHookEvent(HookEvent(
            agent: .claude,
            event: .subagentStart,
            sessionID: "sess-A",
            cwd: repoPath,
            subagent: HookSubagentPayload(id: "sub-a1", name: "Explore", state: .running)
        ))
        #expect(tabA.receivedEvents.count == 1)
        #expect(tabB.receivedEvents.isEmpty)

        // 3. Hook carrying unknown sessionID "sess-C" (without tabID/pid) must NOT hijack tabA or tabB
        //    because both tabs are already bound to different sessionIDs!
        store.handleHookEvent(HookEvent(
            agent: .claude,
            event: .subagentStart,
            sessionID: "sess-C",
            cwd: repoPath,
            subagent: HookSubagentPayload(id: "sub-c1", name: "Other", state: .running)
        ))
        #expect(tabA.receivedEvents.count == 1)
        #expect(tabB.receivedEvents.isEmpty)
    }

    @Test("SubagentTracker clears previous session subagents when switching to a different transcript")
    @MainActor
    func subagentTrackerClearsNodesOnTranscriptSwitch() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-session-switch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logA = tempDir.appendingPathComponent("sess-A.jsonl")
        let logB = tempDir.appendingPathComponent("sess-B.jsonl")
        try (#"{"type":"assistant","timestamp":"2026-12-28T13:00:00Z","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_A","name":"Agent","input":{"subagent_type":"OldAgent","description":"From session A","run_in_background":true}}]}}"# + "\n")
            .write(to: logA, atomically: true, encoding: .utf8)
        try (#"{"type":"assistant","timestamp":"2026-12-28T13:05:00Z","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_B","name":"Agent","input":{"subagent_type":"NewAgent","description":"From session B","run_in_background":true}}]}}"# + "\n")
            .write(to: logB, atomically: true, encoding: .utf8)

        let tracker = SubagentTracker(autoCollapseDelaySeconds: 0)
        defer { tracker.stop() }

        tracker.watchMainTranscript(path: logA.path, agentKind: .claude, extractPrompts: false)
        for _ in 0 ..< 50 {
            if tracker.nodes.contains(where: { $0.id == "toolu_A" }) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(tracker.nodes.map(\.id) == ["toolu_A"])

        // Switching to session B must clear session A's subagents cleanly!
        tracker.watchMainTranscript(path: logB.path, agentKind: .claude, extractPrompts: false)
        for _ in 0 ..< 50 {
            if tracker.nodes.contains(where: { $0.id == "toolu_B" }) { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(tracker.nodes.map(\.id) == ["toolu_B"])
    }

    @Test("TranscriptDiscoveryContext enforces excludedTranscriptPaths and minimumModificationDate")
    func transcriptDiscoveryRespectsSessionIsolationConstraints() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-disc-iso-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let repoPath = "/Users/dev/MewtyIso"
        let encoded = PromptTranscriptReader.encodeClaudeProjectDir(repoPath)
        let projectDir = tempRoot
            .appendingPathComponent("projects", isDirectory: true)
            .appendingPathComponent(encoded, isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let oldLog = projectDir.appendingPathComponent("old-sess.jsonl")
        let activeTab1Log = projectDir.appendingPathComponent("tab1-sess.jsonl")
        try "{}\n".write(to: oldLog, atomically: true, encoding: .utf8)
        try "{}\n".write(to: activeTab1Log, atomically: true, encoding: .utf8)

        let oldDate = Date().addingTimeInterval(-3600)
        let recentDate = Date()
        try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldLog.path)
        try FileManager.default.setAttributes([.modificationDate: recentDate], ofItemAtPath: activeTab1Log.path)

        let adapter = ClaudeLogAdapter()
        let claimed = Set([PathUtils.canonicalPath(activeTab1Log.path)])

        // Excluding Tab 1's transcript AND requiring files modified after agent launch (60s ago)
        // must return nil rather than attaching either Tab 1's transcript or the 1-hour-old session!
        let foundForFreshTab2 = adapter.discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: repoPath,
                claudeConfigDir: tempRoot.path,
                excludedTranscriptPaths: claimed,
                minimumModificationDate: Date().addingTimeInterval(-60)
            )
        )
        #expect(foundForFreshTab2 == nil)

        // When Tab 2 creates its own fresh transcript, discovery binds ONLY Tab 2's transcript.
        let tab2Log = projectDir.appendingPathComponent("tab2-sess.jsonl")
        try "{}\n".write(to: tab2Log, atomically: true, encoding: .utf8)
        let foundNow = adapter.discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: repoPath,
                claudeConfigDir: tempRoot.path,
                excludedTranscriptPaths: claimed,
                minimumModificationDate: Date().addingTimeInterval(-60)
            )
        )
        #expect(foundNow.map { PathUtils.canonicalPath($0.path) } == PathUtils.canonicalPath(tab2Log.path))
    }

    // MARK: - 2. L1 Click Subagent Navigation

    @Test("TabStore.jumpToSubagent selects parent tab, highlights clicked subagent, and triggers session jump")
    @MainActor
    func l1SubagentClickNavigationWorks() {
        final class JumpStubSession: TabSessionProviding {
            let id = UUID()
            var workingDirectory = "/tmp/Mewty"
            var resolvedWorkingDirectory = "/tmp/Mewty"
            var projectName = "Mewty"
            var gitBranch: String?
            var agentKind: AgentKind = .claude
            var status: AgentStatus = .running
            var displayTitle = "Mewty · claude"
            var ttyName: String?
            var foregroundPID: pid_t?
            var trackedAgentPID: pid_t?
            var sessionID: String?
            var transcriptPath: String?
            var promptHistory: [PromptHistoryEntry] = []
            var latestNotification: String?
            var hasUnreadNotification = false
            var isTabSelected = false
            var subagents: [SubagentNode] = [
                SubagentNode(id: "sub-42", name: "Explore", task: "Audit GhosttyRuntime lifecycle", status: .running),
            ]
            var isSubagentTreeExpanded = true
            var hasExited = false
            var onChange: ((any TabSessionProviding) -> Void)?
            var onExited: ((any TabSessionProviding) -> Void)?
            var jumpedSubagentIDs: [String] = []

            func applyHookEvent(_: HookEvent) {}
            func markNotificationsRead() { hasUnreadNotification = false }
            func jumpToPrompt(id _: String) -> Bool { false }
            func jumpToSubagent(id: String) -> Bool {
                jumpedSubagentIDs.append(id)
                return true
            }
            func currentProcessTree() -> [ProcessDescriptor] { [] }
            func terminate() { hasExited = true }
        }

        let stubA = JumpStubSession()
        let stubB = JumpStubSession()
        var queue = [stubA, stubB]
        let store = TabStore { _ in queue.removeFirst() }
        _ = store.createTab(profile: .agent(.claude))
        _ = store.createTab(profile: .agent(.claude))
        #expect(store.activeTabID == stubB.id)

        // Clicking sub-42 under stubA switches to stubA, highlights sub-42, and invokes jumpToSubagent.
        let ok = store.jumpToSubagent(tabID: stubA.id, subagentID: "sub-42")
        #expect(ok == true)
        #expect(store.activeTabID == stubA.id)
        #expect(store.selectedSubagentID == "sub-42")
        #expect(store.snapshots.first(where: { $0.id == stubA.id })?.selectedSubagentID == "sub-42")
        #expect(stubA.jumpedSubagentIDs == ["sub-42"])

        // Verify PromptHistoryController searchQuery prioritizes task -> non-generic name -> activity -> id.
        let withTask = SubagentNode(id: "id-1", name: "Explore", task: "Audit GhosttyRuntime lifecycle", status: .running)
        #expect(PromptHistoryController.searchQuery(for: withTask) == "Audit GhosttyRuntime lifecycle")
        let nameOnly = SubagentNode(id: "id-2", name: "Reviewer", status: .running)
        #expect(PromptHistoryController.searchQuery(for: nameOnly) == "Reviewer")

        // Selecting main tab clears subagent selection highlight.
        store.selectTab(id: stubA.id)
        #expect(store.selectedSubagentID == nil)
    }

    // MARK: - 3. Autocomplete, PathResolver & SecretFilter Hardening

    @Test("CompletionDatabase.scanShellAliases preserves aliases containing 'g' or '-'")
    func aliasScannerPreservesGAndHyphens() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-alias-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let zshrc = """
        alias g='git'
        alias gs='git status'
        alias grep='grep --color=auto'
        alias rg='rg --smart-case'
        alias -g L='| less'
        alias my-tool='echo hi'
        """
        try zshrc.write(to: tempHome.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)

        let aliases = Set(CompletionDatabase.scanShellAliases(homeDirectory: tempHome))
        #expect(aliases.contains("g"))
        #expect(aliases.contains("gs"))
        #expect(aliases.contains("grep"))
        #expect(aliases.contains("rg"))
        #expect(aliases.contains("L"))
        #expect(aliases.contains("my-tool"))
        #expect(!aliases.contains("s"))
        #expect(!aliases.contains("rep"))
    }

    @Test("PathResolver escapes shell metacharacters, classifies symlink directories, and matches prefix typos")
    func pathResolverHardening() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-path-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let targetDir = tempDir.appendingPathComponent("DocumentsFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let symlinkDir = tempDir.appendingPathComponent("current-link")
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: targetDir)
        let trickyFile = tempDir.appendingPathComponent("report (1);$(id).txt")
        try "x".write(to: trickyFile, atomically: true, encoding: .utf8)

        PathResolver.invalidateCaches()

        // 1. Prefix typo on longer directory name: "dcouments" matches "DocumentsFolder/"
        let typoMatches = PathResolver.resolve(
            token: "dcouments",
            workingDirectory: tempDir.path,
            allowFuzzyAndPhonetic: true
        )
        #expect(typoMatches.contains { $0.displayName == "DocumentsFolder/" && $0.isDirectory })

        // 2. Symlink pointing to a directory is classified as directory with trailing `/`
        let linkMatches = PathResolver.resolve(
            token: "current",
            workingDirectory: tempDir.path,
            allowFuzzyAndPhonetic: false
        )
        let linkMatch = try #require(linkMatches.first { $0.displayName == "current-link/" })
        #expect(linkMatch.isDirectory == true)
        #expect(linkMatch.insertText == "current-link/")

        // 3. Shell metacharacters are properly escaped
        let escaped = PathResolver.escapeForShell("report (1);$(id).txt")
        #expect(escaped.contains("\\("))
        #expect(escaped.contains("\\;"))
        #expect(escaped.contains("\\$"))
    }

    @Test("SecretFilter blocks multi-URL/RHS/auth-flag secrets without false positives on benign commands")
    func secretFilterPrecisionAndRecall() {
        // Must block (previously missed)
        #expect(SecretFilter.containsSecret("curl https://example.com && git clone https://alice:s3cr3t@github.com/org/repo.git"))
        #expect(SecretFilter.containsSecret("curl -u admin:supersecret https://api.example.com"))
        #expect(SecretFilter.containsSecret("mysql -u root -pmypassword123"))
        #expect(SecretFilter.containsSecret("curl -H 'X-API-Key: abcdef1234567890' https://api.example.com"))
        #expect(SecretFilter.containsSecret("export MY_CUSTOM=sk-proj-1234567890abcdef1234"))
        #expect(SecretFilter.containsSecret("curl -d '{\"key\":\"sk-proj-1234567890abcdef\"}' https://api.example.com"))
        #expect(SecretFilter.containsSecret("echo '-----BEGIN EC PRIVATE KEY-----'"))

        // Must allow (previously false-positive)
        #expect(!SecretFilter.containsSecret("PWD=/tmp ls"))
        #expect(!SecretFilter.containsSecret("OLDPWD=/Users/dev echo ok"))
        #expect(!SecretFilter.containsSecret("MAX_TOKENS=4096 claude -p hi"))
        #expect(!SecretFilter.containsSecret("kubectl get pods --region asia-pacific-region"))
        #expect(!SecretFilter.containsSecret("npm_config_registry=https://registry.npmjs.org npm install"))
        #expect(!SecretFilter.containsSecret("git commit -m \"add bearer support\""))
    }

    @Test("ShellScreenLineExtractor handles emoji display width and multi-symbol prompts accurately")
    func shellScreenLineExtractorFixesEmojiAndPromptMarker() {
        // Emoji prompt should NOT cause phantom trailing space injection when cursor sits right after `git`
        let emojiScreen = "🚀 ~/mewty ❯ git"
        let exactCols = ShellScreenLineExtractor.displayColumnWidth(of: emojiScreen)
        let extracted = ShellScreenLineExtractor.extractShellInputLine(
            fromScreenText: emojiScreen,
            cursorColumn: exactCols
        )
        #expect(extracted == "git")

        // Prompt with decorative arrow before `❯` must split at `❯`, NOT `→`
        let arrowScreen = "~/proj → main ❯ git status"
        let extractedArrow = ShellScreenLineExtractor.extractShellInputLine(fromScreenText: arrowScreen)
        #expect(extractedArrow == "git status")
    }

    // MARK: - 4. Theme, Settings & ClaudeHookInstaller Hardening

    @Test("MewtyColor uses true WCAG sRGB luminance and rejects invalid hex/rgba strings")
    func themeColorAndTOMLHardening() throws {
        let midGray = try #require(MewtyColor(parsing: "#808080"))
        #expect(abs(midGray.relativeLuminance - 0.2159) < 0.005)
        #expect(MewtyColor(parsing: "#+ff") == nil)
        #expect(MewtyColor(parsing: "rgb(nan, inf, 0)") == nil)
        #expect(MewtyColor(parsing: "rgba(255,255,255,bogus)") == nil)
        let pctAlpha = try #require(MewtyColor(parsing: "rgba(255, 255, 255, 50%)"))
        #expect(abs(pctAlpha.alpha - 0.5) < 0.01)

        // TOML `[[array-of-tables]]` must NOT leak keys into the root section!
        let tomlWithArrayTable = """
        theme = "Paper"
        theme-dark = "Nord"

        [[profiles]]
        theme = "LeakedTheme"
        """
        let prefs = OttyThemeMigrator.parseConfigPreferences(tomlWithArrayTable)
        #expect(prefs.lightThemeName == "Paper")
        #expect(prefs.darkThemeName == "Nord")

        // ThemeManager must keep embedded fallbacks even when a single custom theme exists
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-custom-theme-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try """
        [meta]
        name = "Custom Night"
        mode = "dark"
        [terminal]
        foreground = "#E5E7EB"
        background = "#111827"
        """.write(to: tempDir.appendingPathComponent("custom.mewtytheme"), atomically: true, encoding: .utf8)

        let loaded = ThemeManager.loadThemes(from: [tempDir])
        let names = Set(loaded.map(\.name))
        #expect(names.contains("Custom Night"))
        #expect(names.contains("Paper"))
        #expect(names.contains("Nord"))
        #expect(names.contains("One Dark"))
    }

    @Test("MewtySettingsValues decodes partial JSON cleanly and tracks customized Ghostty keys")
    @MainActor
    func settingsPartialDecodeAndGhosttyInheritance() throws {
        let tempFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-partial-settings-\(UUID().uuidString)/settings.json")
        defer { try? FileManager.default.removeItem(at: tempFile.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: tempFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"{"fontSize": 16, "quitWhenLastWindowClosed": false}"#
            .write(to: tempFile, atomically: true, encoding: .utf8)

        let store = MewtySettings(configFileURL: tempFile)
        #expect(store.values.fontSize == 16)
        #expect(store.values.quitWhenLastWindowClosed == false)
        // Missing keys cleanly fall back to defaults instead of wiping the whole file!
        #expect(store.values.sidebarWidth == 188)

        // When respecting user Ghostty config, uncustomized keys are NOT overridden
        let uncustomized = store.values.makeGhosttyOverrides(respectingUserConfig: true).rendered
        #expect(!uncustomized.contains("window-padding-x"))

        // Once explicitly modified via `update`, only the modified key joins `customizedGhosttyKeys`
        store.update { $0.windowPaddingX = 14 }
        #expect(store.values.customizedGhosttyKeys.contains(MewtySettingsValues.GhosttyOverrideKey.windowPaddingX))
        let customized = store.values.makeGhosttyOverrides(respectingUserConfig: true).rendered
        #expect(customized.contains("window-padding-x = 14"))
    }

    @Test("ClaudeHookInstaller refuses to overwrite malformed settings.json and preserves sibling hooks")
    func claudeHookInstallerProtectsCorruptJSONAndSiblingHooks() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-corrupt-claude-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let corruptURL = tempDir.appendingPathComponent("corrupt.json")
        let brokenText = "{ \"hooks\": [ broken json "
        try brokenText.write(to: corruptURL, atomically: true, encoding: .utf8)

        let result = ClaudeHookInstaller.installDetailed(hookBinaryPath: "/usr/local/bin/mewty-hook", settingsURL: corruptURL)
        if case .success = result {
            Issue.record("Expected installDetailed to fail on malformed JSON")
        }
        // Original file must remain 100% intact!
        #expect(try String(contentsOf: corruptURL, encoding: .utf8) == brokenText)

        // Preserves sibling user hook inside the same group on uninstall
        let sharedURL = tempDir.appendingPathComponent("shared.json")
        let sharedJSON = """
        {
          "hooks": {
            "Stop": [
              {
                "hooks": [
                  { "type": "command", "command": "/usr/local/bin/user-custom-hook" },
                  { "type": "command", "command": "/Applications/Mewty.app/Contents/Helpers/mewty-hook --agent claude" }
                ]
              }
            ]
          }
        }
        """
        try sharedJSON.write(to: sharedURL, atomically: true, encoding: .utf8)
        #expect(ClaudeHookInstaller.uninstall(settingsURL: sharedURL) == true)
        let afterData = try Data(contentsOf: sharedURL)
        let afterRoot = try #require(try JSONSerialization.jsonObject(with: afterData) as? [String: Any])
        let afterHooks = try #require(afterRoot["hooks"] as? [String: Any])
        let stopGroups = try #require(afterHooks["Stop"] as? [[String: Any]])
        let remainingEntries = try #require(stopGroups.first?["hooks"] as? [[String: Any]])
        #expect(remainingEntries.count == 1)
        #expect(remainingEntries.first?["command"] as? String == "/usr/local/bin/user-custom-hook")
    }

    // MARK: - 5. Subagent Tree, Telemetry, Classifier, HookEvent & Focus Hygiene

    @Test("SubagentNode.flattenedTreeItems survives duplicate IDs and recovers 2-node parent cycles")
    func flattenedTreeItemsDuplicateAndCycleSafety() {
        let t0 = Date(timeIntervalSince1970: 100)
        let nodes = [
            SubagentNode(id: "dup", name: "First", status: .running, startedAt: t0, updatedAt: t0),
            SubagentNode(id: "dup", name: "Duplicate", status: .running, startedAt: t0 + 1, updatedAt: t0 + 1),
            SubagentNode(id: "cyc-a", parentID: "cyc-b", name: "Cycle A", status: .running, startedAt: t0 + 2, updatedAt: t0 + 2),
            SubagentNode(id: "cyc-b", parentID: "cyc-a", name: "Cycle B", status: .running, startedAt: t0 + 3, updatedAt: t0 + 3),
        ]
        let flattened = nodes.flattenedTreeItems()
        let ids = Set(flattened.map(\.node.id))
        #expect(ids == Set(["dup", "cyc-a", "cyc-b"]))
    }

    @Test("AgentStatusTelemetry and AgentClassifier eliminate key false positives")
    func telemetryAndClassifierFalsePositiveFixes() {
        // "2. Node..." must NOT match `.contains("no")` as a waiting-for-input prompt!
        let nodeListScreen = """
        Summary of changes:
        1. Allow configuring custom themes
        2. Node runtime detection improved
        """
        #expect(AgentStatusTelemetry.classifyScreenTail(nodeListScreen, agentKind: .claude) != .waitingInput)

        // Prose title "Working on auth refactor" must NOT trigger active spinner
        let titleSignal = AgentStatusTelemetry.classifyTitle("Working on auth refactor", previouslyHadSpinner: false)
        #expect(titleSignal.hasActiveSpinner == false)

        // Completion notification mentioning "error" and "prompt" resolves to `.idle`
        #expect(AgentStatusTelemetry.classifyNotification(title: "Done", body: "Task complete: fixed error in prompt") == .idle)

        // `python3 pi.py` must NOT be misclassified as `.pi` agent; `sh -c "env -u FOO claude"` MUST match `.claude`
        let piScript = ProcessDescriptor(pid: 10, ppid: 1, executablePath: "/usr/bin/python3", processName: "python3", arguments: ["python3", "pi.py"])
        #expect(AgentClassifier.classify(process: piScript) == nil)

        let envInShell = ProcessDescriptor(pid: 11, ppid: 1, executablePath: "/bin/sh", processName: "sh", arguments: ["sh", "-c", "env -u FOO claude"])
        #expect(AgentClassifier.classify(process: envInShell) == .claude)

        // JSON Bool in `pid` field must NOT decode as pid 1
        let boolPIDEvent = HookEvent.decode(from: #"{"event":"running","pid":true}"#)
        #expect(boolPIDEvent?.pid == nil)
    }

    @Test("LogTailWatcher detects delayed file creation without polling timers")
    func logTailWatcherHandlesDelayedCreation() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-delayed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let targetURL = tempDir.appendingPathComponent("later.jsonl")
        let collected = OSAllocatedUnfairLock<[String]>(initialState: [])
        let watcher = LogTailWatcher(path: targetURL.path) { batch in
            collected.withLock { $0.append(contentsOf: batch.lines) }
        }
        watcher.start()
        defer { watcher.stop() }

        // Create file AFTER start() — parent kqueue monitor should attach automatically!
        try await Task.sleep(nanoseconds: 40_000_000)
        try "{\"hello\":\"delayed\"}\n".write(to: targetURL, atomically: true, encoding: .utf8)

        for _ in 0 ..< 80 {
            if collected.withLock({ $0.count }) >= 1 { break }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        let captured = collected.withLock { $0 }
        #expect(captured == ["{\"hello\":\"delayed\"}"])
    }

    @Test("QuickSwitcherPanel.dismiss(restoreParentFocus: false) does not fire onDismiss focus steal")
    @MainActor
    func quickSwitcherDismissRespectsRestoreParentFocusFlag() {
        let panel = QuickSwitcherPanel(theme: ThemeManager.fallbackOneDark)
        let host = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        host.isReleasedWhenClosed = false
        defer { host.close() }

        var restoreCalls = 0
        panel.onDismiss = { restoreCalls += 1 }
        panel.present(snapshots: [], theme: ThemeManager.fallbackOneDark, in: host)
        #expect(panel.isVisible == true)

        // Simulating resignation to Settings/another app must NOT invoke terminal focus restore.
        panel.dismiss(restoreParentFocus: false)
        #expect(panel.isVisible == false)
        #expect(restoreCalls == 0)

        // Explicit Esc/close dismiss SHOULD restore focus.
        panel.present(snapshots: [], theme: ThemeManager.fallbackOneDark, in: host)
        panel.dismiss(restoreParentFocus: true)
        #expect(restoreCalls == 1)
    }

    @Test("DetailsPanelView omits theme section and top hairline, and Prompts rows align full-width without overlapping")
    @MainActor
    func detailsPromptsLayoutAndCleanChrome() throws {
        // Verify ANSI escape sequences & stray control bytes are stripped cleanly from prompt previews.
        let ansiPrompt = PromptHistoryEntry(
            id: "ansi",
            text: "\u{1B}[32mhello\u{1B}[0m \u{1B}]0;title\u{07}world\u{08}!",
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            source: .terminalInput,
            agentKind: .claude
        )
        #expect(ansiPrompt.preview == "hello world!")

        let host = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 220, height: 520),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        host.isReleasedWhenClosed = false
        defer { host.close() }

        let details = DetailsPanelView(theme: ThemeManager.fallbackOneDark)
        details.frame = NSRect(x: 0, y: 0, width: 220, height: 520)
        host.contentView = details
        details.setPanelVisible(true)

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let prompts = [
            PromptHistoryEntry(id: "p1", text: "逐项检查一下目前的所有实现，是否还有不够优雅的地方", timestamp: t0, source: .transcript, agentKind: .agy),
            PromptHistoryEntry(id: "p2", text: "test", timestamp: t0 + 60, source: .transcript, agentKind: .agy),
            PromptHistoryEntry(id: "p3", text: "另外还有个bug，现在的subagent会显示所有会话的subagent，和我们只显示对应subagent的初衷违背", timestamp: t0 + 120, source: .transcript, agentKind: .agy),
            PromptHistoryEntry(id: "p4", text: "按照L1就行", timestamp: t0 + 180, source: .transcript, agentKind: .agy),
        ]
        let snap = TabSnapshot(
            id: UUID(),
            displayTitle: "mewty · agy",
            projectName: "mewty",
            workingDirectory: "/Users/linyi/Developer/sandbox/mewty",
            gitBranch: "main",
            agentKind: .agy,
            status: .running,
            promptHistory: prompts,
            subagents: [
                SubagentNode(id: "sub-1", name: "Explore", task: "Inspect UI layout", status: .running),
            ],
            isSubagentTreeExpanded: true,
            isActive: true
        )

        details.update(snapshot: snap)
        host.layoutIfNeeded()
        details.layoutSubtreeIfNeeded()

        // 1. Info tab must NOT contain a "THEME" section label or a 1pt header divider line.
        func collectLabels(_ view: NSView) -> [String] {
            var res: [String] = []
            if let tf = view as? NSTextField { res.append(tf.stringValue) }
            for child in view.subviews { res.append(contentsOf: collectLabels(child)) }
            return res
        }
        let infoLabels = collectLabels(details)
        #expect(!infoLabels.contains("THEME"))
        #expect(!details.subviews.contains { $0.frame.height == 1 && $0.frame.width > 100 })

        // 2. Switch to Prompts tab and verify every prompt row spans full stack width without overlapping labels.
        details.selectTab(.prompts)
        host.layoutIfNeeded()
        details.layoutSubtreeIfNeeded()
        host.layoutIfNeeded()
        details.layoutSubtreeIfNeeded()

        func findPromptRows(_ view: NSView) -> [NSView] {
            var rows: [NSView] = []
            if String(describing: type(of: view)).contains("PromptHistoryRowView") && !view.isHidden {
                rows.append(view)
            }
            for child in view.subviews { rows.append(contentsOf: findPromptRows(child)) }
            return rows
        }
        let rows = findPromptRows(details)
        #expect(rows.count == 4)
        for row in rows {
            #expect(row.frame.minX == 0)
            #expect(row.frame.width >= 200)
            #expect(row.frame.height >= 40)
            let textFields = row.subviews.compactMap { $0 as? NSTextField }
            #expect(textFields.count == 3)
            // indexLabel (#1) and timeLabel (HH:mm) must never intersect!
            #expect(!textFields[0].frame.intersects(textFields[1].frame))
            #expect(!textFields[0].frame.intersects(textFields[2].frame))
        }
        // Adjacent rows must not overlap vertically.
        let sortedByY = rows.sorted { $0.frame.minY < $1.frame.minY }
        for idx in 1 ..< sortedByY.count {
            #expect(sortedByY[idx].frame.minY >= sortedByY[idx - 1].frame.maxY)
        }

        // Verify StageHeaderView also has zero 1pt bottom divider hairline.
        let stage = TerminalStageView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        stage.layoutSubtreeIfNeeded()
        #expect(!stage.headerView.subviews.contains { $0.frame.height == 1 && $0.frame.width > 100 })
    }

    @Test("AgyLogAdapter rejects older externally-active transcripts via APFS creationDate even when mtime is now")
    func agyDiscoveryRejectsOlderExternallyActiveSession() throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-agy-birth-\(UUID().uuidString)", isDirectory: true)
        let externalLogsDir = tempHome
            .appendingPathComponent(".gemini/antigravity-cli/brain/ext-conv-1/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: externalLogsDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let workspace = "/Users/dev/MewtySharedWorkspace"
        let externalTranscript = externalLogsDir.appendingPathComponent("transcript.jsonl")
        try (#"{"type":"USER_INPUT","content":"<USER_REQUEST>Work on "# + workspace + #"</USER_REQUEST>"}"# + "\n")
            .write(to: externalTranscript, atomically: true, encoding: .utf8)

        // Simulate an external session created 1 hour ago whose mtime is right now (actively streaming).
        let oneHourAgo = Date().addingTimeInterval(-3600)
        try FileManager.default.setAttributes(
            [.creationDate: oneHourAgo, .modificationDate: Date()],
            ofItemAtPath: externalTranscript.path
        )

        let adapter = AgyLogAdapter()
        let freshAgentCutoff = Date().addingTimeInterval(-3)
        let discovered = adapter.discoverLatestTranscript(
            context: TranscriptDiscoveryContext(
                workingDirectory: workspace,
                homeDirectory: tempHome,
                minimumModificationDate: freshAgentCutoff,
                minimumCreationDate: freshAgentCutoff
            )
        )
        #expect(discovered == nil)
    }

    // MARK: - 6. Status Semaphore (Yellow Breathing / Green Done / Red Intervention) & Agents Settings Redesign

    @Test("Status dots use yellow slow breathing for running, green for completed, and red for intervention")
    @MainActor
    func statusSemaphoreColorsAndBreathingAnimation() {
        let theme = ThemeManager.fallbackOneDark

        // 1. Theme semantic mapping
        #expect(theme.statusRunning == theme.warning)
        #expect(theme.statusIdle == theme.success)
        #expect(theme.statusWaiting == theme.danger)

        #expect(theme.dotColor(for: .running).hexRGB == theme.warning.hexRGB)
        #expect(theme.dotColor(for: .idle).hexRGB == theme.success.hexRGB)
        #expect(theme.dotColor(for: .waitingInput).hexRGB == theme.danger.hexRGB)

        // Plain idle shell stays quiet neutral gray while completed coding agents render green.
        #expect(theme.dotColor(for: .idle, agentKind: .shell).hexRGB == theme.tertiary.hexRGB)
        #expect(theme.dotColor(for: .idle, agentKind: .claude).hexRGB == theme.success.hexRGB)

        // Subagent dot colors: working = yellow, completed = green, waiting/error = red.
        let runningSub = SubagentNode(id: "s1", name: "Explore", status: .running, isFinished: false)
        let doneSub = SubagentNode(id: "s2", name: "Explore", status: .idle, isFinished: true)
        let waitingSub = SubagentNode(id: "s3", name: "Explore", status: .waitingInput, isFinished: false)
        let errorSub = SubagentNode(id: "s4", name: "Explore", status: .idle, isFinished: true, isError: true)
        #expect(theme.subagentDotColor(for: runningSub).hexRGB == theme.warning.hexRGB)
        #expect(theme.subagentDotColor(for: doneSub).hexRGB == theme.success.hexRGB)
        #expect(theme.subagentDotColor(for: waitingSub).hexRGB == theme.danger.hexRGB)
        #expect(theme.subagentDotColor(for: errorSub).hexRGB == theme.danger.hexRGB)

        // 2. StatusDotView slow breathing lifecycle
        let dot = StatusDotView(diameter: 6)
        dot.configure(status: .running, theme: theme, indicatorStyle: .glowDot, agentKind: .claude)
        #expect(dot.isBreathing == true)
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let anim = dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey)
            #expect(anim != nil)
            #expect(anim?.duration == StatusDotView.breathingHalfCycleDuration)
            #expect(anim?.autoreverses == true)
        }

        // Transitioning to completed (.idle) stops breathing and removes animation cleanly.
        dot.configure(status: .idle, theme: theme, indicatorStyle: .glowDot, agentKind: .claude)
        #expect(dot.isBreathing == false)
        #expect(dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey) == nil)

        // Transitioning to intervention (.waitingInput) stays crisp static red (non-breathing).
        dot.configure(status: .waitingInput, theme: theme, indicatorStyle: .glowDot, agentKind: .claude)
        #expect(dot.isBreathing == false)
        #expect(dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey) == nil)

        // Subagent active running breathes; finished subagent stops breathing.
        dot.configure(subagent: runningSub, theme: theme, indicatorStyle: .glowDot)
        #expect(dot.isBreathing == true)
        dot.configure(subagent: doneSub, theme: theme, indicatorStyle: .glowDot)
        #expect(dot.isBreathing == false)
        #expect(dot.layer?.animation(forKey: StatusDotView.breathingAnimationKey) == nil)
    }

    @Test("Agents Settings page unifies all 4 coding agents without duplicate metric cards, and General omits duplicate editor setting")
    @MainActor
    func agentsSettingsRedesignAndDeduplication() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-agents-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeBin = tempDir.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        let fakeCodex = fakeBin.appendingPathComponent("codex")
        try "#!/bin/sh\nexit 0\n".write(to: fakeCodex, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCodex.path)

        let located = HookBinaryLocator.locateCLI(
            named: "codex",
            environment: ["PATH": fakeBin.path],
            homeDirectory: tempDir
        )
        #expect(located == fakeCodex.path)

        var vals = MewtySettingsValues()
        vals.claudeConfigDir = tempDir.appendingPathComponent("custom-claude").path
        vals.codexHomeDir = tempDir.appendingPathComponent("custom-codex").path
        let snapshots = AgentIntegrationDescriptor.inspectAll(
            settings: vals,
            homeDirectory: tempDir,
            hookBinaryPath: "/usr/local/bin/mewty-hook",
            cliLocator: { $0 == "codex" ? fakeCodex.path : nil }
        )
        #expect(snapshots.map(\.agentKind) == [.claude, .codex, .pi, .agy])
        let codexSnap = try #require(snapshots.first(where: { $0.agentKind == .codex }))
        let claudeSnap = try #require(snapshots.first(where: { $0.agentKind == .claude }))
        let piSnap = try #require(snapshots.first(where: { $0.agentKind == .pi }))
        #expect(codexSnap.isCLIInstalled == true)
        #expect(codexSnap.integrationStatus == .ready)
        #expect(codexSnap.statusBadgeText == "Ready")
        #expect(claudeSnap.integrationStatus == .cliMissing)
        #expect(claudeSnap.statusBadgeText == "CLI Missing")
        #expect(piSnap.integrationStatus == .cliMissing)
        #expect(piSnap.statusBadgeText == "CLI Missing")
        #expect(claudeSnap.configDirectoryPath == PathUtils.normalize(vals.claudeConfigDir))

        // Verify clean semantic statuses across transcript toggle, helper presence, and Claude hooks.
        var pausedVals = vals
        pausedVals.autoDiscoverTranscriptPrompts = false
        let pausedSnapshots = AgentIntegrationDescriptor.inspectAll(
            settings: pausedVals,
            homeDirectory: tempDir,
            hookBinaryPath: "/usr/local/bin/mewty-hook",
            cliLocator: { $0 == "codex" ? fakeCodex.path : nil }
        )
        #expect(pausedSnapshots.first(where: { $0.agentKind == .codex })?.integrationStatus == .basic)
        #expect(pausedSnapshots.first(where: { $0.agentKind == .codex })?.statusBadgeText == "Basic")
        // Missing CLI must still report CLI Missing even when transcripts are paused.
        #expect(pausedSnapshots.first(where: { $0.agentKind == .pi })?.integrationStatus == .cliMissing)

        let fakeClaude = fakeBin.appendingPathComponent("claude")
        try "#!/bin/sh\nexit 0\n".write(to: fakeClaude, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeClaude.path)

        let missingHelperSnapshots = AgentIntegrationDescriptor.inspectAll(
            settings: vals,
            homeDirectory: tempDir,
            hookBinaryPath: nil,
            cliLocator: { $0 == "claude" ? fakeClaude.path : nil }
        )
        #expect(missingHelperSnapshots.first(where: { $0.agentKind == .claude })?.integrationStatus == .helperMissing)
        #expect(missingHelperSnapshots.first(where: { $0.agentKind == .claude })?.statusBadgeText == "Helper Missing")

        let fakeHookBin = fakeBin.appendingPathComponent("mewty-hook")
        try "#!/bin/sh\nexit 0\n".write(to: fakeHookBin, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeHookBin.path)
        let claudeSettingsURL = ClaudeHookInstaller.settingsURL(claudeConfigDir: vals.claudeConfigDir)
        #expect(ClaudeHookInstaller.install(hookBinaryPath: fakeHookBin.path, settingsURL: claudeSettingsURL) == true)

        let hookedSnapshots = AgentIntegrationDescriptor.inspectAll(
            settings: vals,
            homeDirectory: tempDir,
            hookBinaryPath: fakeHookBin.path,
            cliLocator: { $0 == "claude" ? fakeClaude.path : nil }
        )
        #expect(hookedSnapshots.first(where: { $0.agentKind == .claude })?.integrationStatus == .hooksActive)
        #expect(hookedSnapshots.first(where: { $0.agentKind == .claude })?.statusBadgeText == "Hooks Active")

        let hookedPausedSnapshots = AgentIntegrationDescriptor.inspectAll(
            settings: pausedVals,
            homeDirectory: tempDir,
            hookBinaryPath: fakeHookBin.path,
            cliLocator: { $0 == "claude" ? fakeClaude.path : nil }
        )
        #expect(hookedPausedSnapshots.first(where: { $0.agentKind == .claude })?.integrationStatus == .hooksOnly)
        #expect(hookedPausedSnapshots.first(where: { $0.agentKind == .claude })?.statusBadgeText == "Hooks Only")

        let settingsFile = tempDir.appendingPathComponent("settings.json")
        let settingsStore = MewtySettings(configFileURL: settingsFile)
        let controller = SettingsWindowController(tabStore: nil, settings: settingsStore)

        func collectLabels(_ view: NSView) -> [String] {
            var res: [String] = []
            if let tf = view as? NSTextField { res.append(tf.stringValue) }
            for child in view.subviews { res.append(contentsOf: collectLabels(child)) }
            return res
        }

        // Agents page: 4-tier functional hierarchy (Workflow, Notifications, Session Tracking, Agent Integrations)
        // with per-agent expandable accordion rows and no raw env-var titles or duplicate metric card.
        controller.selectSection(.agents)
        let agentsLabels = collectLabels(try #require(controller.window?.contentView))
        #expect(agentsLabels.contains("Workflow"))
        #expect(agentsLabels.contains("Launch"))
        #expect(agentsLabels.contains("Power"))
        #expect(agentsLabels.contains("Notifications"))
        #expect(agentsLabels.contains("Triggers"))
        #expect(agentsLabels.contains("Delivery"))
        #expect(agentsLabels.contains("Notify When Intervention Needed"))
        #expect(agentsLabels.contains("Notify When Task Completes"))
        #expect(agentsLabels.contains("Play Sound"))
        #expect(agentsLabels.contains("Show Dock Badge"))
        #expect(agentsLabels.contains("macOS Banners"))
        #expect(agentsLabels.contains("Session Tracking"))
        #expect(agentsLabels.contains("Track Session Transcripts"))
        #expect(agentsLabels.contains("Agent Integrations"))
        #expect(agentsLabels.contains("Claude Code"))
        #expect(agentsLabels.contains("Codex"))
        #expect(agentsLabels.contains("Pi"))
        #expect(agentsLabels.contains("Agy"))
        #expect(agentsLabels.contains("Config Directory"))
        #expect(agentsLabels.contains("Home Directory"))
        #expect(!agentsLabels.contains("CLAUDE_CONFIG_DIR"))
        #expect(!agentsLabels.contains("CODEX_HOME"))
        #expect(!agentsLabels.contains("Local Event Socket"))

        // Default expansion: Claude Code starts expanded while Codex/Pi/Agy start collapsed.
        let binder = try #require(controller.agentsSectionBinder)
        #expect(binder.agentRows[.claude]?.expandableRow?.isExpanded == true)
        #expect(binder.agentRows[.codex]?.expandableRow?.isExpanded == false)
        #expect(binder.agentRows[.pi]?.expandableRow?.isExpanded == false)
        #expect(binder.agentRows[.agy]?.expandableRow?.isExpanded == false)

        // Live sidebar search for a collapsed drawer item auto-expands Codex, then restores on clear.
        controller.applySidebarSearch("codex_home")
        #expect(binder.agentRows[.codex]?.expandableRow?.isExpanded == true)
        controller.applySidebarSearch("")
        #expect(binder.agentRows[.codex]?.expandableRow?.isExpanded == false)

        // Manual expand toggle persists across section navigation.
        binder.agentRows[.agy]?.expandableRow?.toggleExpanded()
        #expect(binder.agentRows[.agy]?.expandableRow?.isExpanded == true)
        controller.selectSection(.general)
        controller.selectSection(.agents)
        #expect(controller.agentsSectionBinder?.agentRows[.agy]?.expandableRow?.isExpanded == true)

        // General page: no longer duplicates "Open With App" (owned by Editor -> Preferred Editor).
        controller.selectSection(.general)
        let generalLabels = collectLabels(try #require(controller.window?.contentView))
        #expect(!generalLabels.contains("Open With App"))

        // Starter recipe helper creates a canonical 2-tab Agent + Shell workspace.
        let starter = MewtyRecipe.agentShellStarter(agent: .codex, workingDirectory: "/tmp/proj")
        #expect(starter.tabs.count == 2)
        #expect(starter.tabs[0].resolvedAgentKind == .codex)
        #expect(starter.tabs[1].resolvedAgentKind == .shell)
    }

    @Test("Clicking a CapsuleButton resigns active TextInputView focus so pending edits commit before action runs")
    @MainActor
    func hoverTrackingButtonCommitsActiveTextInputBeforeAction() throws {
        let palette = SurfacePalette(theme: ThemeManager.fallbackOneDark)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 180),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 180))
        window.contentView = content

        var committedValue = "initial"
        let input = TextInputView(value: "initial", placeholder: "path", palette: palette) { value in
            committedValue = value
        }
        input.frame = NSRect(x: 20, y: 80, width: 180, height: 30)
        content.addSubview(input)

        var valueObservedInClick: String?
        let button = CapsuleButton(title: "Apply", palette: palette, style: .accent)
        button.frame = NSRect(x: 220, y: 80, width: 100, height: 30)
        button.onClick = {
            valueObservedInClick = committedValue
        }
        content.addSubview(button)

        // Focus the inner NSTextField and simulate typing a new value without pressing Return.
        let textField = try #require(input.subviews.compactMap { $0 as? NSTextField }.first)
        window.makeFirstResponder(textField)
        if let editor = window.firstResponder as? NSTextView {
            editor.string = "/custom/claude"
        } else {
            textField.stringValue = "/custom/claude"
        }

        // Click the CapsuleButton directly; mouseDown must resign the field editor first!
        let clickPoint = button.convert(NSPoint(x: 50, y: 15), to: nil)
        let downEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: clickPoint,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        let upEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: clickPoint,
            modifierFlags: [],
            timestamp: 0.05,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 2,
            clickCount: 1,
            pressure: 0
        ))

        button.mouseDown(with: downEvent)
        button.mouseUp(with: upEvent)

        #expect(committedValue == "/custom/claude")
        #expect(valueObservedInClick == "/custom/claude")
    }

    @Test("Settings Agents edits update in place without detaching buttons, TextInputView dirty-checks & reverts on Esc, and windowWillClose commits")
    @MainActor
    func settingsInteractionHardeningEndToEnd() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-settings-ux-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let customClaudeDir = tempDir.appendingPathComponent("claude-custom", isDirectory: true)
        try FileManager.default.createDirectory(at: customClaudeDir, withIntermediateDirectories: true)

        let settingsFile = tempDir.appendingPathComponent("settings.json")
        let settingsStore = MewtySettings(configFileURL: settingsFile)
        let controller = SettingsWindowController(tabStore: nil, settings: settingsStore)
        controller.selectSection(.agents)
        let win = try #require(controller.window)
        let contentView = try #require(win.contentView)
        win.layoutIfNeeded()

        // 1. Clicking the already-selected sidebar section preserves mounted views (no teardown/scroll loss).
        let firstBinder = try #require(controller.agentsSectionBinder)
        controller.selectSection(.agents)
        #expect(controller.agentsSectionBinder === firstBinder)

        // 2. Editing Claude Config Directory updates the Claude row IN PLACE without detaching the Install Hooks button!
        func findViews<T: NSView>(of type: T.Type, in root: NSView) -> [T] {
            var out: [T] = []
            if let match = root as? T { out.append(match) }
            for child in root.subviews { out.append(contentsOf: findViews(of: type, in: child)) }
            return out
        }

        let inputs = findViews(of: TextInputView.self, in: contentView)
        let claudeInput = try #require(inputs.first { $0.textField.accessibilityLabel() == "Claude Config Directory" })
        let hookButton = try #require(firstBinder.agentRows[.claude]?.hookButton)

        // Focus Claude Config Directory and edit WITHOUT pressing Return.
        win.makeFirstResponder(claudeInput.textField)
        if let editor = win.firstResponder as? NSTextView {
            editor.string = customClaudeDir.path
        } else {
            claudeInput.textField.stringValue = customClaudeDir.path
        }

        // Pressing mouseDown on Install Hooks must commit Claude Config Directory IN PLACE
        // while keeping `hookButton` attached to the window AND keeping Claude expanded!
        let buttonPoint = hookButton.convert(NSPoint(x: 10, y: 10), to: nil)
        let downEvent = try #require(NSEvent.mouseEvent(
            with: .leftMouseDown,
            location: buttonPoint,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: win.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: 1
        ))
        hookButton.mouseDown(with: downEvent)

        #expect(settingsStore.values.claudeConfigDir == customClaudeDir.path)
        #expect(hookButton.superview != nil)
        #expect(hookButton.window === win)
        #expect(controller.agentsSectionBinder === firstBinder)
        #expect(firstBinder.agentRows[.claude]?.expandableRow?.isExpanded == true)

        // 3. TextInputView dirty-check + Escape revert + windowWillClose commit
        var commitCount = 0
        let standaloneWin = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 100),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        standaloneWin.isReleasedWhenClosed = false
        defer { standaloneWin.close() }

        let input = TextInputView(value: "initial", placeholder: "p", palette: SurfacePalette(theme: ThemeManager.fallbackOneDark)) { _ in
            commitCount += 1
        }
        input.frame = NSRect(x: 10, y: 30, width: 200, height: 30)
        standaloneWin.contentView?.addSubview(input)

        // Focus & blur with unchanged value -> 0 commits
        standaloneWin.makeFirstResponder(input.textField)
        standaloneWin.makeFirstResponder(nil)
        #expect(commitCount == 0)

        // Edit & press Escape (`cancelOperation:`) -> reverts to "initial", 0 commits
        standaloneWin.makeFirstResponder(input.textField)
        if let editor = standaloneWin.firstResponder as? NSTextView {
            editor.string = "discard-me"
            _ = input.control(input.textField, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        }
        #expect(input.stringValue == "initial")
        #expect(commitCount == 0)

        // Expand Codex drawer, edit Codex Home Directory, and simulate closing Settings window -> windowWillClose commits it!
        let codexExpandable = try #require(firstBinder.agentRows[.codex]?.expandableRow)
        codexExpandable.setExpanded(true, notify: true)
        win.layoutIfNeeded()
        let codexInput = try #require(inputs.first { $0.textField.accessibilityLabel() == "Codex Home Directory" })
        let customCodexPath = tempDir.appendingPathComponent("codex-custom").path
        win.makeFirstResponder(codexInput.textField)
        if let editor = win.firstResponder as? NSTextView {
            editor.string = customCodexPath
        } else {
            codexInput.textField.stringValue = customCodexPath
        }
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: win))
        #expect(settingsStore.values.codexHomeDir == customCodexPath)

        // 4. SegmentedPillControl skips redundant notifications when re-selecting the active index
        var segmentCallbacks = 0
        let seg = SegmentedPillControl(
            titles: ["One", "Two"],
            selectedIndex: 0,
            palette: SurfacePalette(theme: ThemeManager.fallbackOneDark)
        ) { _ in
            segmentCallbacks += 1
        }
        seg.select(index: 0, notify: true)
        #expect(segmentCallbacks == 0)
        seg.select(index: 1, notify: true)
        #expect(segmentCallbacks == 1)
    }
}
