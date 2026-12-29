import AppKit
import Foundation

// MARK: - In-Place Binder for Settings -> Agents (Zero View Teardown on Edits/Toggles)

@MainActor
final class AgentsSectionBinder {
    struct AgentRowRefs {
        weak var subtitleLabel: NSTextField?
        weak var statusPill: SettingsStatusPillView?
        weak var hookButton: CapsuleButton?
    }

    struct DirectoryRowRefs {
        let agentKind: AgentKind
        let defaultPathDisplay: String
        let envVarName: String
        weak var input: TextInputView?
        weak var subtitleLabel: NSTextField?
        weak var clearButton: IconButton?
    }

    weak var socketOfflineBanner: NSView?
    var agentRows: [AgentKind: AgentRowRefs] = [:]
    var directoryRows: [AgentKind: DirectoryRowRefs] = [:]

    func refreshInPlace(settings values: MewtySettingsValues) {
        socketOfflineBanner?.isHidden = (HookSocketServer.activeListeningPath() != nil)

        let integrations = AgentIntegrationDescriptor.inspectAll(settings: values)
        for item in integrations {
            guard let refs = agentRows[item.agentKind] else { continue }
            let presentation = Self.presentation(for: item, settingsValues: values)
            refs.subtitleLabel?.stringValue = presentation.subtitle
            refs.statusPill?.update(text: item.statusBadgeText, tone: presentation.pillTone)
            if let hookButton = refs.hookButton {
                hookButton.setTitle(item.hooksInstalled ? "Uninstall" : "Install Hooks")
                hookButton.setStyle(item.hooksInstalled ? .destructive : .accent)
            }
        }

        for (kind, refs) in directoryRows {
            let rawValue: String = switch kind {
            case .claude: values.claudeConfigDir
            case .codex: values.codexHomeDir
            default: ""
            }
            let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            refs.clearButton?.isHidden = trimmed.isEmpty
            refs.subtitleLabel?.stringValue = Self.directorySubtitle(
                rawValue: rawValue,
                envVarName: refs.envVarName,
                defaultPathDisplay: refs.defaultPathDisplay,
                isClaude: kind == .claude
            )
        }
    }

    static func presentation(
        for item: AgentIntegrationSnapshot,
        settingsValues: MewtySettingsValues
    ) -> (subtitle: String, pillTone: SettingsStatusPillTone) {
        let cliBadge = item.isCLIInstalled ? "CLI detected" : "CLI not on PATH"

        switch item.mechanism {
        case .lifecycleHooks:
            let claudeSettingsURL = ClaudeHookInstaller.settingsURL(claudeConfigDir: settingsValues.claudeConfigDir)
            let displayPath = PathUtils.abbreviateHome(claudeSettingsURL.path)
            if item.hooksInstalled {
                return ("Lifecycle hooks active in \(displayPath) · \(cliBadge)", .positive)
            } else if !item.hookBinaryAvailable {
                return ("mewty-hook helper not found (build Mewty.app to enable) · \(cliBadge)", .warning)
            } else {
                return ("Install hooks in \(displayPath) for instant status & subagent events · \(cliBadge)", .neutral)
            }

        case .zeroHookTelemetry:
            if !item.autoDiscoverEnabled {
                return ("OSC telemetry active; transcript discovery paused · \(item.abbreviatedConfigDirectory)", .neutral)
            }
            let tone: SettingsStatusPillTone = item.isCLIInstalled ? .positive : .neutral
            return ("Zero-hook kqueue transcripts & OSC telemetry · \(item.abbreviatedConfigDirectory) · \(cliBadge)", tone)
        }
    }

    static func directorySubtitle(
        rawValue: String,
        envVarName: String,
        defaultPathDisplay: String,
        isClaude: Bool
    ) -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "Overrides \(envVarName) for new sessions (default: \(defaultPathDisplay))"
        }
        let expanded = PathUtils.normalize(PathUtils.expandTilde(trimmed))
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir), isDir.boolValue {
            return "Using \(PathUtils.abbreviateHome(expanded)) (\(envVarName))"
        }
        if isClaude {
            return "Path not found on disk — will be created when installing hooks (\(envVarName))"
        }
        return "Directory not found on disk (\(envVarName))"
    }
}

// MARK: - Agents, View, Recipes, Key Bindings & Advanced Settings Sections

