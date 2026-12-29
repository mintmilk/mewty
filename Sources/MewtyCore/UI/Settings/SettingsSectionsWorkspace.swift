import AppKit
import Foundation

// MARK: - In-Place Async Binder for Settings -> Agents (Read-Only, Zero MainActor Stat Stalls)

@MainActor
final class AgentsSectionBinder {
    struct AgentRowRefs {
        weak var expandableRow: SettingsExpandableRowView?
        weak var subtitleLabel: NSTextField?
        weak var statusPill: SettingsStatusPillView?
        weak var metadataList: SettingsMetadataListView?
    }

    struct DirectoryRowRefs {
        let agentKind: AgentKind
        let defaultPathDisplay: String
        let envVarName: String
        weak var input: TextInputView?
        weak var subtitleLabel: NSTextField?
        weak var clearButton: IconButton?
    }

    weak var defaultAgentSubtitleLabel: NSTextField?
    weak var notificationBannerSubtitleLabel: NSTextField?
    weak var notificationBannerStatusPill: SettingsStatusPillView?
    weak var notificationBannerActionButton: CapsuleButton?
    var agentRows: [AgentKind: AgentRowRefs] = [:]
    var directoryRows: [AgentKind: DirectoryRowRefs] = [:]
    var onIntegrationsApplied: (() -> Void)?

    private var inspectionGeneration: UInt64 = 0
    private var inspectionTask: Task<Void, Never>?

    deinit {
        inspectionTask?.cancel()
    }

    func cancelPendingInspection() {
        inspectionGeneration &+= 1
        inspectionTask?.cancel()
        inspectionTask = nil
    }

    /// Refreshes all agent CLI & directory readiness indicators asynchronously off `@MainActor`.
    func refreshInPlaceAsync(
        settings values: MewtySettingsValues,
        notificationAuthState: NotificationAuthorizationState? = nil
    ) {
        if let notificationAuthState {
            refreshNotificationPermissionInPlace(authState: notificationAuthState)
        }

        refreshDirectorySubtitles(values: values)

        inspectionGeneration &+= 1
        let generation = inspectionGeneration
        inspectionTask?.cancel()
        inspectionTask = Task { @MainActor [weak self] in
            let integrations = await Task.detached(priority: .utility) {
                AgentIntegrationDescriptor.inspectAll(settings: values)
            }.value
            guard !Task.isCancelled,
                  let self,
                  self.inspectionGeneration == generation
            else { return }
            self.inspectionTask = nil
            self.applyIntegrations(integrations, values: values)
        }
    }

    func applyIntegrations(_ integrations: [AgentIntegrationSnapshot], values: MewtySettingsValues) {
        if let defaultAgentSubtitleLabel {
            let selectedKind = values.resolvedDefaultAgent
            let selectedSnapshot = integrations.first { $0.agentKind == selectedKind }
            defaultAgentSubtitleLabel.stringValue = Self.defaultAgentSubtitle(
                for: selectedKind,
                snapshot: selectedSnapshot
            )
        }

        for item in integrations {
            guard let refs = agentRows[item.agentKind] else { continue }
            let presentation = Self.presentation(for: item)
            refs.subtitleLabel?.stringValue = presentation.subtitle
            refs.statusPill?.update(text: item.statusBadgeText, tone: presentation.pillTone)
            let metadataRows = Self.metadataItems(for: item)
            if let metadataList = refs.metadataList {
                for (index, entry) in metadataRows.enumerated() {
                    metadataList.updateValue(entry.value, at: index)
                }
            }
            let extraHeaderSearchText = "\(item.cliName) \(item.statusBadgeText)"
            let extraDrawerSearchText = metadataRows
                .map { "\($0.key) \($0.value)" }
                .joined(separator: " ")
            refs.expandableRow?.updateSearchableText(
                subtitle: presentation.subtitle,
                extraHeader: extraHeaderSearchText,
                extraDrawer: extraDrawerSearchText
            )

            if let dirRefs = directoryRows[item.agentKind] {
                let rawValue: String = switch item.agentKind {
                case .claude: values.claudeConfigDir
                case .codex: values.codexHomeDir
                default: ""
                }
                dirRefs.subtitleLabel?.stringValue = Self.directorySubtitle(
                    rawValue: rawValue,
                    envVarName: dirRefs.envVarName,
                    defaultPathDisplay: dirRefs.defaultPathDisplay,
                    directoryExists: item.configDirectoryExists
                )
            }
        }
        onIntegrationsApplied?()
    }

