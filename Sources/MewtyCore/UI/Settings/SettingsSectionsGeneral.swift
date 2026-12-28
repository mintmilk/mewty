import AppKit
import Foundation

// MARK: - General, Shell, Controls & Editor Settings Sections

@MainActor
extension SettingsWindowController {
    // 1. GENERAL
    func buildGeneralSection() {
        let v = settings.values
        formBuilder.addSubsectionHeading("Application", to: detailStack)
        formBuilder.addCard(
            to: detailStack,
            groups: [
                (
                    header: "Startup & Closing",
                    rows: [
                        formBuilder.makeToggleRow(
                            title: "Quit When Last Window Closes",
                            subtitle: "Exit Mewty automatically after closing the final terminal window",
                            isOn: v.quitWhenLastWindowClosed
                        ) { [weak self] on in
                            self?.updateSettings { $0.quitWhenLastWindowClosed = on }
                        },
                        formBuilder.makeToggleRow(
                            title: "Confirm Before Closing Active Tabs",
                            subtitle: "Ask for confirmation when closing tabs, windows, or quitting with an active coding agent",
                            isOn: v.confirmBeforeClosingActiveTabs
                        ) { [weak self] on in
                            self?.updateSettings { $0.confirmBeforeClosingActiveTabs = on }
                        },
                        formBuilder.makeToggleRow(
                            title: "Ignore Idle Coding Agents",
                            subtitle: "Skip confirmation when Claude, Codex, Pi, or Agy is idle with no active subagents",
                            isOn: v.ignoreIdleAgentsOnClose
                        ) { [weak self] on in
                            self?.updateSettings { $0.ignoreIdleAgentsOnClose = on }
                        },
                    ]
                ),
                (
                    header: "External Tools",
                    rows: [
                        formBuilder.makeCapsulePopUpRow(
                            title: "Open With App",
                            subtitle: "Default app used by the Details Panel Open action",
                            options: ExternalEditorApp.allCases.map(\.displayTitle),
                            selectedIndex: ExternalEditorApp.allCases.firstIndex(of: v.externalEditor) ?? 0
                        ) { [weak self] idx in
                            self?.updateSettings { $0.externalEditor = ExternalEditorApp.allCases[idx] }
                        },
                    ]
                ),
            ]
        )
    }

    // 2. SHELL
    func buildShellSection() {
        let v = settings.values
        let scrollbackOptions: [Double] = [5, 10, 25, 50]

        let customDirRow = formBuilder.makeControlRow(
            title: "Custom Start Directory",
            subtitle: "Used when New Tab Working Directory is set to Custom Path",
            control: TextInputView(
                value: v.customWorkingDirectory,
                placeholder: "~/Developer",
                width: 196,
                palette: palette,
                accessibilityLabel: "Custom Start Directory"
            ) { [weak self] val in
                self?.updateSettings { $0.customWorkingDirectory = val }
            }
        )
        customStartDirectoryRow = customDirRow

        let startupRows: [NSView] = [
            formBuilder.makeControlRow(
                title: "Shell Program",
                subtitle: "Leave blank to use your login shell (\(TerminalSession.loginShellPath()))",
                control: TextInputView(
                    value: v.customShellPath,
                    placeholder: "/bin/zsh",
                    width: 196,
                    palette: palette,
                    accessibilityLabel: "Shell Program"
                ) { [weak self] val in
                    self?.updateSettings { $0.customShellPath = val }
                }
            ),
            formBuilder.makeCapsulePopUpRow(
                title: "New Tab Working Directory",
                subtitle: "Where newly opened tabs start",
                options: WorkingDirectoryInheritance.allCases.map(\.displayTitle),
                selectedIndex: WorkingDirectoryInheritance.allCases.firstIndex(of: v.workingDirectoryMode) ?? 0
            ) { [weak self] idx in
                self?.updateSettings { $0.workingDirectoryMode = WorkingDirectoryInheritance.allCases[idx] }
                self?.updateConditionalRowsVisibility()
            },
            customDirRow,
            formBuilder.makeSegmentedRow(
                title: "Terminal Identity ($TERM)",
                subtitle: "Advertised terminal capability string for new sessions",
                options: ["xterm-ghostty", "xterm-256color"],
                selectedIndex: v.termValue == "xterm-256color" ? 1 : 0
            ) { [weak self] idx in
                self?.updateSettings { $0.termValue = idx == 1 ? "xterm-256color" : "xterm-ghostty" }
            },
        ]

        formBuilder.addSubsectionHeading("Environment", to: detailStack)
        formBuilder.addCard(
            to: detailStack,
            groups: [
                (
                    header: "Session Startup",
                    rows: startupRows
                ),
                (
                    header: "Terminal Behavior",
                    rows: [
                        formBuilder.makeToggleRow(
                            title: "Shell Integration",
                            subtitle: "Report prompt boundaries (OSC 133) and working directory (OSC 7)",
                            helpTooltip: "Enables zero-polling CWD updates, prompt jump anchors, and smart autocomplete context.",
                            isOn: v.shellIntegration
                        ) { [weak self] on in
                            self?.updateSettings { $0.shellIntegration = on }
                        },
                        formBuilder.makeToggleRow(
                            title: "Option Key as Alt",
                            subtitle: "Send Esc+ sequences when holding Option for readline/emacs navigation",
                            isOn: v.optionAsAlt
                        ) { [weak self] on in
                            self?.updateSettings { $0.optionAsAlt = on }
                        },
                        formBuilder.makeSliderRow(
                            title: "Scrollback Limit",
                            subtitle: "Memory ceiling per tab for terminal scrollback buffer",
                            values: scrollbackOptions,
                            selectedValue: Double(v.scrollbackLimitMB),
                            formatValue: { "\(Int($0)) MB" }
                        ) { [weak self] val in
                            self?.updateSettings { $0.scrollbackLimitMB = Int(val) }
                        },
                    ]
                ),
            ]
        )
    }