@MainActor
extension SettingsWindowController {
    // 5. AGENTS
    func buildAgentsSection() {
        let v = settings.values
        let agentKinds = AgentKind.codingAgents
        let integrations = AgentIntegrationDescriptor.inspectAll(settings: v)
        let binder = AgentsSectionBinder()
        agentsSectionBinder = binder

        // Keep an inline offline notice mounted only when the local IPC socket is offline
        // (hidden with zero layout footprint when healthy; diagnostics remain in Advanced).
        let notice = formBuilder.makeNoticeBanner(
            title: "Local Hook Socket Offline",
            message: "Instant lifecycle hooks are currently unavailable. Restart Mewty to re-bind the local IPC socket; kqueue transcript tracking continues automatically.",
            tone: .warning
        )
        notice.isHidden = (HookSocketServer.activeListeningPath() != nil)
        binder.socketOfflineBanner = notice
        detailStack.addArrangedSubview(notice)
        notice.widthAnchor.constraint(equalTo: detailStack.widthAnchor).isActive = true
        detailStack.setCustomSpacing(UISpacing.lg, after: notice)

        formBuilder.addSubsectionHeading("Behavior", to: detailStack)
        formBuilder.addCard(
            to: detailStack,
            groups: [
                (
                    header: "Defaults & Attention",
                    rows: [
                        formBuilder.makeSegmentedRow(
                            title: "Default Coding Agent",
                            subtitle: "Preferred agent CLI for quick agent tabs (⌘⇧T)",
                            options: agentKinds.map { $0.displayName.capitalized },
                            selectedIndex: agentKinds.firstIndex(of: v.resolvedDefaultAgent) ?? 0
                        ) { [weak self] idx in
                            self?.updateSettings { $0.defaultAgent = agentKinds[idx].rawValue }
                        },
                        formBuilder.makeToggleRow(
                            title: "Prevent Sleep While Working",
                            subtitle: "Keep Mac awake automatically while any coding agent tab is working",
                            helpTooltip: "Holds a lightweight macOS idleSystemSleepDisabled activity assertion strictly while an agent tab is active.",
                            isOn: v.preventSleepWhileProcessing
                        ) { [weak self] on in
                            self?.updateSettings { $0.preventSleepWhileProcessing = on }
                            self?.onRequestSettingsSync?()
                        },
                        formBuilder.makeToggleRow(
                            title: "Notify When Intervention Needed",
                            subtitle: "Play alert sound and bounce dock icon when a background agent requires input or approval",
                            isOn: v.notifyWhenWaitingInput
                        ) { [weak self] on in
                            self?.updateSettings { $0.notifyWhenWaitingInput = on }
                        },
                        formBuilder.makeToggleRow(
                            title: "Auto-Discover Session Transcripts",
                            subtitle: "Watch local JSONL transcripts via kqueue for prompt history and subagent trees",
                            isOn: v.autoDiscoverTranscriptPrompts
                        ) { [weak self] on in
                            guard let self else { return }
                            self.updateSettings { $0.autoDiscoverTranscriptPrompts = on }
                            self.agentsSectionBinder?.refreshInPlace(settings: self.settings.values)
                        },
                    ]
                ),
            ]
        )

        formBuilder.addSubsectionHeading("Integrations", to: detailStack, topGap: true)

        let integrationRows: [NSView] = integrations.map { item in
            makeAgentIntegrationRow(for: item, settingsValues: v, binder: binder)
        }

        formBuilder.addCard(
            to: detailStack,
            groups: [
                (
                    header: "Coding Agents",
                    rows: integrationRows
                ),
                (
                    header: "Custom Config Directories",
                    rows: [
                        makeAgentDirectoryRow(
                            agentKind: .claude,
                            title: "Claude Config Directory",
                            envVarName: "CLAUDE_CONFIG_DIR",
                            value: v.claudeConfigDir,
                            placeholder: "~/.claude",
                            pickerTitle: "Select Claude Config Directory",
                            binder: binder
                        ) { [weak self] nextValue in
                            guard let self else { return }
                            self.updateSettings { $0.claudeConfigDir = nextValue }
                            self.agentsSectionBinder?.refreshInPlace(settings: self.settings.values)
                        },
                        makeAgentDirectoryRow(
                            agentKind: .codex,
                            title: "Codex Home Directory",
                            envVarName: "CODEX_HOME",
                            value: v.codexHomeDir,
                            placeholder: "~/.codex",
                            pickerTitle: "Select Codex Home Directory",
                            binder: binder
                        ) { [weak self] nextValue in
                            guard let self else { return }
                            self.updateSettings { $0.codexHomeDir = nextValue }
                            self.agentsSectionBinder?.refreshInPlace(settings: self.settings.values)
                        },
                    ]
                ),
            ]
        )
    }

