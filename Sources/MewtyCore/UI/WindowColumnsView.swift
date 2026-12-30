import AppKit

/// Pure terminal-first column allocation solver shared by `WindowColumnsView`,
/// `MainWindowController`, and unit tests.
///
/// Guarantees the terminal stage always receives readable horizontal space without mutating
/// the user's manual sidebar/details preferences:
/// 1. When both panels fit alongside `minTerminalWidth`, both stay shown.
/// 2. If space is tight, Details auto-collapses FIRST.
/// 3. If space is still tighter than `minTerminalWidth`, left rail auto-collapses SECOND.
/// 4. When the window widens (or font size decreases), panels automatically restore.
/// 5. A panel the user has just opened stays, and the other one gives way instead.
public struct WindowColumnsLayout: Equatable, Sendable {
    public enum SidePanel: Sendable { case sidebar, details }

    public let sidebarWidth: CGFloat?
    public let detailsWidth: CGFloat?
    public let terminalWidth: CGFloat

    public var showsSidebar: Bool { sidebarWidth != nil }
    public var showsDetails: Bool { detailsWidth != nil }

    /// Computes a minimum usable terminal width in points based on the active terminal font's
    /// approximate cell advance width (targeting ~40 columns while keeping a sensible floor/cap).
    public static func minimumTerminalWidth(forFontPointSize pointSize: CGFloat) -> CGFloat {
        let clampedFont = min(max(pointSize.isFinite ? pointSize : 13, 9), 28)
        let approxCellWidth = ceil(clampedFont * 0.62)
        // At 13pt: 360pt; at 20pt: 520pt, the cap, which stays below the minimum window width
        // (560pt) so that terminal-only mode always fits without overflow.
        return min(max(320, approxCellWidth * 40), 520)
    }

    public static func resolve(
        availableWidth: CGFloat,
        wantSidebar: Bool,
        preferredSidebarWidth: CGFloat,
        wantDetails: Bool,
        preferredDetailsWidth: CGFloat,
        hasSidebarDivider: Bool,
        hasDetailsDivider: Bool,
        minTerminalWidth: CGFloat,
        keeping keptPanel: SidePanel? = nil
    ) -> WindowColumnsLayout {
        let safeWidth = max(0, availableWidth.isFinite ? availableWidth : 0)
        let clampedSidebar = max(0, preferredSidebarWidth)
        let clampedDetails = max(0, preferredDetailsWidth)
        let leftDiv: CGFloat = hasSidebarDivider ? 1 : 0
        let rightDiv: CGFloat = hasDetailsDivider ? 1 : 0

        var showSidebar = wantSidebar && clampedSidebar > 0
        var showDetails = wantDetails && clampedDetails > 0

        func chromeWidth(sidebar: Bool, details: Bool) -> CGFloat {
            (sidebar ? clampedSidebar + leftDiv : 0)
                + (details ? clampedDetails + rightDiv : 0)
        }

        // Step 1: Auto-collapse Details FIRST if terminal would drop below minTerminalWidth.
        if showDetails, keptPanel != .details, safeWidth - chromeWidth(sidebar: showSidebar, details: true) < minTerminalWidth {
            showDetails = false
        }

        // Step 2: Auto-collapse left rail SECOND if terminal STILL drops below minTerminalWidth.
        if showSidebar, keptPanel != .sidebar, safeWidth - chromeWidth(sidebar: true, details: showDetails) < minTerminalWidth {
            showSidebar = false
        }

        let usedChrome = chromeWidth(sidebar: showSidebar, details: showDetails)
        let terminalWidth = max(0, safeWidth - usedChrome)

        return WindowColumnsLayout(
            sidebarWidth: showSidebar ? clampedSidebar : nil,
            detailsWidth: showDetails ? clampedDetails : nil,
            terminalWidth: terminalWidth
        )
    }
}

/// Puts the sidebar, the terminal, and the details panel side by side, and draws a line between them
/// where the theme has one. Keeps the root clear whenever frosted-glass sidebars are active so the
/// root layer never blocks behind-window vibrancy while the center terminal stage remains solid.
///
/// The controls inside a panel keep it wider than zero, so a hidden panel is not squeezed into the
/// window: it lies outside the edge, and the terminal takes the edge instead.
@MainActor
final class WindowColumnsView: NSView {
    private let sidebar: NSView
    private let stage: NSView
    private let details: NSView
    private let leftDivider = NSView()
    private let rightDivider = NSView()

