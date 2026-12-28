import AppKit
import Foundation

// MARK: - Agents, View, Recipes, Key Bindings & Advanced Settings Sections

@MainActor
extension SettingsWindowController {
    // 5. AGENTS
    func buildAgentsSection() {
        let v = settings.values
        let agentKinds = AgentKind.codingAgents
        let claudeSettingsURL = ClaudeHookInstaller.settingsURL(claudeConfigDir: v.claudeConfigDir)
        let isClaudeHooksInstalled = ClaudeHookInstaller.isInstalled(settingsURL: claudeSettingsURL)
        let displayClaudeSettingsPath = PathUtils.abbreviateHome(claudeSettingsURL.path)
        let socketActive = HookSocketServer.isListening()

        // 2-card live health summary strip
        let summaryStack = NSStackView()
        summaryStack.orientation = .horizontal
        summaryStack.distribution = .fillEqually
        summaryStack.spacing = 12
        summaryStack.translatesAutoresizingMaskIntoConstraints = false

        summaryStack.addArrangedSubview(formBuilder.makeMetricStatusCard(
            title: "Claude Code Hooks",
            statusText: isClaudeHooksInstalled ? "Connected" : "Not Installed",
            detailText: isClaudeHooksInstalled ? displayClaudeSettingsPath : "Install for instant status",
            isHealthy: isClaudeHooksInstalled
        ))
        summaryStack.addArrangedSubview(formBuilder.makeMetricStatusCard(
            title: "Local Event Socket",
            statusText: socketActive ? "Listening" : "Inactive",
            detailText: "AF_UNIX zero-polling IPC",
            isHealthy: socketActive
        ))
        detailStack.addArrangedSubview(summaryStack)
        summaryStack.widthAnchor.constraint(equalTo: detailStack.widthAnchor).isActive = true
        detailStack.setCustomSpacing(UISpacing.xl, after: summaryStack)

        let hookButton = CapsuleButton(
            title: isClaudeHooksInstalled ? "Uninstall Hooks" : "Install Hooks",
            palette: palette,
            style: isClaudeHooksInstalled ? .destructive : .accent
        )
        hookButton.onClick = { [weak self] in
            guard let self else { return }
            self.actionCoordinator.toggleClaudeHooks(in: self.window) { [weak self] in
                self?.rebuildCurrentSection()
            }
        }

        formBuilder.addSubsectionHeading("Coding Agents", to: detailStack)
        formBuilder.addCard(
            to: detailStack,
            groups: [
                (
                    header: "Status & Attention",
                    rows: [
                        formBuilder.makeSegmentedRow(
                            title: "Default Coding Agent",
                            subtitle: "Preferred agent CLI for quick agent tabs",
                            options: agentKinds.map { $0.displayName.capitalized },
                            selectedIndex: agentKinds.firstIndex(of: v.resolvedDefaultAgent) ?? 0
                        ) { [weak self] idx in
                            self?.updateSettings { $0.defaultAgent = agentKinds[idx].rawValue }
                        },
                        formBuilder.makeToggleRow(
                            title: "Prevent Sleep While Processing",
                            subtitle: "Keep Mac awake automatically while any coding agent tab is running",
                            helpTooltip: "Holds a lightweight macOS idleSystemSleepDisabled activity assertion strictly while an agent tab is active.",
                            isOn: v.preventSleepWhileProcessing
                        ) { [weak self] on in
                            self?.updateSettings { $0.preventSleepWhileProcessing = on }
                            self?.onRequestSettingsSync?()
                        },
                        formBuilder.makeToggleRow(
                            title: "Notify When Waiting for Input",
                            subtitle: "Play alert sound and bounce dock icon when a background agent needs approval",
                            isOn: v.notifyWhenWaitingInput
                        ) { [weak self] on in
                            self?.updateSettings { $0.notifyWhenWaitingInput = on }
                        },
                        formBuilder.makeToggleRow(
                            title: "Auto-Discover Agent Transcripts",
                            subtitle: "Tail local Claude / Codex / Pi / Agy JSONL transcripts via kqueue for the Prompts quick-jump panel",
                            isOn: v.autoDiscoverTranscriptPrompts
                        ) { [weak self] on in
                            self?.updateSettings { $0.autoDiscoverTranscriptPrompts = on }
                        },
                    ]
                ),
                (
                    header: "Hooks & Config Homes",
                    rows: [
                        formBuilder.makeControlRow(
                            title: "Claude Code Lifecycle Hooks",
                            subtitle: isClaudeHooksInstalled
                                ? "Installed in \(displayClaudeSettingsPath) for sub-millisecond state sync"
                                : "Install hooks in \(displayClaudeSettingsPath) for instant waiting_input, prompt history, and subagent updates",
                            control: hookButton
                        ),
                        formBuilder.makeControlRow(
                            title: "CLAUDE_CONFIG_DIR",
                            subtitle: "Optional custom configuration directory passed to new sessions",
                            control: TextInputView(
                                value: v.claudeConfigDir,
                                placeholder: "~/.claude",
                                width: 196,
                                palette: palette,
                                accessibilityLabel: "CLAUDE_CONFIG_DIR"
                            ) { [weak self] val in
                                self?.updateSettings { $0.claudeConfigDir = val }
                                self?.rebuildCurrentSection()
                            }
                        ),
                        formBuilder.makeControlRow(
                            title: "CODEX_HOME",
                            subtitle: "Optional custom Codex home directory passed to new sessions",
                            control: TextInputView(
                                value: v.codexHomeDir,
                                placeholder: "~/.codex",
                                width: 196,
                                palette: palette,
                                accessibilityLabel: "CODEX_HOME"
                            ) { [weak self] val in
                                self?.updateSettings { $0.codexHomeDir = val }
                            }
                        ),
                    ]
                ),
            ]
        )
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
        recipeStore.reload()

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
                self?.rebuildCurrentSection()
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
                let starter = MewtyRecipe(
                    name: "Agent + Shell",
                    tabs: [
                        RecipeTabItem(workingDirectory: cwd, agentKind: defaultAgent),
                        RecipeTabItem(workingDirectory: cwd, agentKind: .shell),
                    ]
                )
                self.onLaunchRecipe?(starter)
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
                    self?.recipeStore.deleteRecipe(id: recipe.id)
                    self?.rebuildCurrentSection()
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
                self?.rebuildCurrentSection()
            }
        }

        let socketPath = HookSocketServer.defaultSocketPath()
        let socketActive = HookSocketServer.isListening(at: socketPath)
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
