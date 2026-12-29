import AppKit
import Foundation

// MARK: - General & Terminal Settings Sections

@MainActor
extension SettingsWindowController {
    // 1. GENERAL (Startup & Closing + Input & Clipboard)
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
                    header: "Input & Clipboard",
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

    // 2. TERMINAL (Session Startup + Terminal Behavior + Prompt Jump)
    func buildTerminalSection() {
        let v = settings.values
        let scrollbackOptions: [Double] = [5, 10, 25, 50]
        let highlightDurations = [1.5, 2.2, 3.5]

        let (customDirControls, _, _) = makeDirectoryPickerControl(
            value: v.customWorkingDirectory,
            placeholder: "~/Developer",
            accessibilityLabel: "Custom Start Directory",
            pickerTitle: "Select Start Directory"
        ) { [weak self] val in
            self?.updateSettings { $0.customWorkingDirectory = val }
        }
        let customDirRow = formBuilder.makeControlRow(
            title: "Custom Start Directory",
            subtitle: "Used when New Tab Working Directory is set to Custom Path",
            control: customDirControls
        )
        customStartDirectoryRow = customDirRow

        let startupRows: [NSView] = [
            formBuilder.makeControlRow(
                title: "Shell Program",
                subtitle: "Leave blank to use your login shell (\(TerminalLaunchConfiguration.loginShellPath()))",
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
                            helpTooltip: "Enables zero-polling CWD updates and prompt jump anchors.",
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
                        formBuilder.makeSegmentedRow(
                            title: "Prompt Jump Highlight",
                            subtitle: "Duration matched scrollback text stays highlighted after jumping",
                            options: ["1.5 s", "2.2 s", "3.5 s"],
                            selectedIndex: highlightDurations.firstIndex(where: { abs($0 - v.promptJumpHighlightSeconds) < 0.1 }) ?? 1
                        ) { [weak self] idx in
                            self?.updateSettings { $0.promptJumpHighlightSeconds = highlightDurations[idx] }
                        },
                    ]
                ),
            ]
        )
    }
}