    private let sidebarWidth: NSLayoutConstraint
    private let detailsWidth: NSLayoutConstraint
    private let leftDividerWidth: NSLayoutConstraint
    private let rightDividerWidth: NSLayoutConstraint

    private lazy var sidebarAtEdge = sidebar.leadingAnchor.constraint(equalTo: leadingAnchor)
    private lazy var stageAtLeadingEdge = stage.leadingAnchor.constraint(equalTo: leadingAnchor)
    private lazy var detailsAtEdge = details.trailingAnchor.constraint(equalTo: trailingAnchor)
    private lazy var stageAtTrailingEdge = stage.trailingAnchor.constraint(equalTo: trailingAnchor)

    private(set) var currentSidebarWidth: CGFloat = 0
    private(set) var currentDetailsWidth: CGFloat = 0

    init(sidebar: NSView, stage: NSView, details: NSView) {
        self.sidebar = sidebar
        self.stage = stage
        self.details = details
        sidebarWidth = sidebar.widthAnchor.constraint(equalToConstant: 0)
        sidebarWidth.priority = .init(999)
        detailsWidth = details.widthAnchor.constraint(equalToConstant: 0)
        detailsWidth.priority = .init(999)
        leftDividerWidth = leftDivider.widthAnchor.constraint(equalToConstant: 0)
        rightDividerWidth = rightDivider.widthAnchor.constraint(equalToConstant: 0)
        super.init(frame: .zero)

        wantsLayer = true
        var previous: NSView?
        for column in [sidebar, leftDivider, stage, rightDivider, details] {
            column.translatesAutoresizingMaskIntoConstraints = false
            addSubview(column)
            NSLayoutConstraint.activate([
                column.topAnchor.constraint(equalTo: topAnchor),
                column.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            if let previous {
                column.leadingAnchor.constraint(equalTo: previous.trailingAnchor).isActive = true
            }
            previous = column
        }
        leftDivider.wantsLayer = true
        rightDivider.wantsLayer = true
        NSLayoutConstraint.activate([
            stageAtLeadingEdge, stageAtTrailingEdge,
            sidebarWidth, detailsWidth, leftDividerWidth, rightDividerWidth,
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// - Parameters:
    ///   - sidebar: The width of the sidebar, or `nil` to leave it out.
    ///   - details: The width of the details panel, or `nil` to leave it out.
    /// - Returns: Whether a column became wider or narrower.
    @discardableResult
    func show(
        sidebar: CGFloat?,
        details: CGFloat?,
        theme: MewtyTheme,
        accessibility: AccessibilityDisplayOptions = .current
    ) -> Bool {
        let previous = (sidebarWidth.constant, detailsWidth.constant)
        let resolvedSidebar = sidebar ?? 0
        let resolvedDetails = details ?? 0
        sidebarWidth.constant = resolvedSidebar
        detailsWidth.constant = resolvedDetails
        currentSidebarWidth = resolvedSidebar
        currentDetailsWidth = resolvedDetails
        giveEdge(to: sidebarAtEdge, or: stageAtLeadingEdge, panelIsShown: sidebar != nil)
        giveEdge(to: detailsAtEdge, or: stageAtTrailingEdge, panelIsShown: details != nil)
        let usesGlass = theme.usesFrostedGlass(accessibility: accessibility)
        CATransaction.withoutActions {
            layer?.backgroundColor = usesGlass ? NSColor.clear.cgColor : theme.windowBackground.cgColor
            show(leftDivider, leftDividerWidth, in: sidebar == nil ? nil : theme.sidebarDividerColor)
            show(rightDivider, rightDividerWidth, in: details == nil ? nil : theme.detailsDividerColor)
        }
        return previous != (sidebarWidth.constant, detailsWidth.constant)
    }

    private func giveEdge(to panel: NSLayoutConstraint, or stage: NSLayoutConstraint, panelIsShown: Bool) {
        // The two contradict each other, so the old one has to go first.
        (panelIsShown ? stage : panel).isActive = false
        (panelIsShown ? panel : stage).isActive = true
    }

    private func show(_ divider: NSView, _ width: NSLayoutConstraint, in color: MewtyColor?) {
        divider.isHidden = color == nil
        width.constant = color == nil ? 0 : 1
        if let color {
            divider.layer?.backgroundColor = color.cgColor
        }
    }
}
