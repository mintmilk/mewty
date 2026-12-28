import AppKit
import Foundation

// MARK: - Appearance Settings Section (Themes Gallery + Live Typography & Cursor Preview)

@MainActor
extension SettingsWindowController {
    // 7. APPEARANCE
    func buildAppearanceSection(theme: MewtyTheme) {
        let v = settings.values

        // 1. Theme Swatch Gallery (cached & reused across visits and live theme clicks)
        formBuilder.addSubsectionHeading("Themes", to: detailStack)
        let themesCard = formBuilder.makeCardContainer()
        let swatchGrid = ensureThemeSwatchGrid()
        themesCard.addSubview(swatchGrid)
        NSLayoutConstraint.activate([
            swatchGrid.topAnchor.constraint(equalTo: themesCard.topAnchor),
            swatchGrid.leadingAnchor.constraint(equalTo: themesCard.leadingAnchor),
            swatchGrid.trailingAnchor.constraint(equalTo: themesCard.trailingAnchor),
            swatchGrid.bottomAnchor.constraint(equalTo: themesCard.bottomAnchor),
        ])
        detailStack.addArrangedSubview(themesCard)
        themesCard.widthAnchor.constraint(equalTo: detailStack.widthAnchor).isActive = true

        // 2. Typography & Terminal with Live Preview Banner
        let fontSizes: [Double] = [11, 12, 13, 14, 15, 16, 17, 18, 20]
        let paddings: [Double] = [0, 4, 6, 8, 10, 12, 14, 18]
        let opacityRange = MewtySettingsValues.opacityRange
        let opacities: [Double] = stride(
            from: Double(opacityRange.lowerBound),
            through: Double(opacityRange.upperBound),
            by: 5
        ).map { $0 }

        formBuilder.addSubsectionHeading("Typography & Terminal", to: detailStack, topGap: true)

        let previewWrapper = NSView()
        previewWrapper.translatesAutoresizingMaskIntoConstraints = false
        let preview = TypographyPreviewView(theme: theme, settings: v, palette: palette)
        typographyPreviewView = preview
        previewWrapper.addSubview(preview)
        NSLayoutConstraint.activate([
            preview.topAnchor.constraint(equalTo: previewWrapper.topAnchor, constant: 16),
            preview.bottomAnchor.constraint(equalTo: previewWrapper.bottomAnchor, constant: -UISpacing.md),
            preview.leadingAnchor.constraint(equalTo: previewWrapper.leadingAnchor, constant: UISpacing.xl),
            preview.trailingAnchor.constraint(equalTo: previewWrapper.trailingAnchor, constant: -UISpacing.xl),
        ])

        let refreshPreview: () -> Void = { [weak self] in
            guard let self else { return }
            self.typographyPreviewView?.update(
                theme: self.themeManager.activeTheme,
                settings: self.settings.values,
                palette: self.palette
            )
        }

        formBuilder.addCard(
            to: detailStack,
            headerAccessory: previewWrapper,
            groups: [
                (
                    header: "Font",
                    rows: [
                        formBuilder.makeControlRow(
                            title: "Font Family",
                            subtitle: "Monospace font family for terminal cells (blank = Ghostty default)",
                            control: TextInputView(
                                value: v.fontFamily,
                                placeholder: "JetBrains Mono",
                                width: 196,
                                palette: palette,
                                accessibilityLabel: "Font Family"
                            ) { [weak self] val in
                                self?.updateSettings { $0.fontFamily = val }
                                refreshPreview()
                            }
                        ),
                        formBuilder.makeSliderRow(
                            title: "Font Size",
                            subtitle: "Live terminal font size in points",
                            values: fontSizes,
                            selectedValue: v.fontSize,
                            formatValue: { "\(Int($0)) pt" }
                        ) { [weak self] val in
                            self?.updateSettings { $0.fontSize = val }
                            refreshPreview()
                        },
                        formBuilder.makeToggleRow(
                            title: "Font Thicken",
                            subtitle: "Draw slightly heavier glyph strokes on Retina displays",
                            isOn: v.fontThicken
                        ) { [weak self] on in
                            self?.updateSettings { $0.fontThicken = on }
                            refreshPreview()
                        },
                    ]
                ),
                (
                    header: "Cursor & Spacing",
                    rows: [
                        formBuilder.makeSegmentedRow(
                            title: "Cursor Style",
                            subtitle: "Terminal text cursor shape",
                            options: MewtyCursorStyle.allCases.map(\.displayTitle),
                            selectedIndex: MewtyCursorStyle.allCases.firstIndex(of: v.cursorStyle) ?? 0
                        ) { [weak self] idx in
                            self?.updateSettings { $0.cursorStyle = MewtyCursorStyle.allCases[idx] }
                            refreshPreview()
                        },
                        formBuilder.makeToggleRow(
                            title: "Cursor Blink",
                            subtitle: "Blink the cursor when the terminal window is focused",
                            isOn: v.cursorBlink
                        ) { [weak self] on in
                            self?.updateSettings { $0.cursorBlink = on }
                        },
                        formBuilder.makeSliderRow(
                            title: "Horizontal Padding",
                            subtitle: "Left and right breathing room around the terminal grid",
                            values: paddings,
                            selectedValue: Double(v.windowPaddingX),
                            formatValue: { "\(Int($0)) pt" }
                        ) { [weak self] val in
                            self?.updateSettings { $0.windowPaddingX = Int(val) }
                            refreshPreview()
                        },
                        formBuilder.makeSliderRow(
                            title: "Vertical Padding",
                            subtitle: "Top and bottom breathing room around the terminal grid",
                            values: paddings,
                            selectedValue: Double(v.windowPaddingY),
                            formatValue: { "\(Int($0)) pt" }
                        ) { [weak self] val in
                            self?.updateSettings { $0.windowPaddingY = Int(val) }
                            refreshPreview()
                        },
                        formBuilder.makeSliderRow(
                            title: "Background Opacity",
                            subtitle: "Applies to opaque themes (glass themes use native translucency)",
                            values: opacities,
                            selectedValue: Double(v.clampedBackgroundOpacityPercent),
                            formatValue: { "\(Int($0))%" }
                        ) { [weak self] val in
                            self?.updateSettings { $0.backgroundOpacityPercent = Int(val) }
                            refreshPreview()
                        },
                    ]
                ),
            ]
        )
    }
}
