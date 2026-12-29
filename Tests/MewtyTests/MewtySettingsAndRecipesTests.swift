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
        #expect(!reloaded.values.customizedGhosttyKeys.contains(MewtySettingsValues.GhosttyOverrideKey.fontSize))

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
}