    private func makeAgentIntegrationRow(
        for item: AgentIntegrationSnapshot,
        settingsValues: MewtySettingsValues,
        binder: AgentsSectionBinder
    ) -> NSView {
        let presentation = AgentsSectionBinder.presentation(for: item, settingsValues: settingsValues)

        switch item.mechanism {
        case .lifecycleHooks:
            let statusPill = formBuilder.makeStatusPill(text: item.statusBadgeText, tone: presentation.pillTone)
            let hookButton = CapsuleButton(
                title: item.hooksInstalled ? "Uninstall" : "Install Hooks",
                palette: palette,
                style: item.hooksInstalled ? .destructive : .accent
            )
            hookButton.onClick = { [weak self] in
                guard let self else { return }
                self.actionCoordinator.toggleClaudeHooks(in: self.window) { [weak self] in
                    guard let self else { return }
                    self.agentsSectionBinder?.refreshInPlace(settings: self.settings.values)
                }
            }

            let controls = NSStackView(views: [statusPill, hookButton])
            controls.orientation = .horizontal
            controls.alignment = .centerY
            controls.spacing = UISpacing.sm
            controls.translatesAutoresizingMaskIntoConstraints = false

            let (row, subtitleLabel) = formBuilder.makeControlRowWithSubtitleRef(
                title: item.displayTitle,
                subtitle: presentation.subtitle,
                helpTooltip: "Claude Code hooks deliver sub-millisecond working, completed, intervention, prompt, and subagent updates over Mewty's local Unix socket.",
                control: controls
            )
            binder.agentRows[item.agentKind] = AgentsSectionBinder.AgentRowRefs(
                subtitleLabel: subtitleLabel,
                statusPill: statusPill,
                hookButton: hookButton
            )
            return row

        case .zeroHookTelemetry:
            let statusPill = formBuilder.makeStatusPill(text: item.statusBadgeText, tone: presentation.pillTone)
            let (row, subtitleLabel) = formBuilder.makeControlRowWithSubtitleRef(
                title: item.displayTitle,
                subtitle: presentation.subtitle,
                control: statusPill
            )
            binder.agentRows[item.agentKind] = AgentsSectionBinder.AgentRowRefs(
                subtitleLabel: subtitleLabel,
                statusPill: statusPill,
                hookButton: nil
            )
            return row
        }
    }

    private func makeAgentDirectoryRow(
        agentKind: AgentKind,
        title: String,
        envVarName: String,
        value: String,
        placeholder: String,
        pickerTitle: String,
        binder: AgentsSectionBinder,
        onCommit: @escaping (String) -> Void
    ) -> NSView {
        let initialSubtitle = AgentsSectionBinder.directorySubtitle(
            rawValue: value,
            envVarName: envVarName,
            defaultPathDisplay: placeholder,
            isClaude: agentKind == .claude
        )

        let (controls, input, clearButton) = makeDirectoryPickerControl(
            value: value,
            placeholder: placeholder,
            accessibilityLabel: title,
            pickerTitle: pickerTitle,
            onCommit: onCommit
        )

        let (row, subtitleLabel) = formBuilder.makeControlRowWithSubtitleRef(
            title: title,
            subtitle: initialSubtitle,
            control: controls
        )
        binder.directoryRows[agentKind] = AgentsSectionBinder.DirectoryRowRefs(
            agentKind: agentKind,
            defaultPathDisplay: placeholder,
            envVarName: envVarName,
            input: input,
            subtitleLabel: subtitleLabel,
            clearButton: clearButton
        )
        return row
    }

