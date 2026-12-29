import AppKit
import Foundation
import QuartzCore

/// Interactive `?` help popover trigger button with `HoverTrackingView` click semantics,
/// automatic popover release via `NSPopoverDelegate`, VoiceOver accessibility,
/// and in-place `SurfacePalette` updates.
@MainActor
public final class HelpBadgeButton: HoverTrackingView, NSPopoverDelegate, PaletteUpdatable {
    private let helpText: String
    private var palette: SurfacePalette
    private let iconView = NSImageView()
    private var popover: NSPopover?
    private weak var popoverTextLabel: NSTextField?

    public init(helpText: String, palette: SurfacePalette) {
        self.helpText = helpText
        self.palette = palette
        super.init(frame: .zero)

        translatesAutoresizingMaskIntoConstraints = false
        toolTip = helpText
        setAccessibilityLabel("More info")
        setAccessibilityHelp(helpText)

        let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .regular)
        iconView.image = NSImage(systemSymbolName: "questionmark.circle", accessibilityDescription: "More info")?
            .withSymbolConfiguration(cfg)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 16),
            heightAnchor.constraint(equalToConstant: 16),
            iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        performAppearanceUpdate()
    }

    public func applyPalette(_ palette: SurfacePalette) {
        self.palette = palette
        performAppearanceUpdate()
        popoverTextLabel?.textColor = palette.primaryText.nsColor
    }

    public override func updateAppearance() {
        if isPressed {
            iconView.contentTintColor = palette.primaryText.nsColor
        } else if isHovered {
            iconView.contentTintColor = palette.primaryText.withAlpha(0.75).nsColor
        } else {
            iconView.contentTintColor = palette.tertiaryText.nsColor
        }
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            popover?.close()
            popover = nil
            popoverTextLabel = nil
        }
    }

    public override func performAction() {
        togglePopover()
    }

    private func togglePopover() {
        if let existing = popover, existing.isShown {
            existing.close()
            return
        }

        let pop = NSPopover()
        pop.behavior = .transient
        pop.animates = true
        pop.delegate = self

        let vc = NSViewController()
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 256, height: 10))
        container.translatesAutoresizingMaskIntoConstraints = false

        let text = NSTextField(wrappingLabelWithString: helpText)
        text.font = UITypography.rowSubtitle
        text.textColor = palette.primaryText.nsColor
        text.preferredMaxLayoutWidth = 232
        text.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(text)

        NSLayoutConstraint.activate([
            text.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            text.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
            text.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: UISpacing.lg),
            text.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -UISpacing.lg),
            container.widthAnchor.constraint(lessThanOrEqualToConstant: 264),
        ])

        vc.view = container
        pop.contentViewController = vc
        popoverTextLabel = text
        popover = pop
        pop.show(relativeTo: bounds, of: self, preferredEdge: .maxY)
    }

    // MARK: - NSPopoverDelegate

    public func popoverDidClose(_: Notification) {
        popover = nil
        popoverTextLabel = nil
    }
}
