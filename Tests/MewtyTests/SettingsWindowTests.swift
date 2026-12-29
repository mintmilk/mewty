import AppKit
import Testing
@testable import MewtyCore

@Suite("Settings Window")
@MainActor
final class SettingsWindowTests {
    private let directory: URL
    private let defaultsName = "dev.mewty.tests.\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let settings: MewtySettings
    private let themes: ThemeManager

    init() throws {
        directory = try makeTemporaryDirectory()
        defaults = try #require(UserDefaults(suiteName: defaultsName))
        settings = MewtySettings(configFileURL: directory.appendingPathComponent("settings.json"))
        themes = ThemeManager(
            themeDirectories: [directory],
            settings: settings,
            observeSystemAppearance: false,
            systemIsDarkProvider: { true }
        )
    }

    deinit {
        UserDefaults.standard.removePersistentDomain(forName: defaultsName)
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeController() -> SettingsWindowController {
        SettingsWindowController(settings: settings, themeManager: themes, userDefaults: defaults)
    }

    @Test("A recipe added on disk is listed once")
    func recipeAddedOnDisk() throws {
        let recipesDir = directory.appendingPathComponent("recipes", isDirectory: true)
        try FileManager.default.createDirectory(at: recipesDir, withIntermediateDirectories: true)
        let controller = SettingsWindowController(
            settings: settings,
            themeManager: themes,
            recipeStore: RecipeStore(directoryURL: recipesDir),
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

        let labels = labels(in: try #require(controller.window?.contentView))
        #expect(labels.filter { $0 == "Workspace Snapshots" }.count == 1)
        #expect(labels.filter { $0 == "External Flow" }.count == 1)
    }

    @Test("Choosing a theme leaves the page as it is")
    func themeChoiceKeepsPage() throws {
        let controller = makeController()
        controller.window?.orderBack(nil)
        defer { controller.close() }
        controller.selectSection(.appearance)
        let previewBefore = try #require(controller.typographyPreviewView)
        let gridBefore = try #require(controller.themeSwatchGrid)

        #expect(themes.selectTheme(named: "One Dark", respectAutoSlots: true) == true)
        #expect(controller.typographyPreviewView === previewBefore)
        #expect(controller.themeSwatchGrid === gridBefore)
    }

    @Test("Reloading the themes adds a swatch for a new one")
    func swatchesFollowThemes() throws {
        let controller = makeController()
        controller.window?.orderBack(nil)
        defer { controller.close() }
        controller.selectSection(.appearance)
        let grid = try #require(controller.themeSwatchGrid)
        #expect(!labels(in: grid).contains("Midnight Mint"))

        let newThemeTOML = """
        [meta]
        name = "Midnight Mint"
        mode = "dark"
        [terminal]
        foreground = "#E6F4EE"
        background = "#0F1D18"
        palette = ["#0F1D18","#E06C75","#98C379","#E5C07B","#61AFEF","#C678DD","#56B6C2","#D8E6DF","#4A635A","#E06C75","#98C379","#E5C07B","#61AFEF","#C678DD","#56B6C2","#FFFFFF"]
        """
        try newThemeTOML.write(to: directory.appendingPathComponent("midnight-mint.mewtytheme"), atomically: true, encoding: .utf8)
        themes.reloadThemes()
        #expect(labels(in: grid).contains("Midnight Mint"))
    }

    @Test("The menu commands for closing also work here")
    func closeCommands() {
        let controller = makeController()
        defer { controller.close() }
        #expect(controller.responds(to: #selector(MainWindowController.closeActiveTab(_:))))
        #expect(controller.responds(to: #selector(MainWindowController.closeCurrentWindow(_:))))
    }

    @Test("The Agents page covers every agent and offers no hooks")
    func agentsPage() throws {
        let controller = makeController()
        defer { controller.close() }
        controller.selectSection(.agents)
        let labels = labels(in: try #require(controller.window?.contentView))
        #expect(labels.contains("Workflow"))
        #expect(labels.contains("Launch"))
        #expect(labels.contains("Power"))
        #expect(labels.contains("Notifications"))
        #expect(labels.contains("Triggers"))
        #expect(labels.contains("Delivery"))
        #expect(labels.contains("Notify When Intervention Needed"))
        #expect(labels.contains("Notify When Task Completes"))
        #expect(labels.contains("Play Sound"))
        #expect(labels.contains("Show Dock Badge"))
        #expect(labels.contains("macOS Banners"))
        #expect(labels.contains("Session Tracking"))
        #expect(labels.contains("Track Session Transcripts"))
        #expect(labels.contains("Agent Integrations"))
        #expect(labels.contains("Claude Code"))
        #expect(labels.contains("Pi"))
        #expect(labels.contains("Agy"))
        #expect(labels.contains("Config Directory"))
        #expect(!labels.contains("Install Hooks"))
        #expect(!labels.contains("CLAUDE_CONFIG_DIR"))
        #expect(!labels.contains("Local Event Socket"))
    }

    @Test("An agent opens for a search and stays open when opened by hand")
    func agentRowsExpand() throws {
        let controller = makeController()
        defer { controller.close() }
        controller.selectSection(.agents)

        // Default expansion: all agent rows start collapsed cleanly (no hook installation push).
        let binder = try #require(controller.agentsSectionBinder)
        #expect(binder.agentRows[.claude]?.expandableRow?.isExpanded == false)
        #expect(binder.agentRows[.pi]?.expandableRow?.isExpanded == false)
        #expect(binder.agentRows[.agy]?.expandableRow?.isExpanded == false)

        // Live sidebar search for a collapsed drawer item auto-expands Claude, then restores on clear.
        controller.applySidebarSearch("claude_config_dir")
        #expect(binder.agentRows[.claude]?.expandableRow?.isExpanded == true)
        controller.applySidebarSearch("")
        #expect(binder.agentRows[.claude]?.expandableRow?.isExpanded == false)

        // Manual expand toggle persists across section navigation.
        binder.agentRows[.agy]?.expandableRow?.toggleExpanded()
        #expect(binder.agentRows[.agy]?.expandableRow?.isExpanded == true)
        controller.selectSection(.general)
        controller.selectSection(.agents)
        #expect(controller.agentsSectionBinder?.agentRows[.agy]?.expandableRow?.isExpanded == true)
    }

    @Test("The General page has no setting that belongs elsewhere")
    func generalPage() throws {
        let controller = makeController()
        defer { controller.close() }
        controller.selectSection(.general)
        let labels = labels(in: try #require(controller.window?.contentView))
        #expect(labels.contains("Copy on Select"))
        #expect(!labels.contains("Open With App"))
    }

    @Test("A search also covers what was found out about an agent later")
    func searchFollowsInspection() throws {
        let controller = makeController()
        defer { controller.close() }
        controller.selectSection(.agents)
        let binder = try #require(controller.agentsSectionBinder)
        binder.cancelPendingInspection()

        // Search "ready" while placeholders show CLI Missing -> then apply real Ready integration for Claude.
        controller.applySidebarSearch("ready")
        let claudeRow = try #require(binder.agentRows[.claude]?.expandableRow)
        let piRow = try #require(binder.agentRows[.pi]?.expandableRow)

        let readyClaude = AgentIntegrationSnapshot(
            agentKind: .claude,
            displayTitle: "Claude Code",
            cliName: "claude",
            cliExecutablePath: "/usr/local/bin/claude",
            configDirectoryPath: directory.path,
            configDirectoryExists: true,
            autoDiscoverEnabled: true
        )
        let missingPi = AgentIntegrationSnapshot(
            agentKind: .pi,
            displayTitle: "Pi",
            cliName: "pi",
            cliExecutablePath: nil,
            configDirectoryPath: directory.path,
            configDirectoryExists: false,
            autoDiscoverEnabled: true
        )
        binder.applyIntegrations([readyClaude, missingPi], values: settings.values)
        #expect(binder.agentRows[.claude]?.subtitleLabel?.stringValue.contains("Automatic read-only") == true)
        #expect(binder.agentRows[.pi]?.subtitleLabel?.stringValue.contains("not detected on PATH") == true)
        // Search for metadata string updated asynchronously ("/usr/local/bin/claude") expands Claude drawer!
        controller.applySidebarSearch("/usr/local/bin/claude")
        #expect(claudeRow.isExpanded == true)
        #expect(piRow.isExpanded == false)
    }

    @Test("Editing a directory updates the page in place, also when the window closes")
    func directoryEdits() throws {
        let controller = makeController()
        defer { controller.close() }
        controller.selectSection(.agents)
        let window = try #require(controller.window)
        window.layoutIfNeeded()

        // Clicking the already-selected sidebar section preserves mounted views (no teardown/scroll loss).
        let firstBinder = try #require(controller.agentsSectionBinder)
        controller.selectSection(.agents)
        #expect(controller.agentsSectionBinder === firstBinder)

        firstBinder.agentRows[.claude]?.expandableRow?.toggleExpanded()
        window.layoutIfNeeded()
        let inputs = views(of: TextInputView.self, in: try #require(window.contentView))
        let input = try #require(inputs.first { $0.textField.accessibilityLabel() == "Claude Config Directory" })

        type("/custom/claude", into: input.textField)
        window.commitActiveTextEditor()
        #expect(settings.values.claudeConfigDir == "/custom/claude")
        #expect(controller.agentsSectionBinder === firstBinder)
        #expect(firstBinder.agentRows[.claude]?.expandableRow?.isExpanded == true)

        type("/other/claude", into: input.textField)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        #expect(settings.values.claudeConfigDir == "/other/claude")
    }
}
