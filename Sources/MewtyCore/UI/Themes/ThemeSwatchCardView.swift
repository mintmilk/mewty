import AppKit
import Foundation
import QuartzCore

/// Interactive theme swatch card showcasing a `ThemeMiniPreviewView`, theme name,
/// and 5-dot palette summary. Uses `HoverTrackingView` for standard macOS click &
/// VoiceOver semantics and `SurfacePalette` tokens for in-place theme switching.
@MainActor
final class ThemeSwatchCardView: HoverTrackingView, PaletteUpdatable {
    let cardTheme: MewtyTheme
    var onSelect: ((MewtyTheme) -> Void)?

    private var palette: SurfacePalette
    private var badgeText: String?
    private var isActiveCard: Bool
    private var showCheckmark: Bool

    private let previewView: ThemeMiniPreviewView
    private let nameLabel = NSTextField(labelWithString: "")
    private let swatchStack = NSStackView()

    init(
        cardTheme: MewtyTheme,
        palette: SurfacePalette,
        isActiveCard: Bool,
        showCheckmark: Bool,
        badgeText: String?,
        onSelect: @escaping (MewtyTheme) -> Void
    ) {
        self.cardTheme = cardTheme
        self.palette = palette
        self.isActiveCard = isActiveCard
        self.showCheckmark = showCheckmark
        self.badgeText = badgeText
        self.onSelect = onSelect
        self.previewView = ThemeMiniPreviewView(previewTheme: cardTheme, accentColor: palette.accent)
        super.init(frame: .zero)

        onAction = { [weak self] in
            guard let self else { return }
            self.onSelect?(self.cardTheme)
        }
        setup()
        updateAccessibilityMetadata()
        performAppearanceUpdate()
    }

    private func setup() {
        layer?.cornerRadius = UIRadius.xl
        layer?.borderWidth = 0.75
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = cardTheme.description ?? "\(cardTheme.name) (\(cardTheme.isDark ? "Dark" : "Light"))"

        addSubview(previewView)

        nameLabel.stringValue = cardTheme.name
        nameLabel.font = UITypography.controlLabel(weight: .medium)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(nameLabel)

        swatchStack.orientation = .horizontal
        swatchStack.alignment = .centerY
        swatchStack.spacing = 3.5
        swatchStack.translatesAutoresizingMaskIntoConstraints = false
        for color in cardTheme.swatchColors.prefix(5) {
            let dot = NSView()
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 3.5
            dot.layer?.backgroundColor = color.cgColor
            dot.layer?.borderWidth = 0.5
            dot.layer?.borderColor = (cardTheme.isDark ? MewtyColor.white : MewtyColor.black).withAlpha(0.18).cgColor
            dot.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                dot.widthAnchor.constraint(equalToConstant: 7),
                dot.heightAnchor.constraint(equalToConstant: 7),
            ])
            swatchStack.addArrangedSubview(dot)
        }
        addSubview(swatchStack)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 132),

            previewView.topAnchor.constraint(equalTo: topAnchor, constant: UISpacing.sm),
            previewView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UISpacing.sm),
            previewView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UISpacing.sm),
            previewView.heightAnchor.constraint(equalToConstant: 84),

            nameLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UISpacing.md),
            nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: swatchStack.leadingAnchor, constant: -UISpacing.sm),
            nameLabel.centerYAnchor.constraint(equalTo: previewView.bottomAnchor, constant: UISpacing.xl),

            swatchStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UISpacing.md),
            swatchStack.centerYAnchor.constraint(equalTo: nameLabel.centerYAnchor),
        ])
    }

    func setSelected(isActive: Bool, showCheckmark: Bool = false, badgeText: String? = nil) {
        self.isActiveCard = isActive
        self.showCheckmark = showCheckmark
        self.badgeText = badgeText
        updateAccessibilityMetadata()
        performAppearanceUpdate()
    }

    func updateSelection(isActiveCard: Bool, showCheckmark: Bool, badgeText: String?, palette: SurfacePalette) {
        self.isActiveCard = isActiveCard
        self.showCheckmark = showCheckmark
        self.badgeText = badgeText
        self.palette = palette
        updateAccessibilityMetadata()
        performAppearanceUpdate()
    }

    func applyPalette(_ palette: SurfacePalette) {
        self.palette = palette
        performAppearanceUpdate()
    }

    override func updateAppearance() {
        previewView.updateOverlay(showCheckmark: showCheckmark, badgeText: badgeText, accentColor: palette.accent)

        if isActiveCard {
            layer?.backgroundColor = isPressed
                ? palette.swatchCardPressedFill.cgColor
                : palette.swatchCardSelectedFill.cgColor
            layer?.borderWidth = 1.75
            layer?.borderColor = palette.accent.cgColor
        } else if isPressed {
            layer?.backgroundColor = palette.swatchCardPressedFill.cgColor
            layer?.borderWidth = 0.75
            layer?.borderColor = palette.controlHighlightBorder.cgColor
        } else if isHovered {
            layer?.backgroundColor = palette.swatchCardHoverFill.cgColor
            layer?.borderWidth = 0.75
            layer?.borderColor = palette.controlHighlightBorder.cgColor
        } else {
            layer?.backgroundColor = palette.swatchCardFill.cgColor
            layer?.borderWidth = 0.75
            layer?.borderColor = palette.cardBorder.cgColor
        }

        nameLabel.textColor = isActiveCard
            ? palette.primaryText.nsColor
            : palette.primaryText.withAlpha(0.84).nsColor
    }

    private func updateAccessibilityMetadata() {
        let modeText = cardTheme.isDark ? "Dark theme" : "Light theme"
        if let badgeText, !badgeText.isEmpty {
            setAccessibilityLabel("\(cardTheme.name), \(modeText), \(badgeText)")
        } else if isActiveCard {
            setAccessibilityLabel("\(cardTheme.name), \(modeText), selected")
        } else {
            setAccessibilityLabel("\(cardTheme.name), \(modeText)")
        }
    }

    override func accessibilityValue() -> Any? {
        NSNumber(value: isActiveCard)
    }
}
