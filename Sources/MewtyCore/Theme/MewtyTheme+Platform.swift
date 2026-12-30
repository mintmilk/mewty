import AppKit
import Foundation
import GhosttyTerminal
import QuartzCore

// MARK: - AppKit Color Adapters

public extension MewtyColor {
    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    var cgColor: CGColor {
        nsColor.cgColor
    }
}

public extension AccessibilityDisplayOptions {
    @MainActor
    static var current: AccessibilityDisplayOptions {
        let workspace = NSWorkspace.shared
        return AccessibilityDisplayOptions(
            reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency,
            increaseContrast: workspace.accessibilityDisplayShouldIncreaseContrast,
            reduceMotion: workspace.accessibilityDisplayShouldReduceMotion
        )
    }
}

public extension ChromeMaterialRegion {
    var visualEffectMaterial: NSVisualEffectView.Material {
        switch self {
        case .sidebar, .details, .settingsSidebar:
            return .sidebar
        case .commandPalette:
            return .popover
        }
    }

    var visualEffectState: NSVisualEffectView.State {
        switch self {
        case .sidebar, .details, .settingsSidebar:
            return .followsWindowActiveState
        case .commandPalette:
            return .active
        }
    }
}

// MARK: - Single-Layer Theme-Driven Chrome Material Backdrop

/// Manages at most ONE `NSVisualEffectView` + ONE tint layer for an eligible chrome region.
///
/// - Under solid themes (e.g. One Dark) or when Reduce Transparency / Increase Contrast is on,
///   any `NSVisualEffectView` is completely removed from the view hierarchy and the tint layer
///   renders the theme's exact opaque fallback color.
/// - Under frosted-glass themes (Ink Mist), installs a single behind-window `NSVisualEffectView`
///   with the region's native material (`.sidebar` or `.popover`) beneath a translucent tint layer,
///   while leaving all sibling text, icons, and controls 100% opaque.
@MainActor
public final class ChromeMaterialBackdropView: NSView {
    public let region: ChromeMaterialRegion

    /// Active behind-window visual effect view, or `nil` whenever rendering solid.
    public private(set) var activeVisualEffectView: NSVisualEffectView?
    private let tintView = NSView()
    private var lastAppliedMaterial: ResolvedSurfaceMaterial?

    public init(region: ChromeMaterialRegion) {
        self.region = region
        super.init(frame: .zero)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        tintView.wantsLayer = true
        tintView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tintView)

        NSLayoutConstraint.activate([
            tintView.topAnchor.constraint(equalTo: topAnchor),
            tintView.leadingAnchor.constraint(equalTo: leadingAnchor),
            tintView.trailingAnchor.constraint(equalTo: trailingAnchor),
            tintView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    public func apply(
        theme: MewtyTheme,
        accessibility: AccessibilityDisplayOptions = .current
    ) {
        let resolved = theme.resolvedSurfaceMaterial(for: region, accessibility: accessibility)
        guard resolved != lastAppliedMaterial else { return }
        lastAppliedMaterial = resolved

        switch resolved {
        case let .solid(background):
            if let existing = activeVisualEffectView {
                existing.removeFromSuperview()
                activeVisualEffectView = nil
            }
            CATransaction.withoutActions {
                tintView.layer?.backgroundColor = background.cgColor
            }

        case let .frostedGlass(resolvedRegion, tint):
            let effectView: NSVisualEffectView
            if let existing = activeVisualEffectView {
                effectView = existing
            } else {
                let created = NSVisualEffectView()
                created.translatesAutoresizingMaskIntoConstraints = false
                addSubview(created, positioned: .below, relativeTo: tintView)
                NSLayoutConstraint.activate([
                    created.topAnchor.constraint(equalTo: topAnchor),
                    created.leadingAnchor.constraint(equalTo: leadingAnchor),
                    created.trailingAnchor.constraint(equalTo: trailingAnchor),
                    created.bottomAnchor.constraint(equalTo: bottomAnchor),
                ])
                activeVisualEffectView = created
                effectView = created
            }

            effectView.blendingMode = .behindWindow
            effectView.material = resolvedRegion.visualEffectMaterial
            effectView.state = resolvedRegion.visualEffectState

            CATransaction.withoutActions {
                tintView.layer?.backgroundColor = tint.cgColor
            }
        }
    }
}

// MARK: - AppKit & Ghostty Theme Adapters

public extension MewtyTheme {
    /// Makes the system's own controls match the theme.
    var appearance: NSAppearance? {
        NSAppearance(named: isDark ? .darkAqua : .aqua)
    }

    var activeTabNSFontWeight: NSFont.Weight {
        switch tabActiveWeight {
        case ..<450: .regular
        case 450 ..< 550: .medium
        case 550 ..< 650: .semibold
        default: .bold
        }
    }

    /// Status dot `NSColor` using the theme's semantic tokens.
    func statusColor(for status: AgentStatus) -> NSColor {
        dotColor(for: status).nsColor
    }

    /// Tab-aware status dot `NSColor` respecting `hasCompletedTurn`.
    func statusColor(
        for status: AgentStatus,
        agentKind: AgentKind,
        hasCompletedTurn: Bool = false
    ) -> NSColor {
        dotColor(for: status, agentKind: agentKind, hasCompletedTurn: hasCompletedTurn).nsColor
    }

    /// Subagent status dot `NSColor`.
    func subagentStatusColor(for state: SubagentState) -> NSColor {
        subagentDotColor(for: state).nsColor
    }

    /// Builds a solid Ghostty `TerminalConfiguration` applying this theme's terminal colors,
    /// 16-color ANSI palette, cursor, and selection (`background-opacity = 1` always).
    func makeGhosttyConfiguration() -> TerminalConfiguration {
        TerminalConfiguration { builder in
            builder.withBackground(terminalBackground.hexRGB)
            builder.withForeground(terminalForeground.hexRGB)
            builder.withBackgroundOpacity(1.0)
            if let cursorColor {
                builder.withCursorColor(cursorColor.hexRGB)
            }
            if let cursorTextColor {
                builder.withCursorText(cursorTextColor.hexRGB)
            }
            if let selectionBackground {
                builder.withSelectionBackground(selectionBackground.hexRGB)
            }
            if let selectionForeground {
                builder.withSelectionForeground(selectionForeground.hexRGB)
            }
            for (index, color) in terminalPalette.prefix(16).enumerated() {
                builder.withPalette(index, color: color.hexRGB)
            }
        }
    }
}