    /// Reusable recessed directory input + conditional Clear (`×`) + Browse (`folder`) control
    /// shared across `Agents` custom directories and `Shell → Custom Start Directory`.
    func makeDirectoryPickerControl(
        value: String,
        placeholder: String,
        accessibilityLabel: String,
        pickerTitle: String,
        onCommit: @escaping (String) -> Void
    ) -> (container: NSView, input: TextInputView, clearButton: IconButton) {
        let clearButton = IconButton(
            symbolName: "xmark",
            accessibilityDescription: "Reset \(accessibilityLabel) to default",
            palette: palette,
            symbolPointSize: 10.5,
            pillSize: 28,
            style: .capsule
        )
        clearButton.toolTip = "Reset to default (\(placeholder))"
        clearButton.isHidden = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let input = TextInputView(
            value: value,
            placeholder: placeholder,
            width: 172,
            palette: palette,
            accessibilityLabel: accessibilityLabel
        ) { nextValue in
            clearButton.isHidden = nextValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            onCommit(nextValue)
        }

        clearButton.onClick = { [weak input, weak clearButton] in
            clearButton?.isHidden = true
            input?.setValue("", notify: true)
        }

        let browseButton = IconButton(
            symbolName: "folder",
            accessibilityDescription: "Browse for \(accessibilityLabel)",
            palette: palette,
            symbolPointSize: 12,
            pillSize: 30,
            style: .capsule
        )
        browseButton.toolTip = "Choose directory…"
        browseButton.onClick = { [weak self, weak input, weak clearButton] in
            guard let self else { return }
            let current = input?.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let initial = current.isEmpty ? placeholder : current
            self.actionCoordinator.pickDirectory(
                title: pickerTitle,
                initialPath: initial,
                in: self.window
            ) { chosen in
                clearButton?.isHidden = chosen.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                input?.setValue(chosen, notify: true)
            }
        }

        let controls = NSStackView(views: [input, clearButton, browseButton])
        controls.orientation = .horizontal
        controls.alignment = .centerY
        controls.spacing = UISpacing.sm
        controls.translatesAutoresizingMaskIntoConstraints = false
        return (controls, input, clearButton)
    }

    // 6. VIEW
    func buildViewSection() {
        let v = settings.values
        let sidebarWidths: [Double] = [168, 176, 188, 200, 216, 228, 240]
        let detailsWidths: [Double] = [200, 220, 240, 260, 280, 300]

        formBuilder.addSubsectionHeading("Workspace Chrome", to: detailStack)
        formBuilder.addCard(
            to: detailStack,
            groups: [
                (
                    header: "Sidebars",
                    rows: [
                        formBuilder.makeToggleRow(
                            title: "Show Left Tabs Rail on Launch",
                            subtitle: "Start new windows with the conversation tabs rail visible (⌘\\)",
                            isOn: v.showSidebarOnLaunch
                        ) { [weak self] on in
                            self?.updateSettings { $0.showSidebarOnLaunch = on }
                        },
                        formBuilder.makeToggleRow(
                            title: "Show Right Details Panel on Launch",
                            subtitle: "Start new windows with Info & Prompts panel expanded (⌘⇧R)",
                            isOn: v.showDetailsPanelOnLaunch
                        ) { [weak self] on in
                            self?.updateSettings { $0.showDetailsPanelOnLaunch = on }
                        },
                        formBuilder.makeSliderRow(
                            title: "Left Sidebar Width",
                            subtitle: "Width of the collapsible conversation tabs rail",
                            values: sidebarWidths,
                            selectedValue: v.sidebarWidth,
                            formatValue: { "\(Int($0)) pt" }
                        ) { [weak self] val in
                            self?.updateSettings { $0.sidebarWidth = val }
                        },
                        formBuilder.makeSliderRow(
                            title: "Details Panel Width",
                            subtitle: "Width of the right-hand Info & Prompts inspector",
                            values: detailsWidths,
                            selectedValue: v.detailsPanelWidth,
                            formatValue: { "\(Int($0)) pt" }
                        ) { [weak self] val in
                            self?.updateSettings { $0.detailsPanelWidth = val }
                        },
                    ]
                ),
                (
                    header: "Tabs",
                    rows: [
                        formBuilder.makeToggleRow(
                            title: "Show Tab Shortcut Numbers",
                            subtitle: "Display 1–9 index badges on the right side of each tab row",
                            isOn: v.showTabShortcutNumbers
                        ) { [weak self] on in
                            self?.updateSettings { $0.showTabShortcutNumbers = on }
                        },
                        formBuilder.makeToggleRow(
                            title: "Programs Can Set the Title",
                            subtitle: "Allow shell programs (OSC 2) to override the Git project name in tabs (coding agent titles always sync)",
                            isOn: v.allowProgramsToSetTitle
                        ) { [weak self] on in
                            self?.updateSettings { $0.allowProgramsToSetTitle = on }
                        },
                        formBuilder.makeSegmentedRow(
                            title: "Status Indicator Style",
                            subtitle: "How running and waiting-for-input agents are highlighted in the tab rail",
                            options: ["Glow Dot", "Minimal", "Accent Bar"],
                            selectedIndex: TabStatusIndicatorStyle.allCases.firstIndex(of: v.statusIndicatorStyle) ?? 0
                        ) { [weak self] idx in
                            self?.updateSettings { $0.statusIndicatorStyle = TabStatusIndicatorStyle.allCases[idx] }
                        },
                    ]
                ),
            ]
        )
    }