    private func refreshDirectorySubtitles(values: MewtySettingsValues) {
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
                directoryExists: nil
            )
        }
    }

    func refreshNotificationPermissionInPlace(authState: NotificationAuthorizationState) {
        let presentation = Self.notificationPermissionPresentation(for: authState)
        notificationBannerSubtitleLabel?.stringValue = presentation.subtitle
        notificationBannerStatusPill?.update(text: presentation.badgeText, tone: presentation.pillTone)
        if let button = notificationBannerActionButton {
            if let buttonTitle = presentation.actionTitle {
                button.setTitle(buttonTitle)
                button.setStyle(presentation.actionStyle)
                button.isHidden = false
            } else {
                button.isHidden = true
            }
        }
    }

    static func notificationPermissionPresentation(
        for authState: NotificationAuthorizationState
    ) -> (
        subtitle: String,
        badgeText: String,
        pillTone: SettingsStatusPillTone,
        actionTitle: String?,
        actionStyle: CapsuleButton.Style
    ) {
        switch authState {
        case .authorized, .provisional:
            return (
                "Click a macOS notification banner to jump straight to the matching tab",
                "Allowed",
                .positive,
                "Send Test",
                .secondary
            )
        case .notDetermined:
            return (
                "Allow Mewty to display macOS notification banners when tabs need attention",
                "Not Enabled",
                .neutral,
                "Enable",
                .accent
            )
        case .denied:
            return (
                "Disabled in macOS System Settings — Dock bounce and sound fallback remain active",
                "Disabled",
                .warning,
                "System Settings",
                .secondary
            )
        case .unavailable:
            return (
                "Run from Mewty.app to enable macOS banners (Dock bounce and sound still work)",
                "App Bundle Required",
                .neutral,
                nil,
                .secondary
            )
        }
    }

    static func defaultAgentSubtitle(
        for _: AgentKind,
        snapshot: AgentIntegrationSnapshot?
    ) -> String {
        if let snapshot, !snapshot.isCLIInstalled {
            return "Used by Quick Agent Tab (⌘⇧T) · \"\(snapshot.cliName)\" not detected on PATH"
        }
        return "Used by Quick Agent Tab (⌘⇧T) and Starter Recipes"
    }

    static func presentation(
        for item: AgentIntegrationSnapshot
    ) -> (subtitle: String, pillTone: SettingsStatusPillTone) {
        switch item.integrationStatus {
        case .cliMissing:
            return ("CLI \"\(item.cliName)\" not detected on PATH · \(item.abbreviatedConfigDirectory)", .neutral)
        case .ready:
            return ("Automatic read-only transcript & status tracking · \(item.abbreviatedConfigDirectory)", .positive)
        case .basic:
            return ("Terminal status only (transcripts paused) · \(item.abbreviatedConfigDirectory)", .neutral)
        }
    }

    static func metadataItems(
        for item: AgentIntegrationSnapshot
    ) -> [(key: String, value: String, monospaced: Bool)] {
        let cliDisplay = item.abbreviatedCLIPath ?? "Not detected on PATH"
        let integrationSummary = item.autoDiscoverEnabled
            ? "Read-only (kqueue transcripts & terminal status)"
            : "Basic (terminal status only; transcripts paused)"

        switch item.agentKind {
        case .claude:
            return [
                (key: "CLI Binary", value: cliDisplay, monospaced: item.isCLIInstalled),
                (key: "Observation", value: integrationSummary, monospaced: false),
                (key: "Projects", value: "\(item.abbreviatedConfigDirectory)/projects", monospaced: true),
            ]
        case .codex, .pi:
            return [
                (key: "CLI Binary", value: cliDisplay, monospaced: item.isCLIInstalled),
                (key: "Observation", value: integrationSummary, monospaced: false),
                (key: "Sessions", value: "\(item.abbreviatedConfigDirectory)/sessions", monospaced: true),
            ]
        case .agy:
            return [
                (key: "CLI Binary", value: cliDisplay, monospaced: item.isCLIInstalled),
                (key: "Observation", value: integrationSummary, monospaced: false),
                (key: "Data Directory", value: item.abbreviatedConfigDirectory, monospaced: true),
            ]
        case .shell:
            return []
        }
    }

    static func directorySubtitle(
        rawValue: String,
        envVarName: String,
        defaultPathDisplay: String,
        directoryExists: Bool? = nil
    ) -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "Overrides \(envVarName) for new tabs and transcript discovery (default: \(defaultPathDisplay))"
        }
        let expanded = PathUtils.normalize(PathUtils.expandTilde(trimmed))
        if directoryExists == false {
            return "Directory not found on disk (\(envVarName))"
        }
        return "Using \(PathUtils.abbreviateHome(expanded)) (\(envVarName))"
    }
}

