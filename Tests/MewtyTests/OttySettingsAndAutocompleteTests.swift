import AppKit
import Foundation
import Testing
@testable import MewtyCore

@Suite("Otty Settings, Recipes & Autocomplete")
struct OttySettingsAndAutocompleteTests {
    @Test("SecretFilter blocks API keys, tokens, passwords, and URL credentials while allowing safe commands")
    func secretFilterAccuracy() {
        // Must block
        #expect(SecretFilter.containsSecret("export OPENAI_API_KEY=sk-proj-1234567890abcdef123456") == true)
        #expect(SecretFilter.containsSecret("curl -H 'Authorization: Bearer my-secret-token' https://api.example.com") == true)
        #expect(SecretFilter.containsSecret("git clone https://alice:s3cr3tpass@github.com/org/repo.git") == true)
        #expect(SecretFilter.containsSecret("gh auth login --token ghp_1234567890abcdefghijklmnopqrstuvwxyz") == true)
        #expect(SecretFilter.containsSecret("mysql --password mysecretpassword -u root") == true)
        #expect(SecretFilter.containsSecret("DB_PASSWORD=hunter2 ./migrate.sh") == true)

        // Must allow
        #expect(SecretFilter.containsSecret("git status -sb") == false)
        #expect(SecretFilter.containsSecret("swift build -c release") == false)
        #expect(SecretFilter.containsSecret("export OPENAI_API_KEY=$MY_SECRET_VAR") == false)
        #expect(SecretFilter.containsSecret("cd ~/Developer/sandbox/mewty") == false)
        #expect(SecretFilter.containsSecret("curl https://docs.otty.sh/themes") == false)
    }

    @Test("PathResolver resolves exact prefixes, Chinese Pinyin, Japanese Romaji, and typos")
    func pathResolverPhoneticAndTypo() {
        let entries: [(name: String, isDir: Bool)] = [
            ("项目", true),
            ("文档资料", true),
            ("とうきょう", true),
            ("Mewty", true),
            ("Documents", true),
            ("README.md", false),
        ]

        // 1. Pinyin initials (`xm` -> `项目/`) & full pinyin (`xiangmu` -> `项目/`)
        let xm = PathResolver.matchEntries(query: "xm", entries: entries)
        #expect(xm.first?.displayName == "项目/")
        #expect(xm.first?.matchKind == .pinyinOrRomaji)

        let xiangmu = PathResolver.matchEntries(query: "xiangmu", entries: entries)
        #expect(xiangmu.first?.displayName == "项目/")

        // 2. Japanese Romaji (`tokyo` -> `とうきょう/`)
        let tokyo = PathResolver.matchEntries(query: "tokyo", entries: entries)
        #expect(tokyo.first?.displayName == "とうきょう/")
        #expect(tokyo.first?.matchKind == .pinyinOrRomaji)

        // 3. Typo tolerance (`mewyt` -> `Mewty/`, `docuemnts` -> `Documents/`)
        let mewyt = PathResolver.matchEntries(query: "mewyt", entries: entries)
        #expect(mewyt.first?.displayName == "Mewty/")
        #expect(mewyt.first?.matchKind == .typo)

        let docs = PathResolver.matchEntries(query: "docuemnts", entries: entries)
        #expect(docs.first?.displayName == "Documents/")

        // 4. Literal prefix disabled phonetic when `allowFuzzyAndPhonetic == false`
        let strict = PathResolver.matchEntries(query: "xm", entries: entries, allowFuzzyAndPhonetic: false)
        #expect(strict.isEmpty)
    }

    @Test("CompletionDatabase learns safe commands, skips secrets, and indexes PATH + zsh history")
    @MainActor
    func completionDatabaseLearningAndUpdate() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-compdb-\(UUID().uuidString)", isDirectory: true)
        let fakeBin = tempDir.appendingPathComponent("bin", isDirectory: true)
        let fakeHome = tempDir.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeBin, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fakeCLI = fakeBin.appendingPathComponent("mewty-custom-cli")
        try "#!/bin/sh\n".write(to: fakeCLI, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCLI.path)
        let zshHistory = """
        : 1700000001:0;git status -sb
        : 1700000002:0;git status -sb
        : 1700000003:0;export API_TOKEN=sk-proj-secretvalue1234567890
        : 1700000004:0;swift test --filter Otty
        """
        try zshHistory.write(to: fakeHome.appendingPathComponent(".zsh_history"), atomically: true, encoding: .utf8)
        let zshrc = """
        alias cpro='CLAUDE_CONFIG_DIR=$HOME/.claude-pro claude'
        alias cmax='CLAUDE_CONFIG_DIR=$HOME/.claude-max claude'
        """
        try zshrc.write(to: fakeHome.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)