    // 8. RECIPES
    func buildRecipesSection() {
        // Reload silently without posting `.mewtyRecipesDidChange` to avoid reentrant section rebuilds.
        recipeStore.reload(notify: false)

        let saveButton = CapsuleButton(title: "Save Snapshot", palette: palette, style: .accent)
        saveButton.onClick = { [weak self] in
            guard let self else { return }
            let snapshots = self.currentTabSnapshotsProvider()
            let defaultName = self.activeProjectNameProvider() ?? "Workspace"
            self.actionCoordinator.promptSaveRecipe(
                in: self.window,
                snapshots: snapshots,
                defaultName: defaultName
            ) { [weak self] in
                // `.mewtyRecipesDidChange` already rebuilds when visible; refresh offscreen only.
                if self?.window?.isVisible != true {
                    self?.rebuildCurrentSection()
                }
            }
        }

        let quickAgentPairButton = CapsuleButton(title: "Launch", palette: palette, style: .secondary)
        quickAgentPairButton.onClick = { [weak self] in
            guard let self else { return }
            let cwd = self.activeWorkingDirectoryProvider()
            let defaultAgent = self.settings.values.resolvedDefaultAgent
            if let onLaunchAgentPair = self.onLaunchAgentPair {
                onLaunchAgentPair(defaultAgent, cwd)
            } else {
                self.onLaunchRecipe?(MewtyRecipe.agentShellStarter(agent: defaultAgent, workingDirectory: cwd))
            }
        }

        formBuilder.addSubsectionHeading("Workspace Snapshots", to: detailStack)

        var savedRows: [NSView] = []
        if recipeStore.recipes.isEmpty {
            savedRows.append(formBuilder.makeEmptyStateRow(
                message: "No saved recipes yet — capture your current tabs above to relaunch anytime."
            ))
        } else {
            for recipe in recipeStore.recipes {
                let actionsStack = NSStackView()
                actionsStack.orientation = .horizontal
                actionsStack.alignment = .centerY
                actionsStack.spacing = 8
                actionsStack.translatesAutoresizingMaskIntoConstraints = false

                let launchBtn = CapsuleButton(title: "Launch", palette: palette, style: .secondary)
                launchBtn.onClick = { [weak self] in
                    self?.onLaunchRecipe?(recipe)
                }
                let deleteBtn = CapsuleButton(title: "Delete", palette: palette, style: .destructive)
                deleteBtn.onClick = { [weak self] in
                    guard let self else { return }
                    self.recipeStore.deleteRecipe(id: recipe.id)
                    if self.window?.isVisible != true {
                        self.rebuildCurrentSection()
                    }
                }
                actionsStack.addArrangedSubview(launchBtn)
                actionsStack.addArrangedSubview(deleteBtn)

                savedRows.append(
                    formBuilder.makeControlRow(
                        title: recipe.name,
                        subtitle: recipe.summary,
                        control: actionsStack
                    )
                )
            }
        }

        let defaultAgentTitle = settings.values.resolvedDefaultAgent.displayName.capitalized
        formBuilder.addCard(
            to: detailStack,
            groups: [
                (
                    header: "Quick Actions",
                    rows: [
                        formBuilder.makeControlRow(
                            title: "Save Current Tabs as Recipe",
                            subtitle: "Capture open tabs, working directories, and active coding agents",
                            control: saveButton
                        ),
                        formBuilder.makeControlRow(
                            title: "Quick Starter: \(defaultAgentTitle) + Shell",
                            subtitle: "Opens an agent tab alongside a shell tab in your active working directory",
                            control: quickAgentPairButton
                        ),
                    ]
                ),
                (
                    header: "Saved Recipes",
                    rows: savedRows
                ),
            ]
        )
    }

