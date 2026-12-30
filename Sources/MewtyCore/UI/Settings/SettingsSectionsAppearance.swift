import AppKit
import Foundation

// MARK: - Appearance Settings Section (Two Dark Themes + Typography & Cursor)

@MainActor
extension SettingsWindowController {
    static func themeSelectionSubtitle(for theme: MewtyTheme) -> String {
        switch theme.material {
        case .solid:
            return "Solid dark slate surfaces across terminal and sidebars"
        case .frostedGlass:
            return "Solid ink-paper terminal with translucent frosted glass sidebars and command palette"
        }
    }

    // 3. APPEARANCE
    func buildAppearanceSection(theme: MewtyTheme) {
        let v = settings.values
        let availableThemes = themeManager.themes
        let selectedThemeIndex = availableThemes.firstIndex(where: { $0.id == theme.id }) ?? 0

        // 1. Native Two-Option Theme Selector (One Dark | Ink Mist)
        formBuilder.addSubsectionHeading("Theme", to: detailStack)
        let themeControl = NativeSettingsSegmentedControl(
            titles: availableThemes.map(\.name),
            selectedIndex: selectedThemeIndex,
            accessibilityLabel: "Theme"
        ) { [weak self] idx in
            guard let self, availableThemes.indices.contains(idx) else { return }
            _ = self.themeManager.selectTheme(named: availableThemes[idx].name)
        }
        themeSegmentedControl = themeControl

        let (themeRow, resolvedThemeSubtitle) = formBuilder.makeControlRowWithSubtitleRef(
            title: "Color Theme",
            subtitle: Self.themeSelectionSubtitle(for: theme),
            control: themeControl,
            extraSearchText: availableThemes.map(\.name).joined(separator: " ") + " frosted glass solid"
        )
        themeSubtitleLabel = resolvedThemeSubtitle

        formBuilder.addCard(
            to: detailStack,
            groups: [
                (
                    header: nil,
                    rows: [themeRow]
                ),
            ]
        )

        // 2. Typography & Cursor with Live Preview Banner
        let fontSizes: [Double] = [11, 12, 13, 14, 15, 16, 17, 18, 20]
        let inheritedFont = GhosttyRuntime.cachedUserConfigFontFamily
        let inheritedSize = GhosttyRuntime.cachedUserConfigFontSize ?? GhosttyRuntime.cachedDefaultGhosttyFontSize

        func fontFamilySubtitle(for values: MewtySettingsValues) -> String {
            let trimmed = values.fontFamily.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return "Effective: \(trimmed) (Mewty override)"
            }
            if let inheritedFont {
                return "Effective: \(inheritedFont) (Inherited from Ghostty)"
            }
            return "Effective: Ghostty default (Inherited)"
        }

        func fontSizeSubtitle(for values: MewtySettingsValues) -> String {
            if let explicit = values.clampedFontSize {
                return "Effective: \(Int(explicit.rounded())) pt (Mewty override)"
            }
            if let ghosttySize = GhosttyRuntime.cachedUserConfigFontSize {
                return "Effective: \(Int(ghosttySize.rounded())) pt (Inherited from Ghostty)"
            }
            return "Effective: \(Int(GhosttyRuntime.cachedDefaultGhosttyFontSize.rounded())) pt (Ghostty default)"
        }

        formBuilder.addSubsectionHeading("Typography & Cursor", to: detailStack, topGap: true)

        let previewWrapper = NSView()
        previewWrapper.translatesAutoresizingMaskIntoConstraints = false
        let preview = TypographyPreviewView(theme: theme, settings: v)
        typographyPreviewView = preview
        previewWrapper.addSubview(preview)
        NSLayoutConstraint.activate([
            preview.topAnchor.constraint(equalTo: previewWrapper.topAnchor, constant: 14),
            preview.bottomAnchor.constraint(equalTo: previewWrapper.bottomAnchor, constant: -10),
            preview.leadingAnchor.constraint(equalTo: previewWrapper.leadingAnchor, constant: 16),
            preview.trailingAnchor.constraint(equalTo: previewWrapper.trailingAnchor, constant: -16),
        ])

        let refreshPreview: () -> Void = { [weak self] in
            guard let self else { return }
            self.typographyPreviewView?.update(
                theme: self.themeManager.activeTheme,
                settings: self.settings.values
            )
        }

        // Font Family + explicit Inherit Ghostty button
        var fontFamilySubtitleLabel: NSTextField?
        let inheritFontButton = NativeSettingsButton(
            title: "Inherit Ghostty",
            controlSize: .small
        )
        inheritFontButton.isHidden = v.fontFamily.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        let fontFamilyInput = NativeSettingsTextField(
            value: v.fontFamily,
            placeholder: inheritedFont ?? "Inherit Ghostty",
            width: 176,
            accessibilityLabel: "Font Family"
        ) { [weak self, weak inheritFontButton] val in
            guard let self else { return }
            self.updateSettings { $0.fontFamily = val }
            inheritFontButton?.isHidden = val.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            fontFamilySubtitleLabel?.stringValue = fontFamilySubtitle(for: self.settings.values)
            refreshPreview()
        }
        inheritFontButton.onClick = { [weak self, weak fontFamilyInput, weak inheritFontButton] in
            guard let self else { return }
            self.updateSettings { $0.fontFamily = "" }
            fontFamilyInput?.setValue("", notify: false)
            inheritFontButton?.isHidden = true
            fontFamilySubtitleLabel?.stringValue = fontFamilySubtitle(for: self.settings.values)
            refreshPreview()
        }