        let dbURL = tempDir.appendingPathComponent("completions.json")
        let db = CompletionDatabase(fileURL: dbURL)
        #expect(db.statusSummary == "No data available yet")

        // Learning respects Skip Secrets
        #expect(db.recordCommand("swift build", onDeviceLearningEnabled: true, skipSecretsEnabled: true) == true)
        #expect(db.recordCommand("export TOKEN=ghp_1234567890abcdefghij", onDeviceLearningEnabled: true, skipSecretsEnabled: true) == false)
        #expect(db.recordCommand("ls -la", onDeviceLearningEnabled: false, skipSecretsEnabled: true) == false)

        await db.updateNow(
            skipSecrets: true,
            includeHistory: true,
            pathEnv: fakeBin.path,
            homeDirectory: fakeHome
        )

        #expect(db.snapshot.pathCommands.contains("mewty-custom-cli"))
        #expect(db.snapshot.pathCommands.contains("cpro"))
        #expect(db.snapshot.pathCommands.contains("cmax"))
        #expect(db.snapshot.learnedCommands.contains { $0.command == "git status -sb" && $0.count == 2 })
        #expect(!db.snapshot.learnedCommands.contains { $0.command.contains("sk-proj-") })

        // Single-word dynamic autocomplete: only completes ONE token at a time, adapting to input!
        let engine = ShellAutocompleteEngine(database: db)

        // 1st token completes only one word (`sw` -> `ift`, NOT `ift test --filter Otty`)
        let firstWord = engine.suggest(for: "sw", workingDirectory: tempDir.path, allowPhoneticPaths: false)
        #expect(firstWord.inlineSuggestion?.inlineGhostSuffix == "ift")
        #expect(firstWord.candidates.first?.title == "swift")

        // 2nd token completes only one word (`git st` -> `atus`, NOT `atus -sb`)
        let gitResult = engine.suggest(for: "git st", workingDirectory: tempDir.path, allowPhoneticPaths: true)
        #expect(gitResult.inlineSuggestion?.inlineGhostSuffix == "atus")
        #expect(gitResult.candidates.first?.title == "status")

        // Dynamically adapts to subsequent tokens (`git status -` -> `sb`, `swift test --f` -> `ilter`)
        let gitFlag = engine.suggest(for: "git status -", workingDirectory: tempDir.path, allowPhoneticPaths: false)
        #expect(gitFlag.inlineSuggestion?.inlineGhostSuffix == "sb")

        let swiftFlag = engine.suggest(for: "swift test --f", workingDirectory: tempDir.path, allowPhoneticPaths: false)
        #expect(swiftFlag.inlineSuggestion?.inlineGhostSuffix == "ilter")

        // Multi-level built-in single-word subcommands (`docker com` -> `pose`, `docker compose u` -> `p`)
        let dockerSub = engine.suggest(for: "docker com", workingDirectory: tempDir.path, allowPhoneticPaths: false)
        #expect(dockerSub.inlineSuggestion?.inlineGhostSuffix == "pose")
        let dockerUp = engine.suggest(for: "docker compose u", workingDirectory: tempDir.path, allowPhoneticPaths: false)
        #expect(dockerUp.inlineSuggestion?.inlineGhostSuffix == "p")

        // Path command dynamically prioritizes real CWD entries one path segment at a time
        let subFolder = tempDir.appendingPathComponent("Sources/MewtyCore", isDirectory: true)
        try FileManager.default.createDirectory(at: subFolder, withIntermediateDirectories: true)
        let cdResult = engine.suggest(for: "cd Sou", workingDirectory: tempDir.path, allowPhoneticPaths: false)
        #expect(cdResult.inlineSuggestion?.inlineGhostSuffix == "rces/")
        let cdNested = engine.suggest(for: "cd Sources/Me", workingDirectory: tempDir.path, allowPhoneticPaths: false)
        #expect(cdNested.inlineSuggestion?.inlineGhostSuffix == "wtyCore/")

        // PATH binary completion
        let pathResult = engine.suggest(for: "mewty-cus", workingDirectory: tempDir.path, allowPhoneticPaths: true)
        #expect(pathResult.inlineSuggestion?.inlineGhostSuffix == "tom-cli")

