import AppKit
import Foundation
import GhosttyTerminal
import OSLog

/// Owns the single shared `TerminalController` (`ghostty_app_t`) for the entire Wisp process.
/// Sharing one controller across all tabs minimizes font atlas, config, and runtime overhead.
@MainActor
public final class GhosttyRuntime {
    public static let shared = GhosttyRuntime()

    private static let logger = Logger(subsystem: "dev.wisp.terminal", category: "GhosttyRuntime")

    public let controller: TerminalController
    public private(set) var loadedConfigFiles: [URL]
    public private(set) var droppedConfigLines: [GhosttyDroppedConfigLine]

    public var backgroundColor: NSColor {
        let c = controller.backgroundColor
        return NSColor(
            srgbRed: CGFloat(c.red) / 255.0,
            green: CGFloat(c.green) / 255.0,
            blue: CGFloat(c.blue) / 255.0,
            alpha: 1.0
        )
    }

    /// Relative luminance heuristic so window chrome matches the terminal's theme polarity.
    public var isDarkBackground: Bool {
        let c = controller.backgroundColor
        let luminance = (0.2126 * Double(c.red) + 0.7152 * Double(c.green) + 0.0722 * Double(c.blue)) / 255.0
        return luminance < 0.5
    }

    private init() {
        let initial = GhosttyConfigLoader.buildMergedConfig()
        loadedConfigFiles = initial.loadedUserFiles
        droppedConfigLines = []

        // Pass an empty `TerminalTheme()` so Ghostty's own defaults and the user's
        // local Ghostty color config are never overwritten by `TerminalTheme.default`.
        let ctrl = TerminalController(
            configSource: .generated(initial.mergedConfig),
            theme: TerminalTheme(),
            terminalConfiguration: TerminalConfiguration()
        )

        if let issue = ctrl.lastConfigurationIssue {
            Self.logger.warning("Initial Ghostty config had diagnostics; sanitizing offending lines: \(issue, privacy: .public)")
            let sanitized = GhosttyConfigLoader.sanitize(
                configText: initial.mergedConfig,
                loadedUserFiles: initial.loadedUserFiles
            )
            droppedConfigLines = sanitized.droppedLines
            for dropped in sanitized.droppedLines {
                Self.logger.notice("Dropped incompatible Ghostty config line: \(dropped.line, privacy: .public) -> \(dropped.diagnostics.joined(separator: "; "), privacy: .public)")
            }
            _ = ctrl.updateConfigSource(.generated(sanitized.mergedConfig))
        }

        controller = ctrl
        syncColorSchemeWithSystem()
    }

    public func syncColorSchemeWithSystem() {
        let scheme: TerminalColorScheme = isDarkBackground ? .dark : .light
        controller.setColorScheme(scheme)
    }
}
