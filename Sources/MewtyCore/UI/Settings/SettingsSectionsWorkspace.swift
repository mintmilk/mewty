import AppKit
import Foundation

// MARK: - In-Place Binder for Settings -> Agents (Zero View Teardown on Edits/Toggles)

@MainActor
final class AgentsSectionBinder {
    struct AgentRowRefs {
        weak var expandableRow: SettingsExpandableRowView?
        weak var subtitleLabel: NSTextField?
        weak var statusPill: SettingsStatusPillView?
        weak var hookButton: CapsuleButton?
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

    weak var detailStack: NSStackView?
    weak var sessionTrackingCard: NSView?
    weak var socketOfflineBanner: NSView?
    weak var defaultAgentSubtitleLabel: NSTextField?
    weak var notificationBannerSubtitleLabel: NSTextField?
    weak var notificationBannerStatusPill: SettingsStatusPillView?
    weak var notificationBannerActionButton: CapsuleButton?
    var agentRows: [AgentKind: AgentRowRefs] = [:]
    var directoryRows: [AgentKind: DirectoryRowRefs] = [:]

    func refreshInPlace(
        settings values: MewtySettingsValues,
        notificationAuthState: NotificationAuthorizationState? = nil
    ) {
        let isSocketOnline = (HookSocketServer.activeListeningPath() != nil)
        socketOfflineBanner?.isHidden = isSocketOnline
        syncBannerSpacing(isSocketOnline: isSocketOnline)

        if let notificationAuthState {
            refreshNotificationPermissionInPlace(authState: notificationAuthState)
        }

        let integrations = AgentIntegrationDescriptor.inspectAll(settings: values)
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
            let presentation = Self.presentation(for: item, settingsValues: values)
            refs.subtitleLabel?.stringValue = presentation.subtitle
            refs.statusPill?.update(text: item.statusBadgeText, tone: presentation.pillTone)
            if let hookButton = refs.hookButton {
                hookButton.setTitle(item.hooksInstalled ? "Uninstall" : "Install Hooks")
                hookButton.setStyle(item.hooksInstalled ? .destructive : .accent)
            }
            if let metadataList = refs.metadataList {
                let rows = Self.metadataItems(for: item, settingsValues: values)
                for (index, entry) in rows.enumerated() {
                    metadataList.updateValue(entry.value, at: index)
                }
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

    func syncBannerSpacing(isSocketOnline: Bool) {
        guard let detailStack, let sessionTrackingCard else { return }
        if isSocketOnline {
            detailStack.setCustomSpacing(24, after: sessionTrackingCard)
        } else {
            detailStack.setCustomSpacing(UISpacing.md, after: sessionTrackingCard)
            if let socketOfflineBanner {
                detailStack.setCustomSpacing(24, after: socketOfflineBanner)
            }
        }
    }

    static func defaultAgentSubtitle(
        for agentKind: AgentKind,
        snapshot: AgentIntegrationSnapshot?
    ) -> String {
        if let snapshot, !snapshot.isCLIInstalled {
            return "Used by Quick Agent Tab (⌘⇧T) · \"\(snapshot.cliName)\" not detected on PATH"
        }
        return "Used by Quick Agent Tab (⌘⇧T) and Starter Recipes"
    }

    static func presentation(
        for item: AgentIntegrationSnapshot,
        settingsValues: MewtySettingsValues
    ) -> (subtitle: String, pillTone: SettingsStatusPillTone) {
        switch item.mechanism {
        case .lifecycleHooks:
            let claudeSettingsURL = ClaudeHookInstaller.settingsURL(claudeConfigDir: settingsValues.claudeConfigDir)
            let displaySettingsPath = PathUtils.abbreviateHome(claudeSettingsURL.path)
            switch item.integrationStatus {
            case .hooksActive:
                return ("Realtime hooks & transcript tracking · \(displaySettingsPath)", .positive)
            case .hooksOnly:
                return ("Realtime hooks active · transcript history paused · \(displaySettingsPath)", .positive)
            case .helperMissing:
                return ("mewty-hook helper not found (build Mewty.app to enable) · \(item.abbreviatedConfigDirectory)", .warning)
            case .cliMissing:
                return ("CLI \"\(item.cliName)\" not detected on PATH · \(item.abbreviatedConfigDirectory)", .neutral)
            case .ready:
                return ("Transcript tracking active · install hooks for instant status & approvals", .positive)
            case .basic:
                return ("Terminal detection only · install hooks or enable transcript tracking", .neutral)
            }

        case .zeroHookTelemetry:
            switch item.integrationStatus {
            case .cliMissing:
                return ("CLI \"\(item.cliName)\" not detected on PATH · \(item.abbreviatedConfigDirectory)", .neutral)
            case .ready:
                return ("Automatic transcript & status tracking · \(item.abbreviatedConfigDirectory)", .positive)
            case .basic:
                return ("Terminal status only (transcripts paused) · \(item.abbreviatedConfigDirectory)", .neutral)
            case .hooksActive, .hooksOnly, .helperMissing:
                return ("Automatic transcript & status tracking · \(item.abbreviatedConfigDirectory)", .positive)
            }
        }
    }

    static func metadataItems(
        for item: AgentIntegrationSnapshot,
        settingsValues: MewtySettingsValues
    ) -> [(key: String, value: String, monospaced: Bool)] {
        let cliDisplay = item.abbreviatedCLIPath ?? "Not detected on PATH"

        switch item.agentKind {
        case .claude:
            let settingsPath = PathUtils.abbreviateHome(
                ClaudeHookInstaller.settingsURL(claudeConfigDir: settingsValues.claudeConfigDir).path
            )
            let hooksDetail: String
            if item.hooksInstalled {
                hooksDetail = "\(settingsPath) · Installed"
            } else if !item.hookBinaryAvailable {
                hooksDetail = "\(settingsPath) · Helper missing"
            } else {
                hooksDetail = "\(settingsPath) · Not installed"
            }
            return [
                (key: "CLI Binary", value: cliDisplay, monospaced: item.isCLIInstalled),
                (key: "Hooks Config", value: hooksDetail, monospaced: true),
            ]

        case .codex:
            let integrationSummary = item.autoDiscoverEnabled
                ? "Automatic (transcripts & terminal status)"
                : "Basic (terminal status only; transcripts paused)"
            let sessionsDir = "\(item.abbreviatedConfigDirectory)/sessions"
            return [
                (key: "CLI Binary", value: cliDisplay, monospaced: item.isCLIInstalled),
                (key: "Integration", value: integrationSummary, monospaced: false),
                (key: "Sessions", value: sessionsDir, monospaced: true),
            ]

        case .pi:
            let integrationSummary = item.autoDiscoverEnabled
                ? "Automatic (no hook setup required)"
                : "Basic (terminal status only; transcripts paused)"
            let sessionsDir = "\(item.abbreviatedConfigDirectory)/sessions"
            return [
                (key: "CLI Binary", value: cliDisplay, monospaced: item.isCLIInstalled),
                (key: "Integration", value: integrationSummary, monospaced: false),
                (key: "Sessions", value: sessionsDir, monospaced: true),
            ]

        case .agy:
            let integrationSummary = item.autoDiscoverEnabled
                ? "Automatic (no hook setup required)"
                : "Basic (terminal status only; transcripts paused)"
            return [
                (key: "CLI Binary", value: cliDisplay, monospaced: item.isCLIInstalled),
                (key: "Integration", value: integrationSummary, monospaced: false),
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
        isClaude: Bool
    ) -> String {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if isClaude {
                return "Overrides \(envVarName) for new tabs and hook installation (default: \(defaultPathDisplay))"
            }
            return "Overrides \(envVarName) for new tabs and transcript discovery (default: \(defaultPathDisplay))"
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
        binder.detailStack = detailStack
        agentsSectionBinder = binder

        if expandedAgentIntegrations == nil {
            var initialExpanded: Set<AgentKind> = [.claude]
            if !v.codexHomeDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                initialExpanded.insert(.codex)
            }
            expandedAgentIntegrations = initialExpanded
        }

        // 1. Workflow (Launch & Power)
        formBuilder.addSubsectionHeading("Workflow", to: detailStack)

        let selectedAgent = v.resolvedDefaultAgent
        let selectedSnapshot = integrations.first { $0.agentKind == selectedAgent }
        let (defaultAgentRow, defaultAgentSubtitle) = formBuilder.makeSegmentedRowWithSubtitleRef(
            title: "Default Coding Agent",
            subtitle: AgentsSectionBinder.defaultAgentSubtitle(for: selectedAgent, snapshot: selectedSnapshot),
            options: agentKinds.map { $0.displayName.capitalized },
            selectedIndex: agentKinds.firstIndex(of: selectedAgent) ?? 0
        ) { [weak self] idx in
            guard let self else { return }
            self.updateSettings { $0.defaultAgent = agentKinds[idx].rawValue }
            self.agentsSectionBinder?.refreshInPlace(settings: self.settings.values)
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
                            self?.onRequestSettingsSync?()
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
                                self.notificationCenter.bootstrapIfNeeded(notificationsEnabled: true)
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
                                self.notificationCenter.bootstrapIfNeeded(notificationsEnabled: true)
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

        // Refresh macOS authorization status asynchronously without blocking section build.
        Task { @MainActor [weak self] in
            guard let self else { return }
            let refreshed = await self.notificationCenter.refreshAuthorizationState()
            self.agentsSectionBinder?.refreshNotificationPermissionInPlace(authState: refreshed)
        }

        // 2. Session Tracking (Unified Transcript Discovery & Hook Socket Health)
        formBuilder.addSubsectionHeading("Session Tracking", to: detailStack, topGap: true)
        formBuilder.addCard(
            to: detailStack,
            groups: [
                (
                    header: nil,
                    rows: [
                        formBuilder.makeToggleRow(
                            title: "Track Session Transcripts",
                            subtitle: "Read local agent logs to populate prompt history, subagent trees, and fallback status",
                            helpTooltip: "Watches local JSONL session transcripts incrementally via kqueue (zero polling) so prompt history and subagent trees work automatically even without hooks.",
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
        binder.sessionTrackingCard = detailStack.arrangedSubviews.last

        // Keep an inline offline notice mounted in context when the local IPC socket is offline
        // (hidden with zero layout footprint when healthy; raw socket diagnostics remain in Advanced).
        let isSocketOnline = (HookSocketServer.activeListeningPath() != nil)
        let notice = formBuilder.makeNoticeBanner(
            title: "Realtime Hook Socket Offline",
            message: "Claude lifecycle hooks are temporarily unavailable. Restart Mewty to re-bind the local socket; transcript tracking continues automatically.",
            tone: .warning
        )
        notice.isHidden = isSocketOnline
        binder.socketOfflineBanner = notice
        detailStack.addArrangedSubview(notice)
        notice.widthAnchor.constraint(equalTo: detailStack.widthAnchor).isActive = true

        // 3. Agent Integrations (Uniform Per-Agent Expandable Accordion)
        formBuilder.addSubsectionHeading("Agent Integrations", to: detailStack, topGap: true)
        binder.syncBannerSpacing(isSocketOnline: isSocketOnline)

        let integrationRows: [NSView] = integrations.map { item in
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
    }

    private func makeExpandableAgentIntegrationRow(
        for item: AgentIntegrationSnapshot,
        settingsValues: MewtySettingsValues,
        binder: AgentsSectionBinder
    ) -> SettingsExpandableRowView {
        let presentation = AgentsSectionBinder.presentation(for: item, settingsValues: settingsValues)
        let statusPill = SettingsStatusPillView(
            text: item.statusBadgeText,
            tone: presentation.pillTone,
            palette: palette
        )

        let trailingControl: NSView
        var hookButtonRef: CapsuleButton?
        let helpTooltip: String?

        switch item.mechanism {
        case .lifecycleHooks:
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
            hookButtonRef = hookButton

            let controls = NSStackView(views: [statusPill, hookButton])
            controls.orientation = .horizontal
            controls.alignment = .centerY
            controls.spacing = UISpacing.sm
            controls.translatesAutoresizingMaskIntoConstraints = false
            trailingControl = controls
            helpTooltip = "Claude Code hooks deliver sub-millisecond working, completed, approval, prompt, and subagent updates over Mewty's local Unix socket."

        case .zeroHookTelemetry:
            trailingControl = statusPill
            helpTooltip = nil
        }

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
                self.agentsSectionBinder?.refreshInPlace(settings: self.settings.values)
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
                self.agentsSectionBinder?.refreshInPlace(settings: self.settings.values)
            }
            drawerViews.append(dirRow)
            drawerSearchableRows.append(dirRow)

        case .pi, .agy, .shell:
            break
        }

        let metadataEntries = AgentsSectionBinder.metadataItems(for: item, settingsValues: settingsValues)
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

        let isInitiallyExpanded = expandedAgentIntegrations?.contains(item.agentKind) ?? (item.agentKind == .claude)
        let expandableRow = SettingsExpandableRowView(
            title: item.displayTitle,
            subtitle: presentation.subtitle,
            helpTooltip: helpTooltip,
            trailingControl: trailingControl,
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
            hookButton: hookButtonRef,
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
            defaultPathDisplay: placeholder,
            isClaude: agentKind == .claude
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
