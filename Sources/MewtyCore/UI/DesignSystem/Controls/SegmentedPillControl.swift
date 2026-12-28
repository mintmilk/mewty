import AppKit
import Foundation
import QuartzCore

/// Multi-option segmented pill control (2–4 choices) with hover/press feedback,
/// `mouseUp`-inside-bounds click semantics, VoiceOver radio-group semantics,
/// and in-place `SurfacePalette` updates.
@MainActor
public final class SegmentedPillControl: NSView, PaletteUpdatable {
    public var onSelectIndex: ((Int) -> Void)?

    private var titles: [String]
    public private(set) var selectedIndex: Int
    private var palette: SurfacePalette

    private let stack = NSStackView()
    private var segments: [SegmentItemView] = []

    @MainActor
    private final class SegmentItemView: HoverTrackingView, PaletteUpdatable {
        let index: Int
        var isSelected: Bool = false {
            didSet {
                guard isSelected != oldValue else { return }
                performAppearanceUpdate()
            }
        }

        private var palette: SurfacePalette
        private let label = NSTextField(labelWithString: "")

        init(index: Int, title: String, palette: SurfacePalette, cornerRadius: CGFloat) {
            self.index = index
            self.palette = palette
            super.init(frame: .zero)

            layer?.cornerRadius = cornerRadius
            translatesAutoresizingMaskIntoConstraints = false
            setAccessibilityLabel(title)

            label.stringValue = title
            label.font = UITypography.segmentLabel(weight: .medium)
            label.alignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)

            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 11),
                label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -11),
                label.centerYAnchor.constraint(equalTo: centerYAnchor),
            ])

            performAppearanceUpdate()
        }

        func setTitle(_ title: String) {
            label.stringValue = title
            setAccessibilityLabel(title)
        }

        func applyPalette(_ palette: SurfacePalette) {
            self.palette = palette
            performAppearanceUpdate()
        }

        override func updateAppearance() {
            if isSelected {
                layer?.backgroundColor = palette.segmentedSelectedFill.cgColor
                layer?.borderWidth = 0.5
                layer?.borderColor = palette.segmentedSelectedBorder.cgColor
                if !palette.isDark {
                    layer?.shadowColor = NSColor.black.cgColor
                    layer?.shadowOpacity = 0.08
                    layer?.shadowRadius = 2.5
                    layer?.shadowOffset = CGSize(width: 0, height: -0.5)
                } else {
                    layer?.shadowOpacity = 0
                }
                label.textColor = palette.primaryText.nsColor
                label.font = UITypography.segmentLabel(weight: .medium)
            } else if isPressed {
                layer?.backgroundColor = palette.controlHoverFill.cgColor
                layer?.borderWidth = 0
                layer?.shadowOpacity = 0
                label.textColor = palette.primaryText.nsColor
                label.font = UITypography.segmentLabel(weight: .regular)
            } else if isHovered {
                layer?.backgroundColor = palette.sidebarHoverFill.cgColor
                layer?.borderWidth = 0
                layer?.shadowOpacity = 0
                label.textColor = palette.primaryText.withAlpha(0.85).nsColor
                label.font = UITypography.segmentLabel(weight: .regular)
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                layer?.borderWidth = 0
                layer?.shadowOpacity = 0
                label.textColor = palette.secondaryText.nsColor
                label.font = UITypography.segmentLabel(weight: .regular)
            }
        }

        override func accessibilityRole() -> NSAccessibility.Role? {
            .radioButton
        }

        override func accessibilityValue() -> Any? {
            NSNumber(value: isSelected)
        }
    }

    public init(
        titles: [String],
        selectedIndex: Int,
        palette: SurfacePalette,
        height: CGFloat = 30,
        onSelectIndex: ((Int) -> Void)? = nil
    ) {
        self.titles = titles
        self.selectedIndex = max(0, min(selectedIndex, max(0, titles.count - 1)))
        self.palette = palette
        self.onSelectIndex = onSelectIndex
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = UIRadius.pill(forHeight: height)
        layer?.borderWidth = 0.5
        translatesAutoresizingMaskIntoConstraints = false

        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = UISpacing.xxs
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        let itemHeight = height - 6
        let itemRadius = UIRadius.pill(forHeight: itemHeight)

        for (idx, title) in titles.enumerated() {
            let item = SegmentItemView(index: idx, title: title, palette: palette, cornerRadius: itemRadius)
            item.isSelected = (idx == self.selectedIndex)
            item.onAction = { [weak self] in
                self?.select(index: idx, notify: true)
            }
            segments.append(item)
            stack.addArrangedSubview(item)
            item.heightAnchor.constraint(equalToConstant: itemHeight).isActive = true
        }

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: height),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 3),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -3),
        ])

        applyPalette(palette)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func setTitles(_ newTitles: [String]) {
        guard newTitles.count == segments.count else { return }
        titles = newTitles
        for (idx, title) in newTitles.enumerated() {
            segments[idx].setTitle(title)
        }
    }

    public func select(index: Int, notify: Bool) {
        guard segments.indices.contains(index) else { return }
        let changed = (selectedIndex != index)
        selectedIndex = index
        for (i, seg) in segments.enumerated() {
            seg.isSelected = (i == index)
        }
        if notify && changed {
            onSelectIndex?(index)
        }
    }

    public func applyPalette(_ palette: SurfacePalette) {
        self.palette = palette
        CATransaction.withoutActions {
            layer?.backgroundColor = palette.segmentedTrackFill.cgColor
            layer?.borderColor = palette.controlBorder.cgColor
        }
        for seg in segments {
            seg.applyPalette(palette)
        }
    }
}
