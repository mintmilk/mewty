import AppKit
import Foundation
import QuartzCore

/// Full-capsule pop-up menu control (`Tab ↕`, `Escape Key ↕`) supporting in-place
/// `SurfacePalette` updates, hover/press feedback, and VoiceOver `.popUpButton` semantics.
@MainActor
public final class CapsulePopUpView: HoverTrackingView, PaletteUpdatable {
    private let titles: [String]
    public private(set) var selectedIndex: Int
    private var palette: SurfacePalette
    private let onSelectIndex: (Int) -> Void

    private let titleLabel = NSTextField(labelWithString: "")
    private let chevronView = NSImageView()

    public init(
        titles: [String],
        selectedIndex: Int,
        palette: SurfacePalette,
        minWidth: CGFloat = 136,
        onSelectIndex: @escaping (Int) -> Void
    ) {
        self.titles = titles
        self.selectedIndex = max(0, min(selectedIndex, max(0, titles.count - 1)))
        self.palette = palette
        self.onSelectIndex = onSelectIndex
        super.init(frame: .zero)

        let height: CGFloat = 30
        layer?.cornerRadius = UIRadius.pill(forHeight: height)
        layer?.borderWidth = 0.75
        translatesAutoresizingMaskIntoConstraints = false

        titleLabel.stringValue = titles.indices.contains(self.selectedIndex) ? titles[self.selectedIndex] : ""
        titleLabel.font = UITypography.controlLabel(weight: .regular)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let cfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
        chevronView.image = NSImage(systemSymbolName: "chevron.up.chevron.down", accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
        chevronView.translatesAutoresizingMaskIntoConstraints = false

        addSubview(titleLabel)
        addSubview(chevronView)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: height),
            widthAnchor.constraint(greaterThanOrEqualToConstant: minWidth),

            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UISpacing.lg),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: chevronView.leadingAnchor, constant: -UISpacing.md),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            chevronView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
            chevronView.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        performAppearanceUpdate()
    }

    public func setSelectedIndex(_ index: Int) {
        guard titles.indices.contains(index) else { return }
        selectedIndex = index
        titleLabel.stringValue = titles[index]
    }

    public func applyPalette(_ palette: SurfacePalette) {
        self.palette = palette
        performAppearanceUpdate()
    }

    public override func updateAppearance() {
        if isPressed {
            layer?.backgroundColor = palette.controlPressedFill.cgColor
            layer?.borderColor = palette.controlHighlightBorder.cgColor
        } else if isHovered {
            layer?.backgroundColor = palette.controlHoverFill.cgColor
            layer?.borderColor = palette.controlHighlightBorder.cgColor
        } else {
            layer?.backgroundColor = palette.controlFill.cgColor
            layer?.borderColor = palette.controlBorder.cgColor
        }
        titleLabel.textColor = palette.primaryText.nsColor
        chevronView.contentTintColor = palette.secondaryText.nsColor
    }

    public override func mouseDown(with _: NSEvent) {
        window?.commitActiveTextEditor()
        presentMenu()
    }

    public override func performAction() {
        presentMenu()
    }

    private func presentMenu() {
        setPressedState(true)

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.font = UITypography.searchInput
        for (idx, title) in titles.enumerated() {
            let item = NSMenuItem(title: title, action: #selector(handleMenuItem(_:)), keyEquivalent: "")
            item.target = self
            item.tag = idx
            item.state = (idx == selectedIndex) ? .on : .off
            menu.addItem(item)
        }
        menu.minimumWidth = max(bounds.width, 150)

        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: -UISpacing.xs), in: self)

        setPressedState(false)
        syncHoverStateFromCursor()
    }

    @objc private func handleMenuItem(_ sender: NSMenuItem) {
        let idx = sender.tag
        guard titles.indices.contains(idx), idx != selectedIndex else { return }
        selectedIndex = idx
        titleLabel.stringValue = titles[idx]
        onSelectIndex(idx)
    }

    // MARK: - Accessibility

    public override func accessibilityRole() -> NSAccessibility.Role? {
        .popUpButton
    }

    public override func accessibilityValue() -> Any? {
        titleLabel.stringValue
    }

    public override func accessibilityLabel() -> String? {
        super.accessibilityLabel() ?? titleLabel.stringValue
    }
}