    // 9. KEY BINDINGS
    func buildKeyBindingsSection() {
        let groups = SettingsShortcutsRegistry.groups(settings: settings.values)

        formBuilder.addSubsectionHeading("Shortcuts", to: detailStack)
        formBuilder.addCard(
            to: detailStack,
            groups: groups.map { group in
                (
                    header: group.title,
                    rows: group.entries.map { entry in
                        formBuilder.makeControlRow(
                            title: entry.title,
                            subtitle: entry.subtitle,
                            control: KeycapGroupView(shortcut: entry.shortcut, palette: palette)
                        )
                    }
                )
            }
        )
    }

    // 10. ADVANCED
    func buildAdvancedSection() {
        let revealConfigBtn = CapsuleButton(title: "Reveal", palette: palette, style: .secondary)
        revealConfigBtn.onClick = { [weak self] in
            self?.actionCoordinator.revealSettingsFile()
        }

        let openThemesBtn = CapsuleButton(title: "Open Folder", palette: palette, style: .secondary)
        openThemesBtn.onClick = { [weak self] in
            self?.actionCoordinator.openThemesDirectory()
        }

        let clearHistoryBtn = CapsuleButton(title: "Clear", palette: palette, style: .destructive)
        clearHistoryBtn.onClick = { [weak self] in
            self?.actionCoordinator.clearLearnedCompletions()
        }

        let resetBtn = CapsuleButton(title: "Reset Defaults", palette: palette, style: .destructive)
        resetBtn.onClick = { [weak self] in
            guard let self else { return }
            self.actionCoordinator.promptResetSettings(in: self.window) { [weak self] in
                // `.mewtySettingsDidChange` already rebuilds when visible; refresh offscreen only.
                if self?.window?.isVisible != true {
                    self?.rebuildCurrentSection()
                }
            }
        }

        let activeSocketPath = HookSocketServer.activeListeningPath()
        let socketPath = activeSocketPath ?? HookSocketServer.defaultSocketPath()
        let socketActive = (activeSocketPath != nil)
        let settingsDisplayPath = PathUtils.abbreviateHome(settings.configFileURL.path)
        let themesDirPath = PathUtils.abbreviateHome(themeManager.primaryUserThemesDirectory().path)

        let (clearCompletionsRow, clearCompletionsSubtitle) = formBuilder.makeControlRowWithSubtitleRef(
            title: "Clear Learned Completions",
            subtitle: completionDB.statusSummary,
            control: clearHistoryBtn
        )
        advancedCompletionSubtitleLabel = clearCompletionsSubtitle

        var configRows: [NSView] = [
            formBuilder.makeControlRow(
                title: "Mewty Settings File",
                subtitle: settingsDisplayPath,
                control: revealConfigBtn
            ),
            formBuilder.makeControlRow(
                title: "Themes Directory",
                subtitle: "\(themesDirPath)/ (\(themeManager.themes.count) loaded · .mewtytheme & .ottytheme)",
                control: openThemesBtn
            ),
            formBuilder.makeControlRow(
                title: "Local Hook Socket",
                subtitle: socketPath,
                control: formBuilder.makeStatusPill(
                    text: socketActive ? "Listening" : "Offline",
                    active: socketActive
                )
            ),
        ]

        if let onReloadGhosttyConfig {
            let reloadConfigBtn = CapsuleButton(title: "Reload Now", palette: palette, style: .secondary)
            reloadConfigBtn.onClick = onReloadGhosttyConfig
            configRows.append(
                formBuilder.makeControlRow(
                    title: "Reload Configuration",
                    subtitle: "Hot-reload Ghostty config, Mewty settings, and user themes (⌘⇧,)",
                    control: reloadConfigBtn
                )
            )
        }

        formBuilder.addSubsectionHeading("Files & Diagnostics", to: detailStack)
        formBuilder.addCard(
            to: detailStack,
            groups: [
                (
                    header: "Configuration & Storage",
                    rows: configRows
                ),
                (
                    header: "Maintenance",
                    rows: [
                        clearCompletionsRow,
                        formBuilder.makeControlRow(
                            title: "Reset All Settings",
                            subtitle: "Restore default values across all settings categories",
                            control: resetBtn
                        ),
                    ]
                ),
            ]
        )
    }
}
