import AppKit
import Foundation
import QuartzCore

/// Tactile capsule action button (`Update Now`, `Install Hooks`, `Reset Defaults`)
/// with `.secondary`, `.accent`, and `.destructive` styles, standard macOS `mouseUp`-inside-bounds
/// click semantics, in-place `SurfacePalette` updates, and VoiceOver support.
@MainActor
public final class CapsuleButton: HoverTrackingView, PaletteUpdatable {
    public enum Style: Sendable {
        case secondary
        case accent
        case destructive
    }

    public var onClick: (() -> Void)? {
        get { onAction }
        set { onAction = newValue }
    }

    private var palette: SurfacePalette
    private var style: Style
    private let label = NSTextField(labelWithString: "")

    public init(title: String, palette: SurfacePalette, style: Style = .secondary) {
        self.palette = palette
        self.style = style
        super.init(frame: .zero)

        let height: CGFloat = 30
        layer?.cornerRadius = UIRadius.pill(forHeight: height)
        layer?.borderWidth = 0.75
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel(title)

        label.stringValue = title
        label.font = UITypography.controlLabel(weight: .medium)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: height),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 15),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -15),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        performAppearanceUpdate()
    }

    public func setTitle(_ title: String) {
        label.stringValue = title
        setAccessibilityLabel(title)
    }

    public func setStyle(_ newStyle: Style) {
        guard style != newStyle else { return }
        style = newStyle
        performAppearanceUpdate()
    }

    public func applyPalette(_ palette: SurfacePalette) {
        self.palette = palette
        performAppearanceUpdate()
    }

    public override func updateAppearance() {
        switch style {
        case .secondary:
            if isPressed {
                layer?.backgroundColor = palette.controlPressedFill.cgColor
            } else if isHovered {
                layer?.backgroundColor = palette.controlHoverFill.cgColor
            } else {
                layer?.backgroundColor = palette.controlFill.cgColor
            }
            layer?.borderColor = (isHovered || isPressed ? palette.controlHighlightBorder : palette.controlBorder).cgColor
            label.textColor = palette.primaryText.nsColor

        case .accent:
            if isPressed {
                layer?.backgroundColor = palette.accentButtonPressedFill.cgColor
            } else if isHovered {
                layer?.backgroundColor = palette.accentButtonHoverFill.cgColor
            } else {
                layer?.backgroundColor = palette.accentButtonFill.cgColor
            }
            layer?.borderColor = (isHovered || isPressed ? palette.accentButtonHoverBorder : palette.accentButtonBorder).cgColor
            label.textColor = palette.accentButtonText.nsColor

        case .destructive:
            if isPressed {
                layer?.backgroundColor = palette.destructiveButtonPressedFill.cgColor
            } else if isHovered {
                layer?.backgroundColor = palette.destructiveButtonHoverFill.cgColor
            } else {
                layer?.backgroundColor = palette.destructiveButtonFill.cgColor
            }
            layer?.borderColor = (isHovered || isPressed ? palette.destructiveButtonHoverBorder : palette.destructiveButtonBorder).cgColor
            label.textColor = palette.danger.nsColor
        }
    }
}
