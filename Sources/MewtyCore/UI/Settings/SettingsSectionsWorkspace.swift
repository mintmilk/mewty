import AppKit
import Foundation

// MARK: - In-Place Async Binder for Settings -> Agents (Read-Only, Zero MainActor Stat Stalls)

@MainActor
final class AgentsSectionBinder {
    struct AgentRowRefs {
        weak var expandableRow: SettingsExpandableRowView?
        weak var subtitleLabel: NSTextField?
        weak var statusBadge: NativeSettingsStatusBadge?
        weak var metadataList: SettingsMetadataListView?
    }

    struct DirectoryRowRefs {
        let setting: WritableKeyPath<MewtySettingsValues, String>
        let defaultPathDisplay: String
        let envVarName: String
        weak var input: NativeSettingsTextField?
        weak var subtitleLabel: NSTextField?
        weak var clearButton: NativeSettingsButton?
    }

    weak var defaultAgentSubtitleLabel: NSTextField?
    weak var notificationBannerSubtitleLabel: NSTextField?
    weak var notificationBannerStatusBadge: NativeSettingsStatusBadge?
    weak var notificationBannerActionButton: NativeSettingsButton?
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
                AgentIntegrationSnapshot.inspectAll(settings: values)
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
            refs.statusBadge?.update(text: item.statusBadgeText, tone: presentation.tone)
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
                dirRefs.subtitleLabel?.stringValue = Self.directorySubtitle(
                    rawValue: values[keyPath: dirRefs.setting],
                    envVarName: dirRefs.envVarName,
                    defaultPathDisplay: dirRefs.defaultPathDisplay,
                    directoryExists: item.configDirectoryExists
                )
            }
        }
        onIntegrationsApplied?()
    }

    private func refreshDirectorySubtitles(values: MewtySettingsValues) {
        for refs in directoryRows.values {
            let rawValue = values[keyPath: refs.setting]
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
        notificationBannerStatusBadge?.update(text: presentation.badgeText, tone: presentation.tone)
        if let button = notificationBannerActionButton {
            if let buttonTitle = presentation.actionTitle {
                button.title = buttonTitle
                button.applyRole(presentation.actionRole)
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
        tone: SettingsStatusTone,
        actionTitle: String?,
        actionRole: NativeSettingsButton.Role
    ) {
        switch authState {
        case .authorized, .provisional:
            return (
                "Click a macOS notification banner to jump straight to the matching tab",
                "Allowed",
                .positive,
                "Send Test",
                .standard
            )
        case .notDetermined:
            return (
                "Allow Mewty to display macOS notification banners when tabs need attention",
                "Not Enabled",
                .neutral,
                "Enable",
                .primary
            )
        case .denied:
            return (
                "Disabled in macOS System Settings — Dock bounce and sound fallback remain active",
                "Disabled",
                .warning,
                "System Settings",
                .standard
            )
        case .unavailable:
            return (
                "Run from Mewty.app to enable macOS banners (Dock bounce and sound still work)",
                "App Bundle Required",
                .neutral,
                nil,
                .standard
            )
        }
    }

    static func defaultAgentSubtitle(
        for _: AgentKind,
        snapshot: AgentIntegrationSnapshot?
    ) -> String {
        if let snapshot, !snapshot.isCLIInstalled {
            return "Used by Quick Agent Tab (\(Shortcut.newDefaultAgentTab)) · \"\(snapshot.cliName)\" not detected on PATH"
        }
        return "Used by Quick Agent Tab (\(Shortcut.newDefaultAgentTab))"
    }

    static func presentation(
        for item: AgentIntegrationSnapshot
    ) -> (subtitle: String, tone: SettingsStatusTone) {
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

        let descriptor = item.agentKind.descriptor
        let sessions = [item.abbreviatedConfigDirectory, descriptor?.sessionsSubdirectory ?? ""]
            .filter { !$0.isEmpty }
            .joined(separator: "/")
        return [
            (key: "CLI Binary", value: cliDisplay, monospaced: item.isCLIInstalled),
            (key: "Observation", value: integrationSummary, monospaced: false),
            (key: descriptor?.sessionsTitle ?? "Sessions", value: sessions, monospaced: true),
        ]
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
    // 4. WORKSPACE (Sidebars + Tabs)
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
                            subtitle: "Start new windows with the conversation tabs rail visible (\(Shortcut.toggleSidebar))",
                            isOn: v.showSidebarOnLaunch
                        ) { [weak self] on in
                            self?.updateSettings { $0.showSidebarOnLaunch = on }
                        },
                        formBuilder.makeToggleRow(
                            title: "Show Right Details Panel on Launch",
                            subtitle: "Start new windows with Info & Prompts panel expanded (\(Shortcut.toggleDetailsPanel))",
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
                    ]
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

        let placeholderSnapshots = AgentIntegrationSnapshot.inspectAll(
            settings: v,
            checkDirectoryExists: false,
            cliLocator: { _ in nil }
        )

        if expandedAgentIntegrations == nil {
            expandedAgentIntegrations = Set(AgentKind.codingAgents.filter { kind in
                guard let override = kind.descriptor?.directoryOverride else { return false }
                return !v[keyPath: override.setting].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            })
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
        let notifBadge = NativeSettingsStatusBadge(
            text: notifPresentation.badgeText,
            tone: notifPresentation.tone
        )
        let notifActionButton = NativeSettingsButton(
            title: notifPresentation.actionTitle ?? "Enable",
            role: notifPresentation.actionRole,
            controlSize: .small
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

        let notifControls = NSStackView(views: [notifBadge, notifActionButton])
        notifControls.orientation = .horizontal
        notifControls.alignment = .centerY
        notifControls.spacing = 8
        notifControls.translatesAutoresizingMaskIntoConstraints = false

        let (macOSBannerRow, macOSBannerSubtitle) = formBuilder.makeControlRowWithSubtitleRef(
            title: "macOS Banners",
            subtitle: notifPresentation.subtitle,
            control: notifControls
        )
        binder.notificationBannerSubtitleLabel = macOSBannerSubtitle
        binder.notificationBannerStatusBadge = notifBadge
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

        binder.refreshInPlaceAsync(settings: v)
        refreshNotificationAuthorizationAsync()
    }

    private func makeExpandableAgentIntegrationRow(
        for item: AgentIntegrationSnapshot,
        settingsValues: MewtySettingsValues,
        binder: AgentsSectionBinder
    ) -> SettingsExpandableRowView {
        let presentation = AgentsSectionBinder.presentation(for: item)
        let statusBadge = NativeSettingsStatusBadge(
            text: item.statusBadgeText,
            tone: presentation.tone
        )

        var drawerViews: [NSView] = []
        var drawerSearchableRows: [NativeSettingsRowView] = []

        if let descriptor = item.agentKind.descriptor, let override = descriptor.directoryOverride {
            let setting = override.setting
            let dirRow = makeAgentDirectoryRow(
                agentKind: item.agentKind,
                override: override,
                value: settingsValues[keyPath: setting],
                placeholder: "~/\(descriptor.defaultDirectory)",
                binder: binder
            ) { [weak self] nextValue in
                guard let self else { return }
                self.updateSettings { $0[keyPath: setting] = nextValue }
                self.agentsSectionBinder?.refreshInPlaceAsync(settings: self.settings.values)
            }
            drawerViews.append(dirRow)
            drawerSearchableRows.append(dirRow)
        }

        let metadataEntries = AgentsSectionBinder.metadataItems(for: item)
        let metadataList = SettingsMetadataListView(
            items: metadataEntries,
            leadingInset: SettingsExpandableRowView.contentLeadingInset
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
            trailingControl: statusBadge,
            drawerViews: drawerViews,
            drawerSearchableRows: drawerSearchableRows,
            extraHeaderSearchText: extraHeaderSearchText,
            extraDrawerSearchText: extraDrawerSearchText,
            initiallyExpanded: isInitiallyExpanded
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
            statusBadge: statusBadge,
            metadataList: metadataList
        )
        return expandableRow
    }

    private func makeAgentDirectoryRow(
        agentKind: AgentKind,
        override: AgentDescriptor.DirectoryOverride,
        value: String,
        placeholder: String,
        binder: AgentsSectionBinder,
        onCommit: @escaping (String) -> Void
    ) -> NativeSettingsRowView {
        let initialSubtitle = AgentsSectionBinder.directorySubtitle(
            rawValue: value,
            envVarName: override.environmentVariable,
            defaultPathDisplay: placeholder
        )

        let (controls, input, clearButton) = makeDirectoryPickerControl(
            value: value,
            placeholder: placeholder,
            accessibilityLabel: override.fullTitle,
            pickerTitle: "Select \(override.fullTitle)",
            onCommit: onCommit
        )

        let (row, subtitleLabel) = formBuilder.makeControlRowWithSubtitleRef(
            title: override.title,
            subtitle: initialSubtitle,
            control: controls,
            leadingInset: SettingsExpandableRowView.contentLeadingInset,
            extraSearchText: "\(override.fullTitle) \(override.environmentVariable)",
            registerInFormBuilder: false
        )
        binder.directoryRows[agentKind] = AgentsSectionBinder.DirectoryRowRefs(
            setting: override.setting,
            defaultPathDisplay: placeholder,
            envVarName: override.environmentVariable,
            input: input,
            subtitleLabel: subtitleLabel,
            clearButton: clearButton
        )
        return row
    }

    /// Reusable native directory `NSTextField` + conditional Clear + Browse buttons
    /// shared across `Agents` custom directories and `Terminal -> Custom Start Directory`.
    func makeDirectoryPickerControl(
        value: String,
        placeholder: String,
        accessibilityLabel: String,
        pickerTitle: String,
        onCommit: @escaping (String) -> Void
    ) -> (container: NSView, input: NativeSettingsTextField, clearButton: NativeSettingsButton) {
        let clearButton = NativeSettingsButton(title: "Clear", controlSize: .small)
        clearButton.toolTip = "Reset to default (\(placeholder))"
        clearButton.setAccessibilityLabel("Reset \(accessibilityLabel) to default")
        clearButton.isHidden = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let input = NativeSettingsTextField(
            value: value,
            placeholder: placeholder,
            width: 172,
            accessibilityLabel: accessibilityLabel
        ) { nextValue in
            clearButton.isHidden = nextValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            onCommit(nextValue)
        }

        clearButton.onClick = { [weak input, weak clearButton] in
            clearButton?.isHidden = true
            input?.setValue("", notify: true)
        }

        let browseButton = NativeSettingsButton(title: "Choose…", controlSize: .small)
        browseButton.toolTip = "Choose directory…"
        browseButton.setAccessibilityLabel("Browse for \(accessibilityLabel)")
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
        controls.spacing = 6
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
                            control: KeycapGroupView(shortcut: entry.shortcut)
                        )
                    }
                )
            }
        )

        let revealConfigBtn = NativeSettingsButton(title: "Reveal", controlSize: .small) { [weak self] in
            self?.actionCoordinator.revealSettingsFile()
        }

        let resetBtn = NativeSettingsButton(
            title: "Reset Defaults",
            role: .destructive,
            controlSize: .small
        ) { [weak self] in
            guard let self else { return }
            self.actionCoordinator.promptResetSettings(in: self.window) { [weak self] in
                if self?.window?.isVisible != true {
                    self?.rebuildCurrentSection()
                }
            }
        }

        let settingsDisplayPath = PathUtils.abbreviateHome(settings.configFileURL.path)

        var configRows: [NSView] = [
            formBuilder.makeControlRow(
                title: "Mewty Settings File",
                subtitle: settingsDisplayPath,
                control: revealConfigBtn
            ),
        ]

        if let onReloadGhosttyConfig {
            let reloadConfigBtn = NativeSettingsButton(
                title: "Reload Now",
                controlSize: .small,
                onClick: onReloadGhosttyConfig
            )
            configRows.append(
                formBuilder.makeControlRow(
                    title: "Reload Configuration",
                    subtitle: "Hot-reload Ghostty config and Mewty settings (\(Shortcut.reloadConfiguration))",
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
