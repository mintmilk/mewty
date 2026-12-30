import AppKit
import Foundation

// MARK: - General & Terminal Settings Sections

@MainActor
extension SettingsWindowController {
    // 1. GENERAL (Startup & Closing)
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
                            subtitle: "Skip confirmation when Claude, Pi, or Agy is idle with no active subagents",
                            isOn: v.ignoreIdleAgentsOnClose
                        ) { [weak self] on in
                            self?.updateSettings { $0.ignoreIdleAgentsOnClose = on }
                        },
                    ]
                ),
            ]
        )
    }

    // 2. TERMINAL (Session Startup + Terminal Behavior)
    func buildTerminalSection() {
        let v = settings.values
        let unlimitedSentinel: Double = 100
        let scrollbackOptions: [Double] = [1, 5, 10, 25, 50, unlimitedSentinel]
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

        let resetScrollbackButton = NativeSettingsButton(
            title: "Reset",
            controlSize: .small
        )
        resetScrollbackButton.toolTip = "Reset to Mewty default (\(MewtySettingsValues.defaultScrollbackLimitMB) MB)"
        resetScrollbackButton.isHidden = (v.clampedScrollbackLimitMB == MewtySettingsValues.defaultScrollbackLimitMB)

        let selectedScrollbackSliderValue: Double = v.isScrollbackUnlimited
            ? unlimitedSentinel
            : Double(v.clampedScrollbackLimitMB)
        let scrollbackSlider = NativeSettingsSteppedSlider(
            values: scrollbackOptions,
            selectedValue: selectedScrollbackSliderValue,
            formatValue: { val in
                Int(val) == Int(unlimitedSentinel) ? "Unlimited" : "\(Int(val)) MB"
            },
            accessibilityLabel: "Scrollback Limit"
        ) { [weak self, weak resetScrollbackButton] val in
            let nextMB = Int(val) == Int(unlimitedSentinel)
                ? MewtySettingsValues.unlimitedScrollbackLimitMB
                : Int(val)
            self?.updateSettings { $0.scrollbackLimitMB = nextMB }
            resetScrollbackButton?.isHidden = (nextMB == MewtySettingsValues.defaultScrollbackLimitMB)
        }
        resetScrollbackButton.onClick = { [weak self, weak scrollbackSlider, weak resetScrollbackButton] in
            let defaultMB = MewtySettingsValues.defaultScrollbackLimitMB
            self?.updateSettings { $0.scrollbackLimitMB = defaultMB }
            scrollbackSlider?.setSelectedValue(Double(defaultMB))
            resetScrollbackButton?.isHidden = true
        }

        let scrollbackControls = NSStackView(views: [scrollbackSlider, resetScrollbackButton])
        scrollbackControls.orientation = .horizontal
        scrollbackControls.alignment = .centerY
        scrollbackControls.spacing = 8
        scrollbackControls.translatesAutoresizingMaskIntoConstraints = false

        let startupRows: [NSView] = [
            formBuilder.makeControlRow(
                title: "Shell Program",
                subtitle: "Leave blank to use your login shell (\(TerminalLaunchConfiguration.loginShellPath()))",
                control: NativeSettingsTextField(
                    value: v.customShellPath,
                    placeholder: "/bin/zsh",
                    width: 196,
                    accessibilityLabel: "Shell Program"
                ) { [weak self] val in
                    self?.updateSettings { $0.customShellPath = val }
                }
            ),
            formBuilder.makePopUpRow(
                title: "New Tab Working Directory",
                subtitle: "Where newly opened tabs start",
                options: WorkingDirectoryInheritance.allCases.map(\.displayTitle),
                selectedIndex: WorkingDirectoryInheritance.allCases.firstIndex(of: v.workingDirectoryMode) ?? 0
            ) { [weak self] idx in
                self?.updateSettings { $0.workingDirectoryMode = WorkingDirectoryInheritance.allCases[idx] }
                self?.updateConditionalRowsVisibility()
            },
            customDirRow,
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
                        formBuilder.makeControlRow(
                            title: "Scrollback Limit",
                            subtitle: "Managed independently by Mewty (applies to newly created terminals)",
                            control: scrollbackControls
                        ),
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
