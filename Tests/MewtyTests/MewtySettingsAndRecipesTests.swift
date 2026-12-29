import AppKit
import Foundation
import Testing
@testable import MewtyCore

@Suite("Settings, Recipes & Window Controls")
struct MewtySettingsAndRecipesTests {
    @Test("MewtySettings persists to JSON, protects corrupt files, fixes reloadFromDisk Ghostty inheritance, and validates overrides")
    @MainActor
    func settingsPersistenceCorruptionBackupAndReload() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("settings.json")
        let settings = MewtySettings(configFileURL: fileURL)

        settings.update {
            $0.fontSize = 14
            $0.cursorStyle = .bar
            $0.windowPaddingX = 14
            $0.copyOnSelect = true
        }

        let reloaded = MewtySettings(configFileURL: fileURL)
        #expect(reloaded.values.fontSize == 14)
        #expect(reloaded.values.cursorStyle == .bar)
        #expect(reloaded.values.copyOnSelect == true)

        // File permissions tightened to owner-only (0600).
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let perms = attrs[.posixPermissions] as? Int
        #expect(perms == 0o600)

        // Hand-removing a customized key in settings.json restores Ghostty inheritance on reloadFromDisk().
        let cleanJSON = #"{"settingsSchemaVersion":2,"customizedGhosttyKeys":[]}"#
        try cleanJSON.write(to: fileURL, atomically: true, encoding: .utf8)
        reloaded.reloadFromDisk()
        #expect(!reloaded.values.customizedGhosttyKeys.contains("fontSize"))

        // Corrupt JSON triggers a `.corrupt.<timestamp>` backup rather than silently losing data.
        let corruptURL = tempDir.appendingPathComponent("corrupt.json")
        try "{ not valid json".write(to: corruptURL, atomically: true, encoding: .utf8)
        _ = MewtySettings(configFileURL: corruptURL)
        let files = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        #expect(files.contains { $0.hasPrefix("corrupt.json.corrupt.") })

        // Validate live Ghostty config overrides (including `font-family =` reset) have zero diagnostics.
        let runtime = GhosttyRuntime.shared
        let originalSettings = runtime.currentSettings
        defer { runtime.applySettings(originalSettings) }

        settings.update { $0.fontFamily = "Menlo" }
        runtime.applySettings(settings.values)
        #expect(runtime.controller.lastConfigurationIssue == nil)

