import AppKit
import Foundation
import QuartzCore

// MARK: - Top Scroll Edge Gradient Mask

/// Subtle click-through top gradient overlay softening content scrolling underneath
/// the Settings titlebar header.
@MainActor
public final class SettingsTopFadeOverlayView: NSView, PaletteUpdatable {
    private var fadeColor: NSColor = .clear

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    public func setFadeColor(_ color: NSColor) {
        fadeColor = color
        needsDisplay = true
    }

    public func applyPalette(_ palette: SurfacePalette) {
        setFadeColor(palette.canvas.nsColor)
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let gradient = NSGradient(
            starting: fadeColor.withAlphaComponent(0.0),
            ending: fadeColor.withAlphaComponent(0.96)
        ) else { return }
        gradient.draw(in: bounds, angle: 90)
    }
}

// MARK: - Interactive Settings Row Container (In-Place Hover, Search Match & Palette)

/// Hover-highlighted Settings row container supporting in-place search match highlighting
/// (`setSearchMatch(_:)`), conditional visibility toggling (`setRowHidden(_:)`),
/// and full in-place `SurfacePalette` updates without rebuilding the section.
@MainActor
public final class SettingsRowContainerView: HoverTrackingView, PaletteUpdatable {
    public private(set) var isSearchMatch: Bool
    public let searchableText: String
    public weak var precedingDivider: NSView?
    public var onPaletteUpdate: ((SurfacePalette) -> Void)?

    private var palette: SurfacePalette
    private let accentBar = NSView()
    private var paletteChildren: [any PaletteUpdatable] = []

    public init(
        palette: SurfacePalette,
        isSearchMatch: Bool = false,
        searchableText: String = ""
    ) {
        self.palette = palette
        self.isSearchMatch = isSearchMatch
        self.searchableText = searchableText.lowercased()
        super.init(frame: .zero)

        isInteractive = false
        translatesAutoresizingMaskIntoConstraints = false

        accentBar.wantsLayer = true
        accentBar.layer?.cornerRadius = 1.5
        accentBar.isHidden = !isSearchMatch
        accentBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(accentBar)

        NSLayoutConstraint.activate([
            accentBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 5),
            accentBar.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            accentBar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            accentBar.widthAnchor.constraint(equalToConstant: 3),
        ])

        performAppearanceUpdate()
    }

    public func registerPaletteChild(_ child: any PaletteUpdatable) {
        paletteChildren.append(child)
    }

    public func matchesSearchQuery(_ lowercasedQuery: String) -> Bool {
        guard !lowercasedQuery.isEmpty else { return false }
        return searchableText.contains(lowercasedQuery)
    }

    public func setSearchMatch(_ matched: Bool) {
        guard isSearchMatch != matched else { return }
        isSearchMatch = matched
        accentBar.isHidden = !matched
        performAppearanceUpdate()
    }

    /// Shows or hides this row together with its preceding inset divider in place.
    public func setRowHidden(_ hidden: Bool) {
        isHidden = hidden
        precedingDivider?.isHidden = hidden
    }

    public func applyPalette(_ palette: SurfacePalette) {
        self.palette = palette
        performAppearanceUpdate()
        for child in paletteChildren {
            child.applyPalette(palette)
        }
        onPaletteUpdate?(palette)
    }

    public override func updateAppearance() {
        accentBar.layer?.backgroundColor = palette.accent.cgColor
        if isSearchMatch {
            layer?.backgroundColor = palette.searchMatchTint.cgColor
        } else if isHovered {
            layer?.backgroundColor = palette.rowHoverFill.cgColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
        }
    }
}