        let fontFamilyControls = NSStackView(views: [fontFamilyInput, inheritFontButton])
        fontFamilyControls.orientation = .horizontal
        fontFamilyControls.alignment = .centerY
        fontFamilyControls.spacing = 8
        fontFamilyControls.translatesAutoresizingMaskIntoConstraints = false

        let (fontFamilyRow, resolvedFontSubtitle) = formBuilder.makeControlRowWithSubtitleRef(
            title: "Font Family",
            subtitle: fontFamilySubtitle(for: v),
            control: fontFamilyControls
        )
        fontFamilySubtitleLabel = resolvedFontSubtitle

        // Font Size + explicit Inherit Ghostty button
        var fontSizeSubtitleLabel: NSTextField?
        let inheritSizeButton = NativeSettingsButton(
            title: "Inherit Ghostty",
            controlSize: .small
        )
        inheritSizeButton.isHidden = (v.clampedFontSize == nil)

        let fontSizeSlider = NativeSettingsSteppedSlider(
            values: fontSizes,
            selectedValue: v.clampedFontSize ?? inheritedSize,
            formatValue: { "\(Int($0)) pt" },
            accessibilityLabel: "Font Size"
        ) { [weak self, weak inheritSizeButton] val in
            guard let self else { return }
            self.updateSettings { $0.fontSize = val }
            inheritSizeButton?.isHidden = false
            fontSizeSubtitleLabel?.stringValue = fontSizeSubtitle(for: self.settings.values)
            refreshPreview()
        }
        inheritSizeButton.onClick = { [weak self, weak fontSizeSlider, weak inheritSizeButton] in
            guard let self else { return }
            self.updateSettings { $0.fontSize = nil }
            let fallback = GhosttyRuntime.cachedUserConfigFontSize ?? GhosttyRuntime.cachedDefaultGhosttyFontSize
            fontSizeSlider?.setSelectedValue(fallback)
            inheritSizeButton?.isHidden = true
            fontSizeSubtitleLabel?.stringValue = fontSizeSubtitle(for: self.settings.values)
            refreshPreview()
        }

        let fontSizeControls = NSStackView(views: [fontSizeSlider, inheritSizeButton])
        fontSizeControls.orientation = .horizontal
        fontSizeControls.alignment = .centerY
        fontSizeControls.spacing = 8
        fontSizeControls.translatesAutoresizingMaskIntoConstraints = false

        let (fontSizeRow, resolvedSizeSubtitle) = formBuilder.makeControlRowWithSubtitleRef(
            title: "Font Size",
            subtitle: fontSizeSubtitle(for: v),
            control: fontSizeControls
        )
        fontSizeSubtitleLabel = resolvedSizeSubtitle

        // Cursor Blink (Mewty-controlled, with Reset to Mewty Default, NO Inherit Ghostty)
        let resetBlinkButton = NativeSettingsButton(
            title: "Reset",
            controlSize: .small
        )
        resetBlinkButton.toolTip = "Reset to Mewty default (Off)"
        resetBlinkButton.isHidden = (v.cursorBlink == MewtySettingsValues.defaultCursorBlink)

        let blinkSwitch = NativeSettingsSwitch(
            isOn: v.cursorBlink,
            accessibilityLabel: "Cursor Blink"
        ) { [weak self, weak resetBlinkButton] on in
            self?.updateSettings { $0.cursorBlink = on }
            resetBlinkButton?.isHidden = (on == MewtySettingsValues.defaultCursorBlink)
        }
        resetBlinkButton.onClick = { [weak self, weak blinkSwitch, weak resetBlinkButton] in
            let defaultBlink = MewtySettingsValues.defaultCursorBlink
            self?.updateSettings { $0.cursorBlink = defaultBlink }
            blinkSwitch?.setOn(defaultBlink)
            resetBlinkButton?.isHidden = true
        }

        let blinkControls = NSStackView(views: [resetBlinkButton, blinkSwitch])
        blinkControls.orientation = .horizontal
        blinkControls.alignment = .centerY
        blinkControls.spacing = 8
        blinkControls.translatesAutoresizingMaskIntoConstraints = false

        formBuilder.addCard(
            to: detailStack,
            headerAccessory: previewWrapper,
            groups: [
                (
                    header: "Font",
                    rows: [fontFamilyRow, fontSizeRow]
                ),
                (
                    header: "Cursor",
                    rows: [
                        formBuilder.makeControlRow(
                            title: "Cursor Blink",
                            subtitle: "Managed independently by Mewty",
                            control: blinkControls
                        ),
                    ]
                ),
            ]
        )
    }
}
