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
    func subagentStatusColor(for state: SubagentState) -> NSColor {
        subagentDotColor(for: state).nsColor
    }

    /// Builds a solid Ghostty `TerminalConfiguration` applying this theme's terminal colors,
    /// 16-color ANSI palette, cursor, and selection.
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