        reloaded.resetToDefaults()
        var expectedDefaults = MewtySettingsValues()
        expectedDefaults.hasInitializedThemePreferences = true
        #expect(reloaded.values == expectedDefaults)
    }

    @Test("Settings and recipes that name an agent Mewty no longer knows still load")
    @MainActor
    func unknownAgent() throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("mewty-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        try #"{"settingsSchemaVersion":2,"defaultAgent":"gone","goneHomeDir":"/gone","claudeConfigDir":"/kept"}"#
            .write(to: fileURL, atomically: true, encoding: .utf8)
        let values = MewtySettings(configFileURL: fileURL).values
        #expect(values.resolvedDefaultAgent == .claude)
        #expect(values.claudeConfigDir == "/kept")

        let tab = try JSONDecoder().decode(RecipeTabItem.self, from: Data(#"{"workingDirectory":"/tmp","agentKind":"gone"}"#.utf8))
        #expect(tab.resolvedAgentKind == .shell)
        #expect(tab.makeLaunchProfile().command == nil)
    }

    @Test("RecipeStore saves/reloads/deletes workspace recipes with owner-only permissions")
    @MainActor
    func recipesPersistence() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-recipes-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let recipesDir = tempDir.appendingPathComponent("recipes", isDirectory: true)
        let store = RecipeStore(directoryURL: recipesDir)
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

        let dirPerms = (try FileManager.default.attributesOfItem(atPath: recipesDir.path)[.posixPermissions] as? Int)
        #expect(dirPerms == 0o700)
        let recipeFiles = try FileManager.default.contentsOfDirectory(at: recipesDir, includingPropertiesForKeys: nil)
        let filePerms = (try FileManager.default.attributesOfItem(atPath: try #require(recipeFiles.first).path)[.posixPermissions] as? Int)
        #expect(filePerms == 0o600)

        let reloaded = RecipeStore(directoryURL: recipesDir)
        #expect(reloaded.recipes.count == 1)
        #expect(reloaded.recipes.first?.name == "Mewty Dev")
        reloaded.deleteRecipe(id: saved.id)
        #expect(reloaded.recipes.isEmpty)
    }

    @Test("SettingsWindowController renders all 6 streamlined sections cleanly in dark and light themes without polluting host UserDefaults")
    @MainActor
    func settingsWindowLayoutSmokeTest() async throws {
        let suiteName = "dev.mewty.tests.\(UUID().uuidString)"
        let isolatedDefaults = try #require(UserDefaults(suiteName: suiteName))
        defer { isolatedDefaults.removePersistentDomain(forName: suiteName) }

        #expect(SettingsSection.allCases.count == 6)
        #expect(SettingsSection.fromStoredRawValue("shell") == .terminal)
        #expect(SettingsSection.fromStoredRawValue("controls") == .general)
        #expect(SettingsSection.fromStoredRawValue("recipes") == .workspace)
        #expect(SettingsSection.fromStoredRawValue("keyBindings") == .advanced)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-settings-smoke-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let isolatedSettings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let isolatedThemes = ThemeManager(
            themeDirectories: [tempDir.appendingPathComponent("themes", isDirectory: true)],
            settings: isolatedSettings,
            observeSystemAppearance: false,
            systemIsDarkProvider: { true }
        )
        let isolatedRecipes = RecipeStore(directoryURL: tempDir.appendingPathComponent("recipes", isDirectory: true))
        let controller = SettingsWindowController(
            tabStore: nil,
            themeManager: isolatedThemes,
            settings: isolatedSettings,
            recipeStore: isolatedRecipes,
            userDefaults: isolatedDefaults
        )
        defer { controller.close() }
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

    @Test("A Ghostty setting edited on disk counts as customized")
    @MainActor
    func ghosttySettingEditedOnDisk() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settingsURL = tempDir.appendingPathComponent("settings.json")
        let store = MewtySettings(configFileURL: settingsURL)
        #expect(!store.values.customizedGhosttyKeys.contains("fontSize"))

        // Hand-edit fontSize on disk without touching customizedGhosttyKeys
        try #"{"fontSize": 18}"#.write(to: settingsURL, atomically: true, encoding: .utf8)
        store.reloadFromDisk()
        #expect(store.values.fontSize == 18)
        #expect(store.values.customizedGhosttyKeys.contains("fontSize"))
        #expect(store.values.makeGhosttyOverrides(respectingUserConfig: true).rendered.contains("font-size = 18"))
    }

    @Test("Missing settings get their default and leave Ghostty alone")
    @MainActor
    func partialSettingsFile() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let tempFile = tempDir.appendingPathComponent("settings.json")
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
        #expect(store.values.customizedGhosttyKeys.contains("windowPaddingX"))
        let customized = store.values.makeGhosttyOverrides(respectingUserConfig: true).rendered
        #expect(customized.contains("window-padding-x = 14"))
    }

    @Test("Of two files for one recipe the newer counts, and deleting it deletes both")
    @MainActor
    func duplicateRecipes() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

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
    }

    @Test("The ID of a recipe cannot lead out of the folder")
    @MainActor
    func recipeIDWithPath() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = RecipeStore(directoryURL: tempDir.appendingPathComponent("recipes", isDirectory: true))

        let traversal = MewtyRecipe(id: "../../outside-escape", name: "Safe", tabs: [RecipeTabItem(workingDirectory: "/tmp")])
        store.persist(traversal)
        #expect(store.recipes.contains { $0.id == traversal.id })
        let escapedOutside = tempDir.appendingPathComponent("outside-escape.json")
        #expect(!FileManager.default.fileExists(atPath: escapedOutside.path))
    }

    @Test("The starter recipe has an agent and a shell")
    @MainActor
    func starterRecipe() {
        let starter = MewtyRecipe.agentShellStarter(agent: .pi, workingDirectory: "/tmp/proj")
        #expect(starter.tabs.count == 2)
        #expect(starter.tabs[0].resolvedAgentKind == .pi)
        #expect(starter.tabs[1].resolvedAgentKind == .shell)
    }
}
