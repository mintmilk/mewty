import Foundation
import GhosttyKit
import Testing
@testable import MewtyCore

@Suite("GhosttyConfigLoader")
struct GhosttyConfigLoaderTests {
    @Test("Discovers user Ghostty configs in macOS XDG -> Application Support order")
    func discoversConfigPrecedence() {
        let home = URL(fileURLWithPath: "/Users/tester", isDirectory: true)
        let existing: Set<String> = [
            "/Users/tester/.config/ghostty/config",
            "/Users/tester/Library/Application Support/com.mitchellh.ghostty/config.ghostty",
        ]

        let found = GhosttyConfigLoader.discoverUserConfigFiles(
            environment: [:],
            homeDirectory: home,
            fileExists: { existing.contains($0) }
        )

        #expect(found.map(\.path) == [
            "/Users/tester/.config/ghostty/config",
            "/Users/tester/Library/Application Support/com.mitchellh.ghostty/config.ghostty",
        ])
    }

    @Test("Normalizes relative config-file includes including optional '?' prefix")
    func normalizesRelativeIncludes() {
        let baseDir = URL(fileURLWithPath: "/Users/tester/.config/ghostty", isDirectory: true)
        let input = """
        font-size = 14
        config-file = themes/otty.conf
        config-file = ?local-overrides
        config-file = /abs/path/theme
        config-file = ~/my-theme
        """

        let output = GhosttyConfigLoader.normalizeRelativeIncludes(in: input, relativeTo: baseDir)
        let lines = output.components(separatedBy: "\n")

        #expect(lines[0] == "font-size = 14")
        #expect(lines[1] == "config-file = /Users/tester/.config/ghostty/themes/otty.conf")
        #expect(lines[2] == "config-file = ?/Users/tester/.config/ghostty/local-overrides")
        #expect(lines[3] == "config-file = /abs/path/theme")
        #expect(lines[4] == "config-file = ~/my-theme")
    }

    @Test("Merges defaults before user config and targeted unbinds after without keybind=clear")
    func mergesConfigOrderAndUnbinds() {
        let userFile = URL(fileURLWithPath: "/Users/tester/Library/Application Support/com.mitchellh.ghostty/config.ghostty")
        let userContent = """
        adjust-cell-height = 20%
        foreground = #e5e5e5
        middle-click-action = clipboard-paste
        keybind = cmd+shift+r=reload_config
        """

        let result = GhosttyConfigLoader.buildMergedConfig(
            userFiles: [userFile],
            readFile: { _ in userContent }
        )

        #expect(result.loadedUserFiles == [userFile])
        #expect(!result.mergedConfig.contains("keybind = clear"))
        #expect(result.mergedConfig.contains("adjust-cell-height = 20%"))
        #expect(result.mergedConfig.contains("foreground = #e5e5e5"))
        #expect(result.mergedConfig.contains("middle-click-action = ignore"))
        #expect(result.mergedConfig.contains("keybind = super+t=unbind"))
        #expect(result.mergedConfig.contains("keybind = super+1=unbind"))

        let defaultRange = result.mergedConfig.range(of: "window-padding-x = 10")
        let userRange = result.mergedConfig.range(of: "middle-click-action = clipboard-paste")
        let hostIgnoreRange = result.mergedConfig.range(of: "middle-click-action = ignore")
        let unbindRange = result.mergedConfig.range(of: "keybind = super+t=unbind")
        #expect(defaultRange != nil && userRange != nil && hostIgnoreRange != nil && unbindRange != nil)
        #expect(defaultRange!.lowerBound < userRange!.lowerBound)
        #expect(userRange!.lowerBound < hostIgnoreRange!.lowerBound)
        #expect(hostIgnoreRange!.lowerBound < unbindRange!.lowerBound)
    }

    @Test("Sanitize drops only offending lines while keeping valid settings")
    func sanitizesOnlyInvalidLines() {
        let raw = """
        # comment
        adjust-cell-height = 20%
        invalid-option = bogus
        foreground = #e5e5e5
        """

        let result = GhosttyConfigLoader.sanitize(
            configText: raw,
            validator: { snippet in
                snippet.contains("invalid-option") ? ["unknown field: invalid-option"] : []
            }
        )

        #expect(result.droppedLines.count == 1)
        #expect(result.droppedLines[0].line == "invalid-option = bogus")
        #expect(result.mergedConfig.contains("adjust-cell-height = 20%"))
        #expect(result.mergedConfig.contains("foreground = #e5e5e5"))
        #expect(!result.mergedConfig.contains("invalid-option"))
    }

    @Test("GhosttyRuntime initializes shared TerminalController cleanly with local config")
    @MainActor
    func runtimeInitializesWithoutDiagnostics() {
        let runtime = GhosttyRuntime.shared
        #expect(runtime.controller.lastConfigurationIssue == nil)
        #expect(runtime.controller.renderedConfig.contains("middle-click-action = ignore"))
        #expect(runtime.controller.renderedConfig.contains("keybind = super+t=unbind"))
        #expect(runtime.controller.renderedConfig.contains("shell-integration = detect"))

        // Verify middle-click-action = ignore validates cleanly even when overriding user config,
        // rejects invalid enum values, survives sanitization, and resolves to `ignore` in libghostty.
        let userOverride = URL(fileURLWithPath: "/Users/tester/.config/ghostty/config")
        let merged = GhosttyConfigLoader.buildMergedConfig(
            userFiles: [userOverride],
            readFile: { _ in "middle-click-action = clipboard-paste\nmewty-nonexistent-key = true\n" }
        )
        #expect(!GhosttyConfigLoader.validateWithGhostty("middle-click-action = bogus-value\n").isEmpty)
        let sanitizedMerged = GhosttyConfigLoader.sanitize(configText: merged.mergedConfig)
        #expect(sanitizedMerged.mergedConfig.contains("middle-click-action = ignore"))
        #expect(GhosttyConfigLoader.validateWithGhostty(sanitizedMerged.mergedConfig).isEmpty)

        func readMiddleClickAction(_ configText: String) -> (found: Bool, value: UInt8) {
            let tmpDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("mewty-mca-check-\(UUID().uuidString)", isDirectory: true)
            try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }
            let url = tmpDir.appendingPathComponent("config")
            try? configText.write(to: url, atomically: true, encoding: .utf8)
            guard let cfg = ghostty_config_new() else { return (false, 255) }
            defer { ghostty_config_free(cfg) }
            ghostty_config_load_file(cfg, url.path)
            ghostty_config_finalize(cfg)
            var val: UInt8 = 255
            let key = "middle-click-action"
            let ok = ghostty_config_get(cfg, &val, key, UInt(key.utf8.count))
            return (ok, val)
        }

        let ignoreAction = readMiddleClickAction("middle-click-action = ignore\n")
        let pasteAction = readMiddleClickAction("middle-click-action = clipboard-paste\n")
        let resolvedAction = readMiddleClickAction(sanitizedMerged.mergedConfig)
        #expect(ignoreAction.found == true)
        #expect(ignoreAction.value != pasteAction.value)
        #expect(resolvedAction.value == ignoreAction.value)

        // Verify live GhosttyKit validation preserves valid user preferences while filtering bogus ones.
        let sample = """
        shell-integration-features = cursor,title,path,ssh-env,ssh-terminfo
        keybind = global:cmd+ctrl+t=new_window
        adjust-cell-height = 20%
        foreground = #e5e5e5
        mewty-nonexistent-key = true
        """
        let sanitized = GhosttyConfigLoader.sanitize(configText: sample)
        #expect(sanitized.mergedConfig.contains("adjust-cell-height = 20%"))
        #expect(sanitized.mergedConfig.contains("foreground = #e5e5e5"))
        #expect(!sanitized.mergedConfig.contains("mewty-nonexistent-key"))
        #expect(sanitized.droppedLines.contains { $0.line.contains("mewty-nonexistent-key") })
    }

    @Test("Mewty's own defaults go before the user's config")
    func baseDefaults() {
        #expect(Set(GhosttyConfigLoader.baseDefaults.rendered.split(separator: "\n")) == [
            "window-padding-x = 10", "window-padding-y = 8", "window-padding-balance = true", "window-padding-color = extend",
            "macos-option-as-alt = true", "scrollback-limit = 5000000", "shell-integration = detect",
            "clipboard-read = deny", "clipboard-write = allow", "clipboard-paste-protection = false", "scrollbar = never",
        ])
    }

    @Test("Each setting that Ghostty has too overrides the user's config once it was changed, and only then")
    func customizedSettings() throws {
        let defaults = MewtySettingsValues()
        var values = defaults
        values.fontSize = 40
        values.fontThicken = true
        values.cursorStyle = .bar
        values.cursorBlink = true
        values.windowPaddingX = 1
        values.windowPaddingY = 99
        values.optionAsAlt = false
        values.shellIntegration = false
        values.scrollbackLimitMB = 0
        values.copyOnSelect = true
        values.pasteProtection = true
        values.termValue = "xterm-256color"
        values = defaults.changed { $0 = values }

        // The settings file refers to them by the names of their properties.
        let file = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(defaults)) as? [String: Any])
        #expect(values.customizedGhosttyKeys == Set(GhosttySetting.all.map(\.key)))
        #expect(values.customizedGhosttyKeys.isSubset(of: file.keys))
        #expect(values.makeGhosttyOverrides(respectingUserConfig: true).rendered == """
        font-size = 28
        font-thicken = true
        cursor-style = bar
        cursor-style-blink = true
        window-padding-x = 1
        window-padding-y = 32
        macos-option-as-alt = false
        shell-integration = none
        scrollback-limit = 1000000
        copy-on-select = clipboard
        clipboard-paste-protection = true
        """)
        #expect(defaults.makeGhosttyOverrides(respectingUserConfig: true).rendered.isEmpty)
    }

    @Test("Lines that only conflict with another are dropped too")
    func conflictingLines() {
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
    }

    @Test("The font family is the first one after the last reset")
    func fontFamily() {
        let fontCfg = """
        # font-family = Commented Out
        font-family = "Berkeley Mono"
        font-size = 14
        """
        #expect(GhosttyConfigLoader.extractFontFamily(from: fontCfg) == "Berkeley Mono")
        #expect(GhosttyConfigLoader.extractFontFamily(from: fontCfg + "\nfont-family =\n") == nil)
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
}