        // Word-by-word acceptance chunks for Option+Right Arrow
        #expect(ShellAutocompleteEngine.nextWordChunk(of: "status --short --branch") == "status ")
        #expect(ShellAutocompleteEngine.nextWordChunk(of: "Sources/MewtyCore/UI") == "Sources/")
        #expect(ShellAutocompleteEngine.nextWordChunk(of: " --release") == " --release")

        // Shell input line extraction: default zsh, Starship, RPROMPT, redirects, trailing space via cursorColumn, and mid-line suppression
        #expect(ShellAutocompleteEngine.extractShellInputLine(fromScreenText: "user@mac ~/mewty ❯ git st") == "git st")
        #expect(ShellAutocompleteEngine.extractShellInputLine(fromScreenText: "Last login: Mon\n(base) linyi@MacBook ~ % git st") == "git st")
        #expect(ShellAutocompleteEngine.extractShellInputLine(fromScreenText: "~/mewty ❯ swift bu          14:22:05") == "swift bu")
        #expect(ShellAutocompleteEngine.extractShellInputLine(fromScreenText: "(base) linyi@MacBook ~ % echo hello > out.txt") == "echo hello > out.txt")
        // Ghostty trims trailing blank cells: cursorColumn = lineLen + 1 restores trailing space (`git `)
        #expect(ShellAutocompleteEngine.extractShellInputLine(fromScreenText: "mac ~ % git", cursorColumn: 12) == "git ")
        // Mid-line cursor (cursorColumn < lineLen) suppresses ghost text
        #expect(ShellAutocompleteEngine.extractShellInputLine(fromScreenText: "mac ~ % git status", cursorColumn: 11) == nil)
    }

    @Test("MewtySettings persists to JSON, resets cleanly, and GhosttyRuntime accepts all overrides")
    @MainActor
    func settingsPersistenceAndGhosttyValidation() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-settings-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("settings.json")
        let settings = MewtySettings(configFileURL: fileURL)

        settings.update {
            $0.acceptSuggestionKey = .tabOrRightArrow
            $0.candidatePanelTrigger = .auto
            $0.tabToResolvePaths = true
            $0.fontSize = 14
            $0.cursorStyle = .bar
            $0.windowPaddingX = 14
            $0.copyOnSelect = true
        }

        let reloaded = MewtySettings(configFileURL: fileURL)
        #expect(reloaded.values.acceptSuggestionKey == .tabOrRightArrow)
        #expect(reloaded.values.candidatePanelTrigger == .auto)
        #expect(reloaded.values.tabToResolvePaths == true)
        #expect(reloaded.values.fontSize == 14)
        #expect(reloaded.values.cursorStyle == .bar)
        #expect(reloaded.values.copyOnSelect == true)

        // Validate live Ghostty config overrides have zero diagnostics
        let runtime = GhosttyRuntime.shared
        let originalSettings = runtime.currentSettings
        defer { runtime.applySettings(originalSettings) }

        runtime.applySettings(reloaded.values)
        #expect(runtime.controller.lastConfigurationIssue == nil)

        reloaded.resetToDefaults()
        #expect(reloaded.values == MewtySettingsValues())
    }

    @Test("RecipeStore saves/reloads/deletes workspace recipes and ClaudeHookInstaller is idempotent")
    @MainActor
    func recipesAndHookInstaller() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-recipes-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = RecipeStore(directoryURL: tempDir.appendingPathComponent("recipes", isDirectory: true))
        let snapshot = TabSnapshot(
            id: UUID(),
            displayTitle: "Mewty · claude",
            workingDirectory: "/Users/dev/Mewty",
            agentKind: .claude,
            status: .running,
            subagents: [],
            isSubagentTreeExpanded: true,
            isActive: true
        )
        let saved = try #require(store.saveRecipe(name: "Mewty Dev", snapshots: [snapshot]))
        #expect(store.recipes.count == 1)
        #expect(saved.tabs.first?.resolvedAgentKind == .claude)

        let reloaded = RecipeStore(directoryURL: tempDir.appendingPathComponent("recipes", isDirectory: true))
        #expect(reloaded.recipes.count == 1)
        #expect(reloaded.recipes.first?.name == "Mewty Dev")
        reloaded.deleteRecipe(id: saved.id)
        #expect(reloaded.recipes.isEmpty)

        // ClaudeHookInstaller idempotency check
        let claudeSettingsURL = tempDir.appendingPathComponent("claude-settings.json")
        #expect(ClaudeHookInstaller.isInstalled(settingsURL: claudeSettingsURL) == false)
        #expect(ClaudeHookInstaller.install(hookBinaryPath: "/tmp/mewty-hook", settingsURL: claudeSettingsURL) == true)
        #expect(ClaudeHookInstaller.isInstalled(settingsURL: claudeSettingsURL) == true)
        #expect(ClaudeHookInstaller.install(hookBinaryPath: "/tmp/mewty-hook", settingsURL: claudeSettingsURL) == true)
        #expect(ClaudeHookInstaller.uninstall(settingsURL: claudeSettingsURL) == true)
        #expect(ClaudeHookInstaller.isInstalled(settingsURL: claudeSettingsURL) == false)
    }

    @Test("SettingsWindowController renders all 10 sections cleanly in dark and light themes")
    @MainActor
    func settingsWindowLayoutSmokeTest() async throws {
        let controller = SettingsWindowController(tabStore: nil)
        let window = try #require(controller.window)
        let contentView = try #require(window.contentView)

        let darkTheme = try #require(ThemeManager.embeddedFallbacks.first { $0.isDark })
        let lightTheme = try #require(ThemeManager.embeddedFallbacks.first { !$0.isDark })

        for theme in [darkTheme, lightTheme] {
            controller.applyTheme(theme)
            for section in SettingsSection.allCases {
                controller.selectSection(section)
                contentView.layoutSubtreeIfNeeded()
                #expect(controller.selectedSection == section)
                #expect(contentView.bounds.width >= 740)
                #expect(contentView.bounds.height >= 520)
                await Task.yield()
            }
        }
    }

    @Test("InlineSuggestionOverlayView aligns exactly to Ghostty cursor cell and text baseline")
    @MainActor
    func inlineSuggestionGhosttyAlignmentTest() async throws {
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 720, height: 420),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        let stage = TerminalStageView(frame: NSRect(x: 0, y: 0, width: 720, height: 420))
        window.contentView = stage

        let session = TerminalSession(
            profile: TabLaunchProfile(
                agentKind: .shell,
                command: "/bin/sh -c \"printf 'ABCDE\\r\\n12345'; sleep 2\"",
                workingDirectory: "/tmp"
            )
        )
        defer { session.terminate() }

        stage.sync(sessions: [session], activeID: session.id)
        stage.layoutSubtreeIfNeeded()

        // Wait up to 1.5s for PTY output to land on the Ghostty surface
        let deadline = Date().addingTimeInterval(1.5)
        var geometry = CursorCellGeometry(overlayRect: .zero, baselineFromCellBottom: nil)
        var screenText = ""
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 50_000_000)
            screenText = session.activeSurfaceForTesting?.readScreenText(fromRow: 0) ?? ""
            if screenText.contains("12345") {
                geometry = session.terminalView.cursorCellGeometry(surface: session.activeSurfaceForTesting)
                break
            }
        }

        let surf = try #require(session.activeSurfaceForTesting)
        let c0 = try #require(surf.readCells(0 ... 0, columns: 10, viewport: true))
        let c5 = try #require(surf.readCells(5 ... 5, columns: 10, viewport: true))
        let r1 = try #require(surf.readCells(10 ... 10, columns: 10, viewport: true))

        // Exact 0.0pt horizontal snap: cursor after 5-char "12345" aligns identically with col 5
        #expect(abs(geometry.overlayRect.minX - c5.firstBaseline.x) < 0.01)
        #expect(geometry.overlayRect.width > 4)
        #expect(geometry.overlayRect.height > 8)

        // Exact 0.0pt vertical baseline alignment: cell bottom + baseline matches Ghostty row baseline
        let baseline = try #require(geometry.baselineFromCellBottom)
        #expect(baseline > 0 && baseline < geometry.overlayRect.height)
        let cellHeight = r1.firstBaseline.y - c0.firstBaseline.y
        let row2BaselineFromTop = c0.firstBaseline.y + 2 * cellHeight
        let expectedBaselineFromBottom = session.terminalView.bounds.height - row2BaselineFromTop
        #expect(abs((geometry.overlayRect.minY + baseline) - expectedBaselineFromBottom) < 0.01)

        // Show overlay and confirm exact cell-locked frame
        let overlay = session.terminalView.inlineSuggestionOverlay
        overlay.show(
            suffix: "HHH",
            geometry: geometry,
            in: overlay.superview?.bounds ?? stage.bounds,
            theme: ThemeManager.shared.activeTheme,
            settings: MewtySettings.shared.values
        )
        #expect(!overlay.isHidden)
        #expect(overlay.frame.minX == geometry.overlayRect.minX)
        #expect(overlay.frame.minY == geometry.overlayRect.minY)
        #expect(overlay.frame.height == geometry.overlayRect.height)
    }
}