// MARK: - Workspace, Agents & Shortcuts/Advanced Settings Sections

@MainActor
extension SettingsWindowController {
    // 4. WORKSPACE (Sidebars + Tabs + External Editor + Recipes)
    func buildWorkspaceSection() {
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
                (
                    header: "Files & External Editor",
                    rows: [
                        formBuilder.makeCapsulePopUpRow(
                            title: "Preferred Editor",
                            subtitle: "Application launched when opening files or working directories",
                            options: ExternalEditorApp.allCases.map(\.displayTitle),
                            selectedIndex: ExternalEditorApp.allCases.firstIndex(of: v.externalEditor) ?? 0
                        ) { [weak self] idx in
                            self?.updateSettings { $0.externalEditor = ExternalEditorApp.allCases[idx] }
                        },
                        formBuilder.makeSegmentedRow(
                            title: "Clicking a File in Info Panel",
                            subtitle: "Action performed on single-click in the right sidebar file list",
                            options: ["Copy Path", "Editor", "Finder"],
                            selectedIndex: FileClickBehavior.allCases.firstIndex(of: v.clickFileBehavior) ?? 0
                        ) { [weak self] idx in
                            self?.updateSettings { $0.clickFileBehavior = FileClickBehavior.allCases[idx] }
                        },
                    ]
                ),
            ]
        )

        // Recipes / Workspace Snapshots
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

        let defaultAgentTitle = v.resolvedDefaultAgent.displayTitle
        formBuilder.addSubsectionHeading("Workspace Snapshots", to: detailStack, topGap: true)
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

    // 5. AGENTS (Pure Read-Only Observation — Never Modifies Original Agents)
    func buildAgentsSection() {
        let v = settings.values
        let agentKinds = AgentKind.codingAgents
        let binder = AgentsSectionBinder()
        binder.onIntegrationsApplied = { [weak self] in
            guard let self, !self.activeSearchQuery.isEmpty else { return }
            self.formBuilder.updateSearchHighlights(query: self.activeSearchQuery)
        }
        agentsSectionBinder = binder

        // Build lightweight placeholder snapshots immediately on `@MainActor` (zero stat calls),
        // then populate live CLI detection and directory checks off-MainActor via `binder.refreshInPlaceAsync`.
        let placeholderSnapshots = AgentIntegrationDescriptor.inspectAll(
            settings: v,
            checkDirectoryExists: false,
            cliLocator: { _ in nil }
        )

        if expandedAgentIntegrations == nil {
            var initialExpanded: Set<AgentKind> = []
            if !v.claudeConfigDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                initialExpanded.insert(.claude)
            }
            if !v.codexHomeDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                initialExpanded.insert(.codex)
            }
            expandedAgentIntegrations = initialExpanded
        }

        // 1. Workflow (Launch & Power)
        formBuilder.addSubsectionHeading("Workflow", to: detailStack)

        let selectedAgent = v.resolvedDefaultAgent
        let (defaultAgentRow, defaultAgentSubtitle) = formBuilder.makeSegmentedRowWithSubtitleRef(
            title: "Default Coding Agent",
            subtitle: AgentsSectionBinder.defaultAgentSubtitle(for: selectedAgent, snapshot: nil),
            options: agentKinds.map(\.displayTitle),
            selectedIndex: agentKinds.firstIndex(of: selectedAgent) ?? 0
        ) { [weak self] idx in
            guard let self else { return }
            self.updateSettings { $0.defaultAgent = agentKinds[idx].rawValue }
            self.agentsSectionBinder?.refreshInPlaceAsync(settings: self.settings.values)
        }
        binder.defaultAgentSubtitleLabel = defaultAgentSubtitle

        formBuilder.addCard(
            to: detailStack,
            groups: [
                (
                    header: "Launch",
                    rows: [defaultAgentRow]
                ),
                (
                    header: "Power",
                    rows: [
                        formBuilder.makeToggleRow(
                            title: "Prevent Sleep While Working",
                            subtitle: "Keep Mac awake automatically while any coding agent tab is working",
                            helpTooltip: "Holds a lightweight macOS idleSystemSleepDisabled activity assertion strictly while an agent tab is active.",
                            isOn: v.preventSleepWhileProcessing
                        ) { [weak self] on in
                            self?.updateSettings { $0.preventSleepWhileProcessing = on }
                        },
                    ]
                ),
            ]
        )

        // 2. Notifications (Triggers & Delivery)
        formBuilder.addSubsectionHeading("Notifications", to: detailStack, topGap: true)

        let authState = notificationCenter.authorizationState
        let notifPresentation = AgentsSectionBinder.notificationPermissionPresentation(for: authState)
        let notifPill = SettingsStatusPillView(
            text: notifPresentation.badgeText,
            tone: notifPresentation.pillTone,
            palette: palette
        )
        let notifActionButton = CapsuleButton(
            title: notifPresentation.actionTitle ?? "Enable",
            palette: palette,
            style: notifPresentation.actionStyle
        )
        notifActionButton.isHidden = (notifPresentation.actionTitle == nil)
        notifActionButton.onClick = { [weak self] in
            guard let self else { return }
            switch self.notificationCenter.authorizationState {
            case .authorized, .provisional:
                let playSound = self.settings.values.notificationSoundEnabled
                Task { @MainActor [weak self] in
                    _ = await self?.notificationCenter.sendTestNotification(playSound: playSound)
                }
            case .notDetermined:
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let next = await self.notificationCenter.requestAuthorization()
                    self.agentsSectionBinder?.refreshNotificationPermissionInPlace(authState: next)
                }
            case .denied:
                self.notificationCenter.openSystemNotificationSettings()
            case .unavailable:
                break
            }
        }

        let notifControls = NSStackView(views: [notifPill, notifActionButton])
        notifControls.orientation = .horizontal
        notifControls.alignment = .centerY
        notifControls.spacing = UISpacing.sm
        notifControls.translatesAutoresizingMaskIntoConstraints = false

        let (macOSBannerRow, macOSBannerSubtitle) = formBuilder.makeControlRowWithSubtitleRef(
            title: "macOS Banners",
            subtitle: notifPresentation.subtitle,
            control: notifControls
        )
        binder.notificationBannerSubtitleLabel = macOSBannerSubtitle
        binder.notificationBannerStatusPill = notifPill
        binder.notificationBannerActionButton = notifActionButton

        formBuilder.addCard(
            to: detailStack,
            groups: [
                (
                    header: "Triggers",
                    rows: [
                        formBuilder.makeToggleRow(
                            title: "Notify When Intervention Needed",
                            subtitle: "Alert when an unfocused agent requires input, approval, or reports an error",
                            isOn: v.notifyWhenWaitingInput
                        ) { [weak self] on in
                            guard let self else { return }
                            self.updateSettings { $0.notifyWhenWaitingInput = on }
                            if on {
                                self.notificationCenter.bootstrapIfNeeded()
                            }
                        },
                        formBuilder.makeToggleRow(
                            title: "Notify When Task Completes",
                            subtitle: "Notify when an unfocused coding agent finishes its current turn",
                            isOn: v.notifyWhenCompleted
                        ) { [weak self] on in
                            guard let self else { return }
                            self.updateSettings { $0.notifyWhenCompleted = on }
                            if on {
                                self.notificationCenter.bootstrapIfNeeded()
                            }
                        },
                    ]
                ),
                (
                    header: "Delivery",
                    rows: [
                        formBuilder.makeToggleRow(
                            title: "Play Sound",
                            subtitle: "Play a subtle alert sound with agent notifications",
                            isOn: v.notificationSoundEnabled
                        ) { [weak self] on in
                            self?.updateSettings { $0.notificationSoundEnabled = on }
                        },
                        formBuilder.makeToggleRow(
                            title: "Show Dock Badge",
                            subtitle: "Display the count of tabs needing attention on the Mewty Dock icon",
                            isOn: v.showDockBadge
                        ) { [weak self] on in
                            self?.updateSettings { $0.showDockBadge = on }
                        },
                        macOSBannerRow,
                    ]
                ),
            ]
        )

        // 3. Session Tracking
        formBuilder.addSubsectionHeading("Session Tracking", to: detailStack, topGap: true)
        formBuilder.addCard(
            to: detailStack,
            groups: [
                (
                    header: nil,
                    rows: [
                        formBuilder.makeToggleRow(
                            title: "Track Session Transcripts",
                            subtitle: "Read local agent logs incrementally via kqueue (zero polling, never modifies agent files)",
                            helpTooltip: "Watches local JSONL transcripts read-only to populate prompt history, subagent trees, and live status.",
                            isOn: v.autoDiscoverTranscriptPrompts
                        ) { [weak self] on in
                            guard let self else { return }
                            self.updateSettings { $0.autoDiscoverTranscriptPrompts = on }
                            self.agentsSectionBinder?.refreshInPlaceAsync(settings: self.settings.values)
                        },
                    ]
                ),
            ]
        )

        // 4. Agent Integrations (Uniform Read-Only Accordion)
        formBuilder.addSubsectionHeading("Agent Integrations", to: detailStack, topGap: true)
        let integrationRows: [NSView] = placeholderSnapshots.map { item in
            makeExpandableAgentIntegrationRow(for: item, settingsValues: v, binder: binder)
        }
        formBuilder.addCard(
            to: detailStack,
            groups: [
                (
                    header: nil,
                    rows: integrationRows
                ),
            ]
        )

        // Populate live CLI readiness & macOS notification permission off-MainActor.
        binder.refreshInPlaceAsync(settings: v)
        refreshNotificationAuthorizationAsync()
    }

    private func makeExpandableAgentIntegrationRow(
        for item: AgentIntegrationSnapshot,
        settingsValues: MewtySettingsValues,
        binder: AgentsSectionBinder
    ) -> SettingsExpandableRowView {
        let presentation = AgentsSectionBinder.presentation(for: item)
        let statusPill = SettingsStatusPillView(
            text: item.statusBadgeText,
            tone: presentation.pillTone,
            palette: palette
        )

        var drawerViews: [NSView] = []
        var drawerSearchableRows: [SettingsRowContainerView] = []

        switch item.agentKind {
        case .claude:
            let dirRow = makeAgentDirectoryRow(
                agentKind: .claude,
                title: "Config Directory",
                accessibilityLabel: "Claude Config Directory",
                envVarName: "CLAUDE_CONFIG_DIR",
                value: settingsValues.claudeConfigDir,
                placeholder: "~/.claude",
                pickerTitle: "Select Claude Config Directory",
                binder: binder
            ) { [weak self] nextValue in
                guard let self else { return }
                self.updateSettings { $0.claudeConfigDir = nextValue }
                self.agentsSectionBinder?.refreshInPlaceAsync(settings: self.settings.values)
            }
            drawerViews.append(dirRow)
            drawerSearchableRows.append(dirRow)

        case .codex:
            let dirRow = makeAgentDirectoryRow(
                agentKind: .codex,
                title: "Home Directory",
                accessibilityLabel: "Codex Home Directory",
                envVarName: "CODEX_HOME",
                value: settingsValues.codexHomeDir,
                placeholder: "~/.codex",
                pickerTitle: "Select Codex Home Directory",
                binder: binder
            ) { [weak self] nextValue in
                guard let self else { return }
                self.updateSettings { $0.codexHomeDir = nextValue }
                self.agentsSectionBinder?.refreshInPlaceAsync(settings: self.settings.values)
            }
            drawerViews.append(dirRow)
            drawerSearchableRows.append(dirRow)

        case .pi, .agy, .shell:
            break
        }

        let metadataEntries = AgentsSectionBinder.metadataItems(for: item)
        let metadataList = SettingsMetadataListView(
            items: metadataEntries,
            leadingInset: SettingsExpandableRowView.contentLeadingInset,
            palette: palette
        )
        drawerViews.append(metadataList)

        let extraHeaderSearchText = "\(item.cliName) \(item.statusBadgeText)"
        let extraDrawerSearchText = metadataEntries
            .map { "\($0.key) \($0.value)" }
            .joined(separator: " ")

        let isInitiallyExpanded = expandedAgentIntegrations?.contains(item.agentKind) ?? false
        let expandableRow = SettingsExpandableRowView(
            title: item.displayTitle,
            subtitle: presentation.subtitle,
            helpTooltip: nil,
            trailingControl: statusPill,
            drawerViews: drawerViews,
            drawerSearchableRows: drawerSearchableRows,
            extraHeaderSearchText: extraHeaderSearchText,
            extraDrawerSearchText: extraDrawerSearchText,
            initiallyExpanded: isInitiallyExpanded,
            palette: palette
        )
        expandableRow.onExpandedChange = { [weak self] expanded in
            guard let self else { return }
            var current = self.expandedAgentIntegrations ?? []
            if expanded {
                current.insert(item.agentKind)
            } else {
                current.remove(item.agentKind)
            }
            self.expandedAgentIntegrations = current
        }

        formBuilder.registerExpandableRow(expandableRow)
        binder.agentRows[item.agentKind] = AgentsSectionBinder.AgentRowRefs(
            expandableRow: expandableRow,
            subtitleLabel: expandableRow.subtitleLabel,
            statusPill: statusPill,
            metadataList: metadataList
        )
        return expandableRow
    }

    private func makeAgentDirectoryRow(
        agentKind: AgentKind,
        title: String,
        accessibilityLabel: String,
        envVarName: String,
        value: String,
        placeholder: String,
        pickerTitle: String,
        binder: AgentsSectionBinder,
        onCommit: @escaping (String) -> Void
    ) -> SettingsRowContainerView {
        let initialSubtitle = AgentsSectionBinder.directorySubtitle(
            rawValue: value,
            envVarName: envVarName,
            defaultPathDisplay: placeholder
        )

        let (controls, input, clearButton) = makeDirectoryPickerControl(
            value: value,
            placeholder: placeholder,
            accessibilityLabel: accessibilityLabel,
            pickerTitle: pickerTitle,
            onCommit: onCommit
        )

        let (row, subtitleLabel) = formBuilder.makeControlRowWithSubtitleRef(
            title: title,
            subtitle: initialSubtitle,
            control: controls,
            leadingInset: SettingsExpandableRowView.contentLeadingInset,
            extraSearchText: "\(accessibilityLabel) \(envVarName)",
            registerInFormBuilder: false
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
    /// shared across `Agents` custom directories and `Terminal → Custom Start Directory`.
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

    // 6. SHORTCUTS & ADVANCED
    func buildAdvancedSection() {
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

        let revealConfigBtn = CapsuleButton(title: "Reveal", palette: palette, style: .secondary)
        revealConfigBtn.onClick = { [weak self] in
            self?.actionCoordinator.revealSettingsFile()
        }

        let openThemesBtn = CapsuleButton(title: "Open Folder", palette: palette, style: .secondary)
        openThemesBtn.onClick = { [weak self] in
            self?.actionCoordinator.openThemesDirectory()
        }

        let resetBtn = CapsuleButton(title: "Reset Defaults", palette: palette, style: .destructive)
        resetBtn.onClick = { [weak self] in
            guard let self else { return }
            self.actionCoordinator.promptResetSettings(in: self.window) { [weak self] in
                if self?.window?.isVisible != true {
                    self?.rebuildCurrentSection()
                }
            }
        }

        let settingsDisplayPath = PathUtils.abbreviateHome(settings.configFileURL.path)
        let themesDirPath = PathUtils.abbreviateHome(themeManager.primaryUserThemesDirectory().path)

        var configRows: [NSView] = [
            formBuilder.makeControlRow(
                title: "Mewty Settings File",
                subtitle: settingsDisplayPath,
                control: revealConfigBtn
            ),
            formBuilder.makeControlRow(
                title: "Themes Directory",
                subtitle: "\(themesDirPath)/ (\(themeManager.themes.count) loaded · .mewtytheme)",
                control: openThemesBtn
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

        formBuilder.addSubsectionHeading("Files & Diagnostics", to: detailStack, topGap: true)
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
