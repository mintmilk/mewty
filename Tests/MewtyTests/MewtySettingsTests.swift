import AppKit
import Foundation
import Testing
@testable import MewtyCore

@Suite("Settings & Window Controls")
struct MewtySettingsTests {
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
            $0.cursorBlink = true
            $0.scrollbackLimitMB = 10
        }

        let reloaded = MewtySettings(configFileURL: fileURL)
        #expect(reloaded.values.fontSize == 14)
        #expect(reloaded.values.cursorBlink == true)
        #expect(reloaded.values.scrollbackLimitMB == 10)

        // File permissions tightened to owner-only (0600).
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let perms = attrs[.posixPermissions] as? Int
        #expect(perms == 0o600)

        // Restoring font-size inheritance persists cleanly across reload and restart.
        reloaded.update { $0.fontSize = nil }
        let afterRestore = MewtySettings(configFileURL: fileURL)
        #expect(afterRestore.values.fontSize == nil)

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
        #expect(reloaded.values == MewtySettingsValues())
    }

    @Test("End-to-end synthetic legacy migration: One Dark + blink=true + scrollback=10 + legacy slots & deleted keys stay stable across relaunches while preserving disk dirs & resolving Ghostty include conflicts")
    @MainActor
    func syntheticLegacyMigrationAndConflictMatrix() throws {
        _ = GhosttyRuntime.shared
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Prepare synthetic legacy themes/ and recipes/ directories on disk.
        let legacyThemesDir = tempDir.appendingPathComponent("themes", isDirectory: true)
        let legacyRecipesDir = tempDir.appendingPathComponent("recipes", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyThemesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: legacyRecipesDir, withIntermediateDirectories: true)

        let legacyThemeFile = legacyThemesDir.appendingPathComponent("custom.mewtytheme")
        let legacyThemeBytes = Data("[meta]\nname = \"Custom Legacy\"\n".utf8)
        try legacyThemeBytes.write(to: legacyThemeFile)

        let legacyRecipeFile = legacyRecipesDir.appendingPathComponent("workspace.json")
        let legacyRecipeBytes = Data(#"{"id":"r1","name":"Daily","tabs":[{"agentKind":"claude"}]}"#.utf8)
        try legacyRecipeBytes.write(to: legacyRecipeFile)

        // 1. Legacy v2 config with fixed One Dark, cursorBlink=true, scrollbackLimitMB=10,
        //    legacy theme slots, AND deleted Ghostty/Files/Editor/Indicator keys all present at once.
        let settingsURL = tempDir.appendingPathComponent("settings.json")
        let legacyJSON = """
        {
          "settingsSchemaVersion": 2,
          "selectedThemeName": "One Dark",
          "themeFollowsSystem": false,
          "lightThemeName": "Paper",
          "darkThemeName": "One Dark",
          "fontFamily": "",
          "fontSize": 13,
          "cursorBlink": true,
          "scrollbackLimitMB": 10,
          "customizedGhosttyKeys": ["cursorBlink", "scrollbackLimitMB"],
          "fontThicken": true,
          "cursorStyle": "bar",
          "windowPaddingX": 14,
          "windowPaddingY": 10,
          "optionAsAlt": "left",
          "shellIntegration": "detect",
          "copyOnSelect": true,
          "pasteProtection": true,
          "termValue": "xterm-256color",
          "externalEditor": "cursor",
          "clickFileBehavior": "copyPath",
          "statusIndicatorStyle": "accentBar"
        }
        """
        let legacyBytes = Data(legacyJSON.utf8)
        try legacyBytes.write(to: settingsURL)

        // 1st launch: loads cleanly without rewriting file on startup!
        let launch1Settings = MewtySettings(configFileURL: settingsURL)
        let launch1Themes = ThemeManager(settings: launch1Settings, observeAccessibility: false)
        #expect(launch1Themes.activeTheme.id == ThemeManager.fallbackOneDark.id)
        #expect(launch1Settings.values.cursorBlink == true)
        #expect(launch1Settings.values.scrollbackLimitMB == 10)
        #expect(launch1Settings.values.fontSize == nil)
        #expect(try Data(contentsOf: settingsURL) == legacyBytes)

        // 2nd launch (also after saving an unrelated preference): values stay 100% stable!
        let launch2Settings = MewtySettings(configFileURL: settingsURL)
        let launch2Themes = ThemeManager(settings: launch2Settings, observeAccessibility: false)
        #expect(launch2Themes.activeTheme.id == ThemeManager.fallbackOneDark.id)
        #expect(launch2Settings.values.cursorBlink == true)
        #expect(launch2Settings.values.scrollbackLimitMB == 10)
        #expect(launch2Settings.values.fontSize == nil)

        #expect(launch2Settings.update { $0.sidebarWidth = 200 } == true)
        let launch3Settings = MewtySettings(configFileURL: settingsURL)
        let launch3Themes = ThemeManager(settings: launch3Settings, observeAccessibility: false)
        #expect(launch3Themes.activeTheme.id == ThemeManager.fallbackOneDark.id)
        #expect(launch3Settings.values.cursorBlink == true)
        #expect(launch3Settings.values.scrollbackLimitMB == 10)
        #expect(launch3Settings.values.fontSize == nil)
        #expect(launch3Settings.values.sidebarWidth == 200)

        // Legacy themes/ and recipes/ files are untouched byte-for-byte!
        #expect(try Data(contentsOf: legacyThemeFile) == legacyThemeBytes)
        #expect(try Data(contentsOf: legacyRecipeFile) == legacyRecipeBytes)

        // 2. Empty config file (`{}`) -> clean defaults (One Dark, blink=false, scrollback=5, fontSize=nil).
        let emptyURL = tempDir.appendingPathComponent("empty.json")
        try "{}".write(to: emptyURL, atomically: true, encoding: .utf8)
        let emptySettings = MewtySettings(configFileURL: emptyURL)
        let emptyThemes = ThemeManager(settings: emptySettings, observeAccessibility: false)
        #expect(emptyThemes.activeTheme.id == ThemeManager.fallbackOneDark.id)
        #expect(emptySettings.values.cursorBlink == false)
        #expect(emptySettings.values.scrollbackLimitMB == 5)
        #expect(emptySettings.values.fontSize == nil)

        // 3. Retired theme (`Nord`) falls back at runtime to One Dark without overwriting user's file.
        let retiredURL = tempDir.appendingPathComponent("retired-theme.json")
        let retiredBytes = Data(#"{"settingsSchemaVersion":2,"selectedThemeName":"Nord"}"#.utf8)
        try retiredBytes.write(to: retiredURL)
        let retiredSettings = MewtySettings(configFileURL: retiredURL)
        let retiredThemes = ThemeManager(settings: retiredSettings, observeAccessibility: false)
        #expect(retiredThemes.activeTheme.id == ThemeManager.fallbackOneDark.id)
        #expect(try Data(contentsOf: retiredURL) == retiredBytes)

        // 4. Ghostty recursive include conflict: child file sets font-size=19, cursor-style-blink=false,
        //    scrollback-limit=1000000; migrated Mewty settings (blink=true, scrollback=10MB, fontSize=nil)
        //    inherit font-size 19 while winning blink=true and scrollback=10_000_000 in real libghostty!
        let ghosttyDir = tempDir.appendingPathComponent("ghostty", isDirectory: true)
        try FileManager.default.createDirectory(at: ghosttyDir, withIntermediateDirectories: true)
        let childConfig = ghosttyDir.appendingPathComponent("child.conf")
        let rootConfig = ghosttyDir.appendingPathComponent("config")
        try """
        font-size = 19
        cursor-style-blink = false
        scrollback-limit = 1000000
        """.write(to: childConfig, atomically: true, encoding: .utf8)
        try """
        font-size = 12
        config-file = child.conf
        """.write(to: rootConfig, atomically: true, encoding: .utf8)

        let runtime = GhosttyRuntime(
            settings: launch3Settings,
            themeManager: launch3Themes,
            userConfigFiles: [rootConfig],
            homeDirectory: tempDir
        )
        let effective = runtime.readEffectiveRuntimeValues()
        #expect(runtime.controller.lastConfigurationIssue == nil)
        #expect(GhosttyConfigLoader.validateWithGhostty(runtime.controller.renderedConfig).isEmpty)
        #expect(abs((effective.fontSize ?? 0) - 19) < 0.01)
        #expect(effective.cursorBlink == true)
        #expect(effective.scrollbackLimitBytes == 10_000_000)
    }

    @Test("Legacy v2 settings load without rewriting on startup, distinguish manual 13 vs default 13, and preserve blink/scrollback")
    @MainActor
    func legacyV2MigrationWithoutStartupRewrite() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Legacy v2 with untouched default fontSize=13 -> inherits (nil), keeps blink=true, scrollback=10,
        //    and does NOT overwrite file on startup!
        let fileInherit = tempDir.appendingPathComponent("legacy-inherit.json")
        let rawInherit = """
        {
          "settingsSchemaVersion": 2,
          "fontFamily": "",
          "fontSize": 13,
          "cursorBlink": true,
          "scrollbackLimitMB": 10,
          "customizedGhosttyKeys": ["cursorBlink", "scrollbackLimitMB"],
          "fontThicken": true,
          "cursorStyle": "bar",
          "windowPaddingX": 16,
          "pasteProtection": true,
          "termValue": "xterm-256color"
        }
        """
        try rawInherit.write(to: fileInherit, atomically: true, encoding: .utf8)
        let loadedInherit = MewtySettings(configFileURL: fileInherit)
        #expect(loadedInherit.values.fontSize == nil)
        #expect(loadedInherit.values.cursorBlink == true)
        #expect(loadedInherit.values.scrollbackLimitMB == 10)
        // File bytes remain untouched on startup!
        #expect(try String(contentsOf: fileInherit, encoding: .utf8) == rawInherit)

        // 2. Legacy v2 where user EXPLICITLY set fontSize=13 (recorded in customizedGhosttyKeys) -> preserves 13!
        let fileManual13 = tempDir.appendingPathComponent("legacy-manual13.json")
        let rawManual13 = """
        {
          "settingsSchemaVersion": 2,
          "fontFamily": "Menlo",
          "fontSize": 13,
          "customizedGhosttyKeys": ["fontSize"]
        }
        """
        try rawManual13.write(to: fileManual13, atomically: true, encoding: .utf8)
        let loadedManual13 = MewtySettings(configFileURL: fileManual13)
        #expect(loadedManual13.values.fontFamily == "Menlo")
        #expect(loadedManual13.values.fontSize == 13)
        #expect(try String(contentsOf: fileManual13, encoding: .utf8) == rawManual13)
    }

    @Test("Numeric bounds clamp non-finite and extreme values safely without nanosecond or byte overflow, and save failures report errors")
    @MainActor
    func numericBoundsOverflowSafetyAndSaveFailure() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var values = MewtySettingsValues()
        values.fontSize = .nan
        values.sidebarWidth = .infinity
        values.detailsPanelWidth = -.infinity
        values.promptJumpHighlightSeconds = 1e30
        values.scrollbackLimitMB = Int.max
        values.sanitizeNumericBounds()
        #expect(values.fontSize == nil)
        #expect(values.sidebarWidth == MewtySettingsValues.defaultSidebarWidth)
        #expect(values.detailsPanelWidth == MewtySettingsValues.defaultDetailsPanelWidth)
        #expect(values.promptJumpHighlightSeconds == MewtySettingsValues.promptJumpHighlightSecondsRange.upperBound)
        #expect(values.promptJumpHighlightNanoseconds == 10_000_000_000)
        #expect(values.scrollbackLimitMB == MewtySettingsValues.scrollbackLimitMBRange.upperBound)
        #expect(values.scrollbackLimitBytes == 50_000_000)

        values.scrollbackLimitMB = Int.min
        values.promptJumpHighlightSeconds = .nan
        values.sanitizeNumericBounds()
        #expect(values.scrollbackLimitMB == 1)
        #expect(values.scrollbackLimitBytes == 1_000_000)
        #expect(values.promptJumpHighlightNanoseconds == 2_200_000_000)

        // Save failure: point configFileURL at an existing directory so atomic write fails and reports false + lastSaveError.
        let blockingDir = tempDir.appendingPathComponent("not-a-file", isDirectory: true)
        try FileManager.default.createDirectory(at: blockingDir, withIntermediateDirectories: true)
        let unwritable = MewtySettings(configFileURL: blockingDir)
        let ok = unwritable.update { $0.cursorBlink = true }
        #expect(ok == false)
        #expect(unwritable.lastSaveError != nil)
    }

    @Test("Settings that name an agent Mewty no longer knows still load cleanly")
    @MainActor
    func unknownAgent() throws {
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent("mewty-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: fileURL) }
        try #"{"settingsSchemaVersion":2,"defaultAgent":"gone","goneHomeDir":"/gone","claudeConfigDir":"/kept"}"#
            .write(to: fileURL, atomically: true, encoding: .utf8)
        let values = MewtySettings(configFileURL: fileURL).values
        #expect(values.resolvedDefaultAgent == .claude)
        #expect(values.claudeConfigDir == "/kept")
    }

    @Test("SettingsWindowController renders all 6 streamlined sections cleanly across both built-in themes without polluting host UserDefaults")
    @MainActor
    func settingsWindowLayoutSmokeTest() async throws {
        #expect(SettingsSection.allCases.count == 6)
        #expect(SettingsSection.fromStoredRawValue("shell") == .terminal)
        #expect(SettingsSection.fromStoredRawValue("controls") == .general)
        #expect(SettingsSection.fromStoredRawValue("view") == .workspace)
        #expect(SettingsSection.fromStoredRawValue("keyBindings") == .advanced)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mewty-settings-smoke-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let isolatedSettings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let isolatedThemes = ThemeManager(
            settings: isolatedSettings,
            observeAccessibility: false
        )
        let controller = SettingsWindowController(
            settings: isolatedSettings,
            themeManager: isolatedThemes,
            userDefaults: MemoryDefaults()
        )
        defer { controller.close() }
        let window = try #require(controller.window)
        let contentView = try #require(window.contentView)

        for theme in ThemeManager.builtInThemes {
            controller.applyTheme(theme)
            for section in SettingsSection.allCases {
                controller.selectSection(section)
                contentView.layoutSubtreeIfNeeded()
                #expect(controller.selectedSection == section)
                #expect(contentView.bounds.width >= 720)
                #expect(contentView.bounds.height >= 500)
                await Task.yield()
            }
        }
    }

    @Test("A non-default fontSize edited on disk takes effect immediately")
    @MainActor
    func ghosttySettingEditedOnDisk() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settingsURL = tempDir.appendingPathComponent("settings.json")
        let store = MewtySettings(configFileURL: settingsURL)
        #expect(store.values.fontSize == nil)

        try #"{"fontSize": 18}"#.write(to: settingsURL, atomically: true, encoding: .utf8)
        store.reloadFromDisk()
        #expect(store.values.fontSize == 18)
        #expect(store.values.makeGhosttyOverrides().rendered.contains("font-size = 18"))
    }

    @Test("Missing settings get their default while fontSize inherits until explicitly set")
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

        let overrides = store.values.makeGhosttyOverrides().rendered
        #expect(overrides.contains("font-size = 16"))
        #expect(overrides.contains("cursor-style-blink = false"))
        #expect(overrides.contains("scrollback-limit = 5000000"))
        #expect(!overrides.contains("window-padding-x"))
    }

    @Test("Legacy v1 settings stay byte-for-byte unchanged on startup and reload while close-protection migration still takes effect")
    @MainActor
    func legacyV1SettingsNotRewrittenOnStartupOrReload() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("settings.json")
        let v1JSON = """
        {
          "settingsSchemaVersion": 1,
          "confirmBeforeClosingActiveTabs": false,
          "ignoreIdleAgentsOnClose": true,
          "legacyCustomKey": "preserve-me"
        }
        """
        let originalBytes = Data(v1JSON.utf8)
        try originalBytes.write(to: fileURL)

        let settings = MewtySettings(configFileURL: fileURL)
        #expect(settings.values.confirmBeforeClosingActiveTabs == true)
        #expect(settings.values.ignoreIdleAgentsOnClose == false)
        #expect(settings.values.settingsSchemaVersion == MewtySettingsValues.currentSchemaVersion)
        #expect(try Data(contentsOf: fileURL) == originalBytes)

        settings.reloadFromDisk()
        #expect(settings.values.confirmBeforeClosingActiveTabs == true)
        #expect(settings.values.ignoreIdleAgentsOnClose == false)
        #expect(try Data(contentsOf: fileURL) == originalBytes)
    }

    @Test("Reloading corrupt JSON keeps previous values, reports load error with backup path, and leaves file untouched")
    @MainActor
    func reloadCorruptJSONReportsErrorAndKeepsPreviousValues() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("settings.json")
        try #"{"fontSize": 17, "cursorBlink": true}"#.write(to: fileURL, atomically: true, encoding: .utf8)

        let settings = MewtySettings(configFileURL: fileURL)
        #expect(settings.values.fontSize == 17)
        #expect(settings.values.cursorBlink == true)
        #expect(settings.lastLoadError == nil)

        var reported: [SettingsFileError] = []
        settings.onFileError = { reported.append($0) }

        let badBytes = Data("{ not valid json".utf8)
        try badBytes.write(to: fileURL)

        settings.reloadFromDisk()

        #expect(settings.values.fontSize == 17)
        #expect(settings.values.cursorBlink == true)
        #expect(try Data(contentsOf: fileURL) == badBytes)
        #expect(reported.count == 1)

        let error = try #require(reported.first)
        #expect(settings.lastLoadError == error)
        guard case let .loadFailed(source, reportedURL, backupURL, _) = error else {
            Issue.record("Expected loadFailed, got \(error)")
            return
        }
        #expect(source == .reload)
        #expect(reportedURL == fileURL)
        let unwrappedBackup = try #require(backupURL)
        #expect(FileManager.default.fileExists(atPath: unwrappedBackup.path))
        #expect(error.alertMessage.contains(PathUtils.abbreviateHome(unwrappedBackup.path)))
        #expect(error.alertMessage.contains("not applied"))
        #expect(error.alertMessage.contains("previous settings"))
        #expect(error.alertMessage.contains("overwrite"))
    }

    @Test("Initializing with corrupt JSON falls back to defaults, records load error, and clears once fixed and reloaded")
    @MainActor
    func corruptStartupErrorRecordedAndClearedOnValidReload() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let fileURL = tempDir.appendingPathComponent("settings.json")
        let badBytes = Data("{ broken".utf8)
        try badBytes.write(to: fileURL)

        let settings = MewtySettings(configFileURL: fileURL)
        #expect(settings.values == MewtySettingsValues())
        #expect(try Data(contentsOf: fileURL) == badBytes)

        let startupError = try #require(settings.lastLoadError)
        guard case let .loadFailed(source, reportedURL, backupURL, _) = startupError else {
            Issue.record("Expected startup loadFailed, got \(startupError)")
            return
        }
        #expect(source == .startup)
        #expect(reportedURL == fileURL)
        let unwrappedBackup = try #require(backupURL)
        #expect(FileManager.default.fileExists(atPath: unwrappedBackup.path))
        #expect(startupError.alertMessage.contains(PathUtils.abbreviateHome(unwrappedBackup.path)))
        #expect(startupError.alertMessage.contains("Default settings"))

        var reported: [SettingsFileError] = []
        settings.onFileError = { reported.append($0) }

        try #"{"fontSize": 19, "cursorBlink": true}"#.write(to: fileURL, atomically: true, encoding: .utf8)
        settings.reloadFromDisk()

        #expect(settings.lastLoadError == nil)
        #expect(settings.values.fontSize == 19)
        #expect(settings.values.cursorBlink == true)
        #expect(reported.isEmpty)
    }

    @Test("Consecutive save failures report only once until a save succeeds, then report again on next failure")
    @MainActor
    func consecutiveSaveFailuresDeduplicatedUntilSuccess() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let blockingURL = tempDir.appendingPathComponent("settings.json")
        try FileManager.default.createDirectory(at: blockingURL, withIntermediateDirectories: true)

        let settings = MewtySettings(configFileURL: blockingURL)
        var reported: [SettingsFileError] = []
        settings.onFileError = { reported.append($0) }

        #expect(settings.update { $0.cursorBlink = true } == false)
        #expect(settings.update { $0.scrollbackLimitMB = 12 } == false)
        #expect(reported.count == 1)
        if case let .saveFailed(url, _) = reported[0] {
            #expect(url == blockingURL)
        } else {
            Issue.record("Expected saveFailed, got \(reported[0])")
        }

        // Remove the directory blocker so the next save succeeds and resets deduplication.
        try FileManager.default.removeItem(at: blockingURL)
        #expect(settings.update { $0.scrollbackLimitMB = 15 } == true)
        #expect(settings.lastSaveError == nil)
        #expect(reported.count == 1)

        // Break saving again: the next failure must report once more.
        try FileManager.default.removeItem(at: blockingURL)
        try FileManager.default.createDirectory(at: blockingURL, withIntermediateDirectories: true)
        #expect(settings.update { $0.scrollbackLimitMB = 20 } == false)
        #expect(reported.count == 2)
    }

    @Test("Missing settings file does not report an error on init or reload")
    @MainActor
    func missingSettingsFileProducesNoError() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let missingURL = tempDir.appendingPathComponent("settings.json")
        let settings = MewtySettings(configFileURL: missingURL)
        #expect(settings.lastLoadError == nil)
        #expect(settings.values == MewtySettingsValues())

        var reported: [SettingsFileError] = []
        settings.onFileError = { reported.append($0) }

        settings.reloadFromDisk()
        #expect(settings.lastLoadError == nil)
        #expect(reported.isEmpty)
    }
}
