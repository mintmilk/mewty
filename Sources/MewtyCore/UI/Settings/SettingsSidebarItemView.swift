import AppKit
import Foundation
import QuartzCore

/// Frosted Settings sidebar navigation row supporting standard macOS `mouseUp`-inside-bounds
/// clicks via `HoverTrackingView`, VoiceOver accessibility, and in-place `SurfacePalette` updates.
@MainActor
final class SettingsSidebarItemView: HoverTrackingView, PaletteUpdatable {
    let section: SettingsSection
    var onSelect: ((SettingsSection) -> Void)?

    var isSelected: Bool = false {
        didSet {
            guard isSelected != oldValue else { return }
            performAppearanceUpdate()
        }
    }

    private var palette: SurfacePalette
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")

    init(section: SettingsSection, palette: SurfacePalette) {
        self.section = section
        self.palette = palette
        super.init(frame: .zero)

        layer?.cornerRadius = UIRadius.lg - 1
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel(section.title)

        onAction = { [weak self] in
            guard let self else { return }
            self.onSelect?(self.section)
        }

        let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular)
        iconView.image = NSImage(systemSymbolName: section.symbolName, accessibilityDescription: section.title)?
            .withSymbolConfiguration(cfg)
        iconView.imageScaling = .scaleProportionallyDown
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.stringValue = section.title
        titleLabel.font = UITypography.rowTitle
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(titleLabel)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 34),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 19),
            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: UISpacing.md),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UISpacing.md),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        performAppearanceUpdate()
    }

    func applyPalette(_ palette: SurfacePalette) {
        self.palette = palette
        performAppearanceUpdate()
    }

    override func updateAppearance() {
        if isSelected {
            layer?.backgroundColor = palette.sidebarSelectionFill.cgColor
            layer?.borderWidth = 0.5
            layer?.borderColor = palette.sidebarSelectionBorder.cgColor
            iconView.contentTintColor = palette.primaryText.nsColor
            titleLabel.textColor = palette.primaryText.nsColor
            titleLabel.font = UITypography.rowTitle(weight: .medium)
        } else if isPressed {
            layer?.backgroundColor = palette.controlHoverFill.cgColor
            layer?.borderWidth = 0
            iconView.contentTintColor = palette.primaryText.nsColor
            titleLabel.textColor = palette.primaryText.nsColor
            titleLabel.font = UITypography.rowTitle
        } else if isHovered {
            layer?.backgroundColor = palette.sidebarHoverFill.cgColor
            layer?.borderWidth = 0
            iconView.contentTintColor = palette.primaryText.withAlpha(0.82).nsColor
            titleLabel.textColor = palette.primaryText.withAlpha(0.88).nsColor
            titleLabel.font = UITypography.rowTitle
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            layer?.borderWidth = 0
            iconView.contentTintColor = palette.primaryText.withAlpha(0.68).nsColor
            titleLabel.textColor = palette.primaryText.withAlpha(0.80).nsColor
            titleLabel.font = UITypography.rowTitle
        }
    }

    override func accessibilityValue() -> Any? {
        NSNumber(value: isSelected)
    }
}