    // 3. CONTROLS
    func buildControlsSection() {
        let v = settings.values
        formBuilder.addSubsectionHeading("Autocomplete", to: detailStack)

        let dbUpdateButton = CapsuleButton(
            title: completionDB.isUpdating ? "Updating…" : "Update Now",
            palette: palette,
            style: .secondary
        )
        dbUpdateButton.onClick = { [weak self] in
            self?.actionCoordinator.updateCompletionDatabase()
        }
        completionUpdateButton = dbUpdateButton

        let (dbRow, dbSubtitle) = formBuilder.makeControlRowWithSubtitleRef(
            title: "Completion Database",
            subtitle: completionDB.statusSummary,
            control: dbUpdateButton
        )
        completionStatusSubtitleLabel = dbSubtitle

        formBuilder.addCard(
            to: detailStack,
            groups: [
                (
                    header: "Suggestions",
                    rows: [
                        formBuilder.makeCapsulePopUpRow(
                            title: "Accept Suggestion",
                            subtitle: "Accepts a single match or the selected candidate",
                            helpTooltip: "Choose which key commits the faded inline preview or the highlighted candidate from the panel.",
                            options: AcceptSuggestionKey.allCases.map(\.displayTitle),
                            selectedIndex: AcceptSuggestionKey.allCases.firstIndex(of: v.acceptSuggestionKey) ?? 0
                        ) { [weak self] idx in
                            self?.updateSettings { $0.acceptSuggestionKey = AcceptSuggestionKey.allCases[idx] }
                        },
                        formBuilder.makeCapsulePopUpRow(
                            title: "Candidate Panel",
                            subtitle: "When to show the candidate panel",
                            options: CandidatePanelTrigger.allCases.map(\.displayTitle),
                            selectedIndex: CandidatePanelTrigger.allCases.firstIndex(of: v.candidatePanelTrigger) ?? 0
                        ) { [weak self] idx in
                            self?.updateSettings { $0.candidatePanelTrigger = CandidatePanelTrigger.allCases[idx] }
                        },
                        formBuilder.makeToggleRow(
                            title: "Inline Suggestion",
                            subtitle: "A faded preview when one suggestion clearly leads",
                            isOn: v.inlineSuggestionEnabled
                        ) { [weak self] on in
                            self?.updateSettings { $0.inlineSuggestionEnabled = on }
                        },
                        formBuilder.makeToggleRow(
                            title: "Tab to Resolve Paths",
                            subtitle: "Turns pinyin, romaji, and typos into the real path",
                            isOn: v.tabToResolvePaths
                        ) { [weak self] on in
                            self?.updateSettings { $0.tabToResolvePaths = on }
                        },
                    ]
                ),
                (
                    header: "Learning",
                    rows: [
                        formBuilder.makeToggleRow(
                            title: "On-device Learning",
                            subtitle: "Learns from what you run. Nothing leaves this device.",
                            helpTooltip: "Records safe commands locally at ~/.config/mewty/completions.json to rank your most-used workflows first.",
                            isOn: v.onDeviceLearningEnabled
                        ) { [weak self] on in
                            self?.updateSettings { $0.onDeviceLearningEnabled = on }
                        },
                        formBuilder.makeToggleRow(
                            title: "Skip Secrets",
                            subtitle: "Never record a command that looks like a credential",
                            helpTooltip: "Automatically ignores API keys (sk-, ghp_, AKIA…), Bearer tokens, passwords, JWTs, and URL credentials.",
                            isOn: v.skipSecretsEnabled
                        ) { [weak self] on in
                            self?.updateSettings { $0.skipSecretsEnabled = on }
                        },
                        dbRow,
                    ]
                ),
            ]
        )

        formBuilder.addSubsectionHeading("Input & Clipboard", to: detailStack, topGap: true)
        formBuilder.addCard(
            to: detailStack,
            groups: [
                (
                    header: nil,
                    rows: [
                        formBuilder.makeToggleRow(
                            title: "Copy on Select",
                            subtitle: "Automatically copy highlighted terminal text to the clipboard",
                            isOn: v.copyOnSelect
                        ) { [weak self] on in
                            self?.updateSettings { $0.copyOnSelect = on }
                        },
                        formBuilder.makeToggleRow(
                            title: "Paste Protection",
                            subtitle: "Confirm before pasting multi-line or potentially unsafe commands",
                            isOn: v.pasteProtection
                        ) { [weak self] on in
                            self?.updateSettings { $0.pasteProtection = on }
                        },
                    ]
                ),
            ]
        )
    }

    // 4. EDITOR
    func buildEditorSection() {
        let v = settings.values
        let durations = [1.5, 2.2, 3.5]

        formBuilder.addSubsectionHeading("Files & Prompt Navigation", to: detailStack)
        formBuilder.addCard(
            to: detailStack,
            groups: [
                (
                    header: "Workspace Integration",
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
                        formBuilder.makeSegmentedRow(
                            title: "Prompt Jump Highlight",
                            subtitle: "Duration matched scrollback text stays highlighted after jumping",
                            options: ["1.5 s", "2.2 s", "3.5 s"],
                            selectedIndex: durations.firstIndex(where: { abs($0 - v.promptJumpHighlightSeconds) < 0.1 }) ?? 1
                        ) { [weak self] idx in
                            self?.updateSettings { $0.promptJumpHighlightSeconds = durations[idx] }
                        },
                    ]
                ),
            ]
        )
    }
}
