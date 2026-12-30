import AppKit
import Testing
@testable import MewtyCore

@Suite("Settings Window")
@MainActor
final class SettingsWindowTests {
    private let directory: URL
    private let defaults = MemoryDefaults()
    private let settings: MewtySettings
    private let themes: ThemeManager

    init() throws {
        directory = try makeTemporaryDirectory()
        settings = MewtySettings(configFileURL: directory.appendingPathComponent("settings.json"))
        themes = ThemeManager(
            settings: settings,
            observeAccessibility: false
        )
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeController() -> SettingsWindowController {
        SettingsWindowController(settings: settings, themeManager: themes, userDefaults: defaults)
    }

    @Test("Ignoring idle agents is available only while close confirmation is enabled")
    func closeConfirmationDependency() throws {
        settings.update { $0.confirmBeforeClosingActiveTabs = false }
        let controller = makeController()
        defer { controller.close() }
        controller.selectSection(.general)
        let controls = views(of: NativeSettingsSwitch.self, in: try #require(controller.window?.contentView))
        let confirm = try #require(controls.first { $0.accessibilityLabel() == "Confirm Before Closing Active Tabs" })
        let ignore = try #require(controls.first { $0.accessibilityLabel() == "Ignore Idle Coding Agents" })
        #expect(!ignore.isEnabled)
        confirm.onToggle?(true)
        #expect(ignore.isEnabled)
        confirm.onToggle?(false)
        #expect(!ignore.isEnabled)
    }

    @Test("Choosing the nearest tick commits a nonstandard scrollback value")
    func nearestScrollbackTick() throws {
        settings.update { $0.scrollbackLimitMB = 7 }
        let controller = makeController()
        defer { controller.close() }
        controller.selectSection(.terminal)
        let content = try #require(controller.window?.contentView)
        let control = try #require(views(of: NativeSettingsSteppedSlider.self, in: content).first)
        #expect(control.valueLabel.stringValue == "7 MB")
        let slider = control.slider
        _ = slider.sendAction(slider.action, to: slider.target)
        #expect(control.valueLabel.stringValue == "5 MB")
        #expect(settings.values.scrollbackLimitMB == 5)
    }

    @Test("Uses native AppKit controls across sections and omits removed Files/Editor/Recipe settings")
    func nativeControlsAndRemovedFeatures() throws {
        let controller = makeController()
        defer { controller.close() }
        let contentView = try #require(controller.window?.contentView)

        // Sidebar uses native NSSearchField.
        #expect(!views(of: NSSearchField.self, in: contentView).isEmpty)

        // General uses native NSSwitch and has none of the removed Ghostty/Editor items.
        controller.selectSection(.general)
        let generalLabels = labels(in: contentView)
        #expect(!views(of: NSSwitch.self, in: contentView).isEmpty)
        #expect(generalLabels.contains("Quit When Last Window Closes"))
        #expect(!generalLabels.contains("Copy on Select"))
        #expect(!generalLabels.contains("Open With App"))

        // Terminal uses native NSTextField, NSPopUpButton, NSSlider, NSSegmentedControl,
        // and supports Unlimited scrollback on the rightmost slider tick.
        controller.selectSection(.terminal)
        let terminalLabels = labels(in: contentView)
        #expect(!views(of: NSTextField.self, in: contentView).isEmpty)
        #expect(!views(of: NSPopUpButton.self, in: contentView).isEmpty)
        let sliders = views(of: NativeSettingsSteppedSlider.self, in: contentView)
        #expect(!sliders.isEmpty)
        #expect(!views(of: NSSegmentedControl.self, in: contentView).isEmpty)
        #expect(terminalLabels.contains("Scrollback Limit"))
        #expect(!terminalLabels.contains("Shell Integration"))

        let scrollbackSlider = try #require(sliders.first)
        scrollbackSlider.slider.doubleValue = scrollbackSlider.slider.maxValue
        _ = scrollbackSlider.slider.sendAction(scrollbackSlider.slider.action, to: scrollbackSlider.slider.target)
        #expect(settings.values.scrollbackLimitMB == MewtySettingsValues.unlimitedScrollbackLimitMB)
        #expect(settings.values.isScrollbackUnlimited == true)
        #expect(scrollbackSlider.valueLabel.stringValue == "Unlimited")

        // Reset restores Mewty default (5 MB).
        let terminalReset = try #require(views(of: NSButton.self, in: contentView).first { $0.title == "Reset" && !$0.isHidden })
        terminalReset.performClick(nil)
        #expect(settings.values.scrollbackLimitMB == MewtySettingsValues.defaultScrollbackLimitMB)
        #expect(scrollbackSlider.valueLabel.stringValue == "5 MB")

        // Appearance offers Inherit Ghostty for font/fontSize and Reset (never Inherit) for cursorBlink.
        settings.update {
            $0.fontFamily = "Menlo"
            $0.fontSize = 16
            $0.cursorBlink = true
        }
        controller.selectSection(.appearance)
        let appearanceButtons = views(of: NSButton.self, in: contentView).filter { !$0.isHidden }
        #expect(appearanceButtons.filter { $0.title == "Inherit Ghostty" }.count == 2)
        #expect(appearanceButtons.contains { $0.title == "Reset" })

        // Workspace has NO Files & External Editor and NO Workspace Snapshots / Recipes!
        controller.selectSection(.workspace)
        let workspaceLabels = labels(in: contentView)
        #expect(workspaceLabels.contains("Show Left Tabs Rail on Launch"))
        #expect(!workspaceLabels.contains("Preferred Editor"))
        #expect(!workspaceLabels.contains("Clicking a File in Info Panel"))
        #expect(!workspaceLabels.contains("Workspace Snapshots"))
        #expect(!workspaceLabels.contains("Saved Recipes"))
        #expect(!workspaceLabels.contains("Save Current Tabs as Recipe"))
    }

    @Test("Choosing a theme updates Appearance in place using native two-option selector without rebuilding the page")
    func themeChoiceKeepsPage() throws {
        let controller = makeController()
        controller.window?.orderBack(nil)
        defer { controller.close() }
        controller.selectSection(.appearance)
        let previewBefore = try #require(controller.typographyPreviewView)
        let segmentBefore = try #require(controller.themeSegmentedControl)
        #expect(segmentBefore.segmentCount == 2)
        #expect(segmentBefore.label(forSegment: 0) == "One Dark")
        #expect(segmentBefore.label(forSegment: 1) == "Ink Mist")

        #expect(themes.selectTheme(named: "Ink Mist") == true)
        #expect(controller.typographyPreviewView === previewBefore)
        #expect(controller.themeSegmentedControl === segmentBefore)
        #expect(segmentBefore.selectedSegment == 1)
    }

    @Test("Minimized or hidden Settings defers rebuilds and immediately syncs theme & settings when restored from Dock")
    func minimizedRestoreSyncsThemeAndSettings() throws {
        let controller = makeController()
        let window = try #require(controller.window)
        defer { controller.close() }

        controller.selectSection(.general)
        // Window is NOT visible (equivalent to minimized/hidden) -> external updates must NOT rebuild.
        #expect(window.isVisible == false)
        let rebuildsBefore = controller.rebuildCount

        let altTheme = ThemeManager.inkMist
        #expect(themes.selectTheme(named: altTheme.name) == true)
        settings.update { $0.quitWhenLastWindowClosed = false }

        // Zero background rebuilds while hidden/minimized!
        #expect(controller.rebuildCount == rebuildsBefore)
        #expect(controller.lastAppliedTheme != altTheme)

        // Restoring from Dock (`windowDidDeminiaturize`) immediately applies theme & settings without pressing ⌘,.
        controller.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: window))
        #expect(controller.lastAppliedTheme == altTheme)
        #expect(controller.rebuildCount == rebuildsBefore + 1)

        let switches = views(of: NativeSettingsSwitch.self, in: try #require(window.contentView))
        let quitSwitch = try #require(switches.first { $0.accessibilityLabel() == "Quit When Last Window Closes" })
        #expect(quitSwitch.state == .off)

        // Closing and reopening also picks up subsequent changes cleanly.
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        settings.update { $0.quitWhenLastWindowClosed = true }
        controller.present(section: .general, relativeTo: nil)
        let reopenedSwitches = views(of: NativeSettingsSwitch.self, in: try #require(window.contentView))
        let reopenedQuit = try #require(reopenedSwitches.first { $0.accessibilityLabel() == "Quit When Last Window Closes" })
        #expect(reopenedQuit.state == .on)
    }

    @Test("The menu commands for closing also work here")
    func closeCommands() {
        let controller = makeController()
        defer { controller.close() }
        #expect(controller.responds(to: #selector(MainWindowController.closeActiveTab(_:))))
        #expect(controller.responds(to: #selector(MainWindowController.closeCurrentWindow(_:))))
    }

    @Test("The Agents page covers every agent and offers no hooks or starter recipe text")
    func agentsPage() throws {
        let controller = makeController()
        defer { controller.close() }
        controller.selectSection(.agents)
        let labels = labels(in: try #require(controller.window?.contentView))
        #expect(labels.contains("Workflow"))
        #expect(labels.contains("Notifications"))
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
        #expect(!labels.contains { $0.contains("Starter Recipes") })
    }

    @Test("An agent opens for a search and stays open when opened by hand")
    func agentRowsExpand() throws {
        let controller = makeController()
        defer { controller.close() }
        controller.selectSection(.agents)

        let binder = try #require(controller.agentsSectionBinder)
        #expect(binder.agentRows[.claude]?.expandableRow?.isExpanded == false)
        #expect(binder.agentRows[.pi]?.expandableRow?.isExpanded == false)
        #expect(binder.agentRows[.agy]?.expandableRow?.isExpanded == false)

        controller.applySidebarSearch("claude_config_dir")
        #expect(binder.agentRows[.claude]?.expandableRow?.isExpanded == true)
        controller.applySidebarSearch("")
        #expect(binder.agentRows[.claude]?.expandableRow?.isExpanded == false)

        binder.agentRows[.agy]?.expandableRow?.toggleExpanded()
        #expect(binder.agentRows[.agy]?.expandableRow?.isExpanded == true)
        controller.selectSection(.general)
        controller.selectSection(.agents)
        #expect(controller.agentsSectionBinder?.agentRows[.agy]?.expandableRow?.isExpanded == true)
    }

    @Test("A search also covers what was found out about an agent later")
    func searchFollowsInspection() throws {
        let controller = makeController()
        defer { controller.close() }
        controller.selectSection(.agents)
        let binder = try #require(controller.agentsSectionBinder)
        binder.cancelPendingInspection()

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

        let firstBinder = try #require(controller.agentsSectionBinder)
        controller.selectSection(.agents)
        #expect(controller.agentsSectionBinder === firstBinder)

        firstBinder.agentRows[.claude]?.expandableRow?.toggleExpanded()
        window.layoutIfNeeded()
        let inputs = views(of: NativeSettingsTextField.self, in: try #require(window.contentView))
        let input = try #require(inputs.first { $0.accessibilityLabel() == "Claude Config Directory" })

        type("/custom/claude", into: input)
        window.commitActiveTextEditor()
        #expect(settings.values.claudeConfigDir == "/custom/claude")
        #expect(controller.agentsSectionBinder === firstBinder)
        #expect(firstBinder.agentRows[.claude]?.expandableRow?.isExpanded == true)

        type("/other/claude", into: input)
        controller.windowWillClose(Notification(name: NSWindow.willCloseNotification, object: window))
        #expect(settings.values.claudeConfigDir == "/other/claude")
    }

    @Test("Settings right pane stays dark in both themes even when system appearance is light")
    func settingsRightPaneStaysDarkUnderLightSystemAppearance() throws {
        _ = NSApplication.shared
        let previousAppearance = NSApp.appearance
        NSApp.appearance = NSAppearance(named: .aqua)
        defer { NSApp.appearance = previousAppearance }

        let controller = makeController()
        defer { controller.close() }
        let detailContainer = try #require(controller.detailStack.enclosingScrollView?.superview)

        for theme in [ThemeManager.fallbackOneDark, ThemeManager.inkMist] {
            controller.applyTheme(theme)
            let cgColor = try #require(detailContainer.layer?.backgroundColor)
            let rgb = try #require(NSColor(cgColor: cgColor)?.usingColorSpace(.sRGB))
            #expect(rgb.brightnessComponent < 0.3)
        }
    }

    @Test("Settings window can shrink down to its 720 pt minimum width")
    func settingsWindowCanShrinkTo720Width() throws {
        let controller = makeController()
        defer { controller.close() }
        let window = try #require(controller.window)
        let rootView = try #require(window.contentView)

        window.setContentSize(NSSize(width: 720, height: 600))
        rootView.layoutSubtreeIfNeeded()
        #expect(window.contentLayoutRect.width <= 720.5)
        let preferredWidthConstraint = try #require(controller.detailStack.constraints.first {
            $0.firstAttribute == .width && $0.relation == .equal && abs($0.constant - 640) < 0.5
        })
        #expect(preferredWidthConstraint.priority.rawValue < NSLayoutConstraint.Priority.dragThatCannotResizeWindow.rawValue)
    }

    @Test("Settings sidebar aligns icons and titles in uniform columns clear of the highlight edge")
    func settingsSidebarAlignsIconsAndTitlesAwayFromEdge() throws {
        let controller = makeController()
        defer { controller.close() }
        let window = try #require(controller.window)
        let rootView = try #require(window.contentView)
        rootView.layoutSubtreeIfNeeded()

        let sidebarButtons = views(of: NativeSettingsSidebarButton.self, in: rootView)
        #expect(sidebarButtons.count == SettingsSection.allCases.count)
        let rects = try sidebarButtons.map { button -> (image: NSRect, title: NSRect) in
            let cell = try #require(button.cell as? NSButtonCell)
            return (cell.imageRect(forBounds: button.bounds), cell.titleRect(forBounds: button.bounds))
        }
        let iconMinXs = rects.map(\.image.minX)
        let iconMidXs = rects.map(\.image.midX)
        let titleMinXs = rects.map(\.title.minX)
        #expect((iconMinXs.min() ?? 0) >= 8)
        #expect((iconMidXs.max() ?? 0) - (iconMidXs.min() ?? 0) <= 1.0)
        #expect((titleMinXs.max() ?? 0) - (titleMinXs.min() ?? 0) <= 1.0)
        for pair in rects {
            #expect(pair.title.minX > pair.image.maxX)
        }
    }

    @Test("Ink Mist Settings vertical divider lies over the opaque detail container with no transparent gap")
    func inkMistSettingsDividerHasNoTransparentGap() throws {
        let controller = makeController()
        defer { controller.close() }
        let window = try #require(controller.window)
        let rootView = try #require(window.contentView)

        controller.applyTheme(ThemeManager.inkMist)
        rootView.layoutSubtreeIfNeeded()
        let detailContainer = try #require(controller.detailStack.enclosingScrollView?.superview)
        let divider = try #require(rootView.subviews.compactMap { $0 as? NSBox }.first { $0.boxType == .separator })
        let dividerRect = divider.alignmentRect(forFrame: divider.frame)

        #expect(detailContainer.frame.minX <= controller.sidebarBackdrop.frame.maxX + 0.01)
        #expect(dividerRect.minX >= detailContainer.frame.minX - 0.01)
        #expect(dividerRect.maxX <= detailContainer.frame.maxX + 0.01)
        let detailIdx = try #require(rootView.subviews.firstIndex { $0 === detailContainer })
        let dividerIdx = try #require(rootView.subviews.firstIndex { $0 === divider })
        #expect(dividerIdx > detailIdx)
    }

    @Test("The Agents page looks again at the disk when Settings comes back")
    func agentsPageRefreshesWhenSettingsComesBack() async throws {
        let claude = directory.appendingPathComponent("claude-home")
        settings.update { $0.claudeConfigDir = claude.path }
        let controller = makeController()
        defer { controller.close() }
        controller.selectSection(.agents)
        func subtitle() -> String { controller.agentsSectionBinder?.directoryRows[.claude]?.subtitleLabel?.stringValue ?? "" }
        for _ in 0 ..< 300 where !subtitle().contains("not found") { try await Task.sleep(for: .milliseconds(10)) }
        #expect(subtitle().contains("not found"))

        try FileManager.default.createDirectory(at: claude, withIntermediateDirectories: true)
        let applied = LockedFlag()
        controller.agentsSectionBinder?.onIntegrationsApplied = { applied.set() }
        controller.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification))
        for _ in 0 ..< 300 where !applied.isSet { try await Task.sleep(for: .milliseconds(10)) }
        #expect(applied.isSet)
        #expect(subtitle().contains(claude.path))
    }

    @Test("The dot of a neutral badge is light, although the system is")
    func neutralBadgeDotFollowsTheWindow() throws {
        let app = NSApplication.shared, previous = app.appearance
        app.appearance = NSAppearance(named: .aqua)
        defer { app.appearance = previous }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        defer { window.close() }
        let badge = NativeSettingsStatusBadge(text: "Not Installed", tone: .neutral)
        window.contentView?.addSubview(badge)
        func fill(_ layer: CALayer?) -> CGColor? { layer.flatMap { $0.backgroundColor ?? $0.sublayers?.lazy.compactMap { fill($0) }.first } }
        let dot = try #require(badge.subviews.first { $0 is StatusDotView })
        let color = try #require(fill(dot.layer).flatMap { NSColor(cgColor: $0)?.usingColorSpace(.sRGB) })
        #expect(color.redComponent > 0.8)
    }
}

@MainActor private final class LockedFlag {
    private(set) var isSet = false
    func set() { isSet = true }
}
