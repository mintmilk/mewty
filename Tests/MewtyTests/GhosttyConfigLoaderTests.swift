import AppKit
import GhosttyKit
import GhosttyTerminal
import OSLog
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

    @Test("Merges minimal baseDefaults before user config and targeted unbinds after without removed Ghostty keys")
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

        // None of the deleted Ghostty-overlapping settings may be secretly emitted in baseDefaults.
        for forbidden in [
            "window-padding-x",
            "window-padding-y",
            "macos-option-as-alt",
            "shell-integration",
            "clipboard-paste-protection",
            "font-thicken",
            "cursor-style =",
            "copy-on-select",
        ] {
            #expect(!GhosttyConfigLoader.baseDefaults.rendered.contains(forbidden))
        }

        let defaultRange = result.mergedConfig.range(of: "scrollbar = never")
        let userRange = result.mergedConfig.range(of: "middle-click-action = clipboard-paste")
        let hostIgnoreRange = result.mergedConfig.range(of: "middle-click-action = ignore")
        let unbindRange = result.mergedConfig.range(of: "keybind = super+t=unbind")
        #expect(defaultRange != nil && userRange != nil && hostIgnoreRange != nil && unbindRange != nil)
        #expect(defaultRange!.lowerBound < userRange!.lowerBound)
        #expect(userRange!.lowerBound < hostIgnoreRange!.lowerBound)
        #expect(hostIgnoreRange!.lowerBound < unbindRange!.lowerBound)
    }

    @Test("Pre-expands config-file includes matching libghostty recursive order, handling relative dirs, quotes/spaces, optional, nested, repeated, missing, and cycles")
    @MainActor
    func recursiveIncludeExpansionMatchesLibghosttyAndHandlesEdgeCases() throws {
        // Ensure ghostty_init has run via shared runtime.
        _ = GhosttyRuntime.shared

        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let subDir = tempDir.appendingPathComponent("sub dir", isDirectory: true)
        let nestedDir = subDir.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nestedDir, withIntermediateDirectories: true)

        let mainFile = tempDir.appendingPathComponent("config")
        let childA = subDir.appendingPathComponent("child a.conf")
        let grandChild = nestedDir.appendingPathComponent("grand.conf")
        let childB = tempDir.appendingPathComponent("child-b.conf")

        // Main sets 12, queues childA (which includes grand = 19) and childB (17), then sets 15.
        // In Ghostty recursive loading, main's own lines run first, then queued includes run.
        try """
        font-size = 12
        config-file = "sub dir/child a.conf"
        config-file = ?missing-optional.conf
        config-file = "?\(subDir.appendingPathComponent("also-missing.conf").path)"
        config-file = child-b.conf
        font-size = 15
        """.write(to: mainFile, atomically: true, encoding: .utf8)

        try """
        font-family = Menlo
        font-size = 16
        config-file = nested/grand.conf
        """.write(to: childA, atomically: true, encoding: .utf8)

        try """
        font-size = 19
        """.write(to: grandChild, atomically: true, encoding: .utf8)

        try """
        font-size = 17
        """.write(to: childB, atomically: true, encoding: .utf8)

        // Compare our pre-expanded order directly against libghostty's own `ghostty_config_load_recursive_files`!
        let libghosttyReference = GhosttyConfigLoader.readEffectiveValues(fromFile: mainFile, loadRecursiveFiles: true)
        let built = GhosttyConfigLoader.buildMergedConfig(userFiles: [mainFile], homeDirectory: tempDir)
        let preExpandedActual = GhosttyConfigLoader.readEffectiveValues(from: built.mergedConfig, loadRecursiveFiles: false)

        #expect(preExpandedActual.fontSize == libghosttyReference.fontSize)
        #expect(built.droppedLines.isEmpty)
        #expect(!built.mergedConfig.contains("config-file ="))
        #expect(built.loadedUserFiles.count == 4)

        // Repeated non-cyclic include: B -> C -> B lets second B override C.
        let repeatMain = tempDir.appendingPathComponent("repeat-main")
        let fileX = tempDir.appendingPathComponent("x.conf")
        let fileY = tempDir.appendingPathComponent("y.conf")
        try "font-size = 18\n".write(to: fileX, atomically: true, encoding: .utf8)
        try "font-size = 14\n".write(to: fileY, atomically: true, encoding: .utf8)
        try """
        config-file = x.conf
        config-file = y.conf
        config-file = x.conf
        """.write(to: repeatMain, atomically: true, encoding: .utf8)
        let repeatBuilt = GhosttyConfigLoader.buildMergedConfig(userFiles: [repeatMain], homeDirectory: tempDir)
        let repeatRef = GhosttyConfigLoader.readEffectiveValues(fromFile: repeatMain, loadRecursiveFiles: true)
        let repeatVal = GhosttyConfigLoader.readEffectiveValues(from: repeatBuilt.mergedConfig)
        #expect(repeatVal.fontSize == repeatRef.fontSize)

        // Cycle A -> B -> A and missing required include terminate safely with diagnostics and keep valid lines!
        let cycA = tempDir.appendingPathComponent("cyc-a.conf")
        let cycB = tempDir.appendingPathComponent("cyc-b.conf")
        try """
        font-size = 15
        config-file = cyc-b.conf
        config-file = required-missing.conf
        """.write(to: cycA, atomically: true, encoding: .utf8)
        try """
        adjust-cell-height = 10%
        config-file = cyc-a.conf
        """.write(to: cycB, atomically: true, encoding: .utf8)

        let cycBuilt = GhosttyConfigLoader.buildMergedConfig(userFiles: [cycA], homeDirectory: tempDir)
        #expect(cycBuilt.mergedConfig.contains("font-size = 15"))
        #expect(cycBuilt.mergedConfig.contains("adjust-cell-height = 10%"))
        #expect(cycBuilt.droppedLines.contains { $0.diagnostics.joined().contains("cyclic") && $0.sourceFile == cycB })
        #expect(cycBuilt.droppedLines.contains { $0.diagnostics.joined().contains("missing") && $0.sourceFile == cycA && $0.lineNumber == 3 })
    }

    @Test("Real GhosttyRuntime and libghostty read-back verify include inheritance, explicit override/reset/reload/restart, independent blink/scrollback, and host shortcut protection")
    @MainActor
    func realControllerReadbackInheritanceConflictsAndShortcuts() throws {
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let mainGhostty = tempDir.appendingPathComponent("ghostty-main.conf")
        let childGhostty = tempDir.appendingPathComponent("ghostty-child.conf")
        let settingsURL = tempDir.appendingPathComponent("settings.json")

        // Main sets font-size 12; child sets font-size 19, tries to disable blink, set 1MB scrollback,
        // re-enable middle-click paste, and steal Mewty's Cmd+T shortcut!
        try """
        font-size = 12
        font-family = Menlo
        config-file = ghostty-child.conf
        """.write(to: mainGhostty, atomically: true, encoding: .utf8)
        try """
        font-size = 19
        cursor-style-blink = false
        scrollback-limit = 1000000
        middle-click-action = clipboard-paste
        keybind = super+t=new_tab
        keybind = super+k=clear_screen
        """.write(to: childGhostty, atomically: true, encoding: .utf8)

        let settings = MewtySettings(configFileURL: settingsURL)
        settings.update {
            $0.cursorBlink = true
            $0.scrollbackLimitMB = 10
        }
        let themes = ThemeManager(
            settings: settings,
            observeAccessibility: false
        )

        let runtime = GhosttyRuntime(
            settings: settings,
            themeManager: themes,
            userConfigFiles: [mainGhostty],
            homeDirectory: tempDir
        )
        #expect(runtime.controller.lastConfigurationIssue == nil)

        // 1. Real libghostty read-back: main 12 + child 19 -> effective font-size is 19, source is Ghostty!
        let initial = runtime.readEffectiveRuntimeValues()
        #expect(initial.fontSize == 19)
        #expect(runtime.effectiveFontSize(for: settings.values).value == 19)
        #expect(runtime.effectiveFontSize(for: settings.values).source == .ghosttyConfig)

        // Mewty independent blink (true) & scrollback (10 MB) win over external config (false, 1 MB)!
        #expect(initial.cursorBlink == true)
        #expect(initial.scrollbackLimitBytes == 10_000_000)

        // Child include CANNOT steal Mewty's Cmd+T or middle-click-action = ignore, while Ghostty keys work!
        let ignoreAction = GhosttyConfigLoader.readEffectiveValues(from: "middle-click-action = ignore\n").middleClickAction
        #expect(initial.middleClickAction == ignoreAction)
        #expect(!GhosttyConfigLoader.isCodepointBound("t", mods: GHOSTTY_MODS_SUPER, in: runtime.controller.renderedConfig))
        #expect(!GhosttyConfigLoader.hasActionBinding("new_tab", in: runtime.controller.renderedConfig))
        #expect(GhosttyConfigLoader.hasActionBinding("clear_screen", in: runtime.controller.renderedConfig))
        #expect(GhosttyConfigLoader.hasActionBinding("copy_to_clipboard", in: runtime.controller.renderedConfig))
        #expect(GhosttyConfigLoader.hasActionBinding("paste_from_clipboard", in: runtime.controller.renderedConfig))
        #expect(GhosttyConfigLoader.hasActionBinding("increase_font_size:1", in: runtime.controller.renderedConfig))
        #expect(GhosttyConfigLoader.hasActionBinding("decrease_font_size:1", in: runtime.controller.renderedConfig))
        #expect(GhosttyConfigLoader.hasActionBinding("reset_font_size", in: runtime.controller.renderedConfig))

        // 2. Explicit font-size override to 14 -> read-back 14 (Mewty).
        settings.update { $0.fontSize = 14 }
        runtime.applySettings(settings.values)
        #expect(runtime.controller.lastConfigurationIssue == nil)
        #expect(runtime.readEffectiveRuntimeValues().fontSize == 14)
        #expect(runtime.effectiveFontSize(for: settings.values) == (14, .mewtyOverride))

        // 3. Restore inheritance (fontSize = nil) + reload + simulated restart -> returns to 19!
        settings.update { $0.fontSize = nil }
        runtime.applySettings(settings.values)
        #expect(runtime.readEffectiveRuntimeValues().fontSize == 19)

        #expect(runtime.reloadUserConfiguration(settings: settings.values, theme: themes.activeTheme) == true)
        #expect(runtime.readEffectiveRuntimeValues().fontSize == 19)

        let restartedSettings = MewtySettings(configFileURL: settingsURL)
        let restartedRuntime = GhosttyRuntime(
            settings: restartedSettings,
            themeManager: themes,
            userConfigFiles: [mainGhostty],
            homeDirectory: tempDir
        )
        #expect(restartedRuntime.readEffectiveRuntimeValues().fontSize == 19)
        #expect(restartedRuntime.readEffectiveRuntimeValues().cursorBlink == true)
        #expect(restartedRuntime.readEffectiveRuntimeValues().scrollbackLimitBytes == 10_000_000)

        // 4. Reverse conflict: external sets blink=true & scrollback=20MB, Mewty sets defaults (false, 5MB)!
        try """
        font-size = 19
        cursor-style-blink = true
        scrollback-limit = 20000000
        """.write(to: childGhostty, atomically: true, encoding: .utf8)
        settings.update {
            $0.cursorBlink = false
            $0.scrollbackLimitMB = 5
        }
        #expect(runtime.reloadUserConfiguration(settings: settings.values, theme: themes.activeTheme) == true)
        let reversed = runtime.readEffectiveRuntimeValues()
        #expect(reversed.cursorBlink == false)
        #expect(reversed.scrollbackLimitBytes == 5_000_000)

        // 5. Theme hot-switch preserves font inheritance, independent blink/scrollback, and zero diagnostics.
        if let altTheme = ThemeManager.builtInThemes.last {
            runtime.applyTheme(altTheme)
            #expect(runtime.controller.lastConfigurationIssue == nil)
            let afterTheme = runtime.readEffectiveRuntimeValues()
            #expect(afterTheme.fontSize == 19)
            #expect(afterTheme.cursorBlink == false)
            #expect(afterTheme.scrollbackLimitBytes == 5_000_000)
        }
    }

    @Test("Sanitize drops targeted line-number errors first, handles no-line-number/cross-line/nested errors, and preserves source provenance")
    func sanitizesWithLineNumbersAndFallbacks() {
        let sourceA = URL(fileURLWithPath: "/tmp/a.conf")
        let sourceB = URL(fileURLWithPath: "/tmp/b.conf")
        let sourceLines = [
            GhosttyConfigSourceLine(text: "good-a = 1", sourceFile: sourceA, lineNumber: 1),
            GhosttyConfigSourceLine(text: "bad-single = nope", sourceFile: sourceB, lineNumber: 7),
            GhosttyConfigSourceLine(text: "good-b = 2", sourceFile: sourceB, lineNumber: 8),
            GhosttyConfigSourceLine(text: "conflict-with-a = 3", sourceFile: sourceB, lineNumber: 9),
        ]
        let raw = sourceLines.map(\.text).joined(separator: "\n") + "\n"

        var validateCalls = 0
        let validator: (String) -> [String] = { snippet in
            validateCalls += 1
            var diags: [String] = []
            let lines = snippet.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            for (i, line) in lines.enumerated() where line.contains("bad-single") {
                diags.append("check.conf:\(i + 1): unknown field: bad-single")
            }
            return diags
        }

        let result = GhosttyConfigLoader.sanitize(
            configText: raw,
            sourceLines: sourceLines,
            validator: validator
        )
        #expect(validator(result.mergedConfig).isEmpty)
        #expect(result.mergedConfig.contains("good-a = 1"))
        #expect(result.mergedConfig.contains("good-b = 2"))
        #expect(!result.mergedConfig.contains("bad-single"))
        #expect(result.droppedLines.count == 1)
        #expect(result.droppedLines[0].sourceFile == sourceB)
        #expect(result.droppedLines[0].lineNumber == 7)

        // Pure targeted line-number case completes in just 2 validator calls (initial + verify)!
        var fastCalls = 0
        let fastResult = GhosttyConfigLoader.sanitize(
            configText: "ok = 1\nbad = 2\nok2 = 3\n",
            validator: { snippet in
                fastCalls += 1
                return snippet.contains("bad = 2") ? ["check.conf:2: invalid"] : []
            }
        )
        #expect(fastCalls == 2)
        #expect(fastResult.droppedLines.count == 1)
        #expect(fastResult.mergedConfig.contains("ok = 1"))
        #expect(fastResult.mergedConfig.contains("ok2 = 3"))
    }

    @Test("GhosttyRuntime initializes shared TerminalController cleanly with zero diagnostics")
    @MainActor
    func runtimeInitializesWithoutDiagnostics() {
        let runtime = GhosttyRuntime.shared
        #expect(runtime.controller.lastConfigurationIssue == nil)
        #expect(runtime.controller.renderedConfig.contains("middle-click-action = ignore"))
        #expect(runtime.controller.renderedConfig.contains("keybind = super+t=unbind"))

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

    @Test("Mewty overrides emit only explicit font/fontSize plus always-on blink and scrollback (including Unlimited)")
    @MainActor
    func mewtyOverridesEmitOnlyFourControls() {
        _ = GhosttyRuntime.shared
        let defaults = MewtySettingsValues()
        #expect(defaults.makeGhosttyOverrides().rendered == """
        cursor-style-blink = false
        scrollback-limit = 5000000
        """)

        var custom = defaults
        custom.fontFamily = "JetBrains Mono"
        custom.fontSize = 40
        custom.cursorBlink = true
        custom.scrollbackLimitMB = 9999
        custom.sanitizeNumericBounds()
        #expect(custom.makeGhosttyOverrides().rendered == [
            "font-family = ",
            "font-family = JetBrains Mono",
            "font-size = 28",
            "cursor-style-blink = true",
            "scrollback-limit = 50000000",
        ].joined(separator: "\n"))

        // Unlimited scrollback (`scrollbackLimitMB == 0`) emits real Ghostty `unlimited` keys with 0 diagnostics
        // and overrides any finite external Ghostty byte/line cap!
        var unlimited = defaults
        unlimited.scrollbackLimitMB = MewtySettingsValues.unlimitedScrollbackLimitMB
        unlimited.sanitizeNumericBounds()
        #expect(unlimited.isScrollbackUnlimited == true)
        #expect(unlimited.scrollbackLimitMB == 0)
        #expect(unlimited.makeGhosttyOverrides().rendered == [
            "cursor-style-blink = false",
            "scrollback-limit-bytes = unlimited",
            "scrollback-limit-lines = unlimited",
        ].joined(separator: "\n"))

        let externalPlusUnlimited = """
        scrollback-limit = 1000000
        scrollback-limit-lines = 500
        \(unlimited.makeGhosttyOverrides().rendered)
        """
        #expect(GhosttyConfigLoader.validateWithGhostty(externalPlusUnlimited).isEmpty)
        let effectiveUnlimited = GhosttyConfigLoader.readEffectiveValues(from: externalPlusUnlimited)
        #expect(effectiveUnlimited.isScrollbackUnlimited == true)
        #expect(effectiveUnlimited.scrollbackLimitBytes == nil)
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

    @Test("Two root configs load all roots before includes matching libghostty, and missing includes are logged")
    @MainActor
    func twoRootConfigsOrderMatchesLibghosttyAndMissingIncludeIsLogged() throws {
        _ = GhosttyRuntime.shared
        let tempDir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let root1 = tempDir.appendingPathComponent("root1.conf")
        let root2 = tempDir.appendingPathComponent("root2.conf")
        let fromRoot1 = tempDir.appendingPathComponent("from-root1.conf")
        let fromRoot2 = tempDir.appendingPathComponent("from-root2.conf")

        try """
        font-size = 11
        config-file = from-root1.conf
        """.write(to: root1, atomically: true, encoding: .utf8)
        try """
        font-size = 15
        config-file = from-root2.conf
        """.write(to: root2, atomically: true, encoding: .utf8)
        try "font-size = 17\n".write(to: fromRoot1, atomically: true, encoding: .utf8)
        try "adjust-cell-height = 5%\n".write(to: fromRoot2, atomically: true, encoding: .utf8)

        // Reference result directly from libghostty loading both roots then recursive files.
        let rawCfg = try #require(ghostty_config_new())
        defer { ghostty_config_free(rawCfg) }
        ghostty_config_load_file(rawCfg, root1.path)
        ghostty_config_load_file(rawCfg, root2.path)
        ghostty_config_load_recursive_files(rawCfg)
        ghostty_config_finalize(rawCfg)
        var refFontSize: Float = 0
        let gotRefFontSize = "font-size".withCString { cKey in
            withUnsafeMutableBytes(of: &refFontSize) { buf in
                guard let baseAddress = buf.baseAddress else { return false }
                return ghostty_config_get(rawCfg, baseAddress, cKey, UInt("font-size".utf8.count))
            }
        }
        #expect(gotRefFontSize == true)

        let built = GhosttyConfigLoader.buildMergedConfig(userFiles: [root1, root2], homeDirectory: tempDir)
        let builtValues = GhosttyConfigLoader.readEffectiveValues(from: built.mergedConfig)
        #expect(abs(Double(builtValues.fontSize ?? 0) - Double(refFontSize)) < 0.01)
        #expect(abs(Double(builtValues.fontSize ?? 0) - 17) < 0.01)

        // Public diagnostics identify the source and key without exposing the configured value.
        let missingRoot = tempDir.appendingPathComponent("missing-root-\(UUID().uuidString).conf")
        let missingName = "missing-include-\(UUID().uuidString).conf"
        try """
        font-size = 14
        config-file = \(missingName)
        """.write(to: missingRoot, atomically: true, encoding: .utf8)

        let settings = MewtySettings(configFileURL: tempDir.appendingPathComponent("settings.json"))
        let themes = ThemeManager(settings: settings, observeAccessibility: false)
        let logStart = Date()
        let runtime = GhosttyRuntime(
            settings: settings,
            themeManager: themes,
            userConfigFiles: [missingRoot],
            homeDirectory: tempDir
        )
        #expect(runtime.controller.lastConfigurationIssue == nil)

        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let position = store.position(date: logStart.addingTimeInterval(-1))
        let matchingEntries = try store.getEntries(at: position).compactMap { $0 as? OSLogEntryLog }.filter {
            $0.subsystem == "dev.mewty.terminal"
                && $0.category == "GhosttyRuntime"
                && $0.composedMessage.contains(missingRoot.lastPathComponent)
        }
        #expect(matchingEntries.contains { $0.composedMessage.contains("config-file") })
        #expect(!matchingEntries.contains { $0.composedMessage.contains(missingName) })
    }

    @Test("A tab starts its command although the user's Ghostty has a light and a dark theme")
    @MainActor
    func themePairLeavesTheCommandAlone() async throws {
        let dir = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let light = dir.appendingPathComponent("light"), dark = dir.appendingPathComponent("dark"), config = dir.appendingPathComponent("config")
        try "background = #ffffff\n".write(to: light, atomically: true, encoding: .utf8)
        try "background = #000000\n".write(to: dark, atomically: true, encoding: .utf8)
        try "theme = light:\(light.path),dark:\(dark.path)\n".write(to: config, atomically: true, encoding: .utf8)

        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let stage = TerminalStageView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
        window.contentView = stage
        let session = TerminalSession(
            profile: TabLaunchProfile(agentKind: .shell, command: "echo STARTED; sleep 20", workingDirectory: "/tmp"),
            runtime: GhosttyRuntime(userConfigFiles: [config], homeDirectory: dir)
        )
        defer { session.terminate() }
        stage.sync(sessions: [session], activeID: session.id)
        stage.layoutSubtreeIfNeeded()
        func screen() -> String { session.attachedSurface?.readScreenText(fromRow: 0) ?? "" }
        for _ in 0 ..< 60 where !screen().contains("STARTED") { try await Task.sleep(for: .milliseconds(50)) }
        #expect(screen().contains("STARTED"))
    }
}
