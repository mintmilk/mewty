import AppKit
import Foundation
import GhosttyTerminal

// MARK: - AppKit Color Adapters

public extension MewtyColor {
    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    var cgColor: CGColor {
        nsColor.cgColor
    }
}

// MARK: - AppKit Visual Effect Material Adapters

public extension MewtyMaterial {
    var windowVisualEffectMaterial: NSVisualEffectView.Material? {
        switch self {
        case .none: nil
        case .vibrancyThin: .hudWindow
        case .vibrancyRegular: .underWindowBackground
        case .vibrancyThick: .popover
        case .glass: .fullScreenUI
        }
    }

    var sidebarVisualEffectMaterial: NSVisualEffectView.Material? {
        switch self {
        case .none: nil
        case .vibrancyThin: .hudWindow
        case .vibrancyRegular: .sidebar
        case .vibrancyThick: .headerView
        case .glass: .popover
        }
    }
}

// MARK: - AppKit & Ghostty Theme Adapters

public extension MewtyTheme {
    var activeTabNSFontWeight: NSFont.Weight {
        switch tabActiveWeight {
        case ..<450: .regular
        case 450 ..< 550: .medium
        case 550 ..< 650: .semibold
        default: .bold
        }
    }

    /// Status dot `NSColor` using the theme's semantic tokens (yellow working, green done, red intervention).
    func statusColor(for status: AgentStatus) -> NSColor {
        dotColor(for: status).nsColor
    }

    /// Tab-aware status dot `NSColor` keeping idle plain shell tabs quiet while coding agents
    /// render green when completed, yellow when working, and red when intervention is needed.
    func statusColor(for status: AgentStatus, agentKind: AgentKind) -> NSColor {
        dotColor(for: status, agentKind: agentKind).nsColor
    }

    /// Subagent status dot `NSColor` matching `subagentDotColor(for:)`.
    func subagentStatusColor(for node: SubagentNode) -> NSColor {
        subagentDotColor(for: node).nsColor
    }

    /// Builds a Ghostty `TerminalConfiguration` applying this theme's terminal colors,
    /// 16-color ANSI palette, cursor, selection, and background opacity.
    func makeGhosttyConfiguration(opacityOverridePercent: Int = 100) -> TerminalConfiguration {
        let range = MewtySettingsValues.opacityRange
        let clampedOverride = min(max(opacityOverridePercent, range.lowerBound), range.upperBound)
        let resolvedOpacity: Double = terminalBackgroundIsTransparent
            ? 0.0
            : terminalBackground.alpha * Double(clampedOverride) / 100.0

        return TerminalConfiguration { builder in
            builder.withBackground(terminalBackground.hexRGB)
            builder.withForeground(terminalForeground.hexRGB)
            builder.withBackgroundOpacity(resolvedOpacity)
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
