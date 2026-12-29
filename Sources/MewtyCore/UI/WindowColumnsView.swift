import AppKit

/// Puts the sidebar, the terminal, and the details panel side by side, and draws a line between them
/// where the theme has one.
@MainActor
final class WindowColumnsView: NSView {
    private let sidebar: NSView
    private let details: NSView
    private let leftDivider = NSView()
    private let rightDivider = NSView()

    private let sidebarWidth: NSLayoutConstraint
    private let detailsWidth: NSLayoutConstraint
    private let leftDividerWidth: NSLayoutConstraint
    private let rightDividerWidth: NSLayoutConstraint

    init(sidebar: NSView, stage: NSView, details: NSView) {
        self.sidebar = sidebar
        self.details = details
        sidebarWidth = sidebar.widthAnchor.constraint(equalToConstant: 0)
        detailsWidth = details.widthAnchor.constraint(equalToConstant: 0)
        leftDividerWidth = leftDivider.widthAnchor.constraint(equalToConstant: 0)
        rightDividerWidth = rightDivider.widthAnchor.constraint(equalToConstant: 0)
        super.init(frame: .zero)

        wantsLayer = true
        var leading = leadingAnchor
        for column in [sidebar, leftDivider, stage, rightDivider, details] {
            column.translatesAutoresizingMaskIntoConstraints = false
            addSubview(column)
            NSLayoutConstraint.activate([
                column.topAnchor.constraint(equalTo: topAnchor),
                column.bottomAnchor.constraint(equalTo: bottomAnchor),
                column.leadingAnchor.constraint(equalTo: leading),
            ])
            leading = column.trailingAnchor
        }
        leftDivider.wantsLayer = true
        rightDivider.wantsLayer = true
        NSLayoutConstraint.activate([
            details.trailingAnchor.constraint(equalTo: trailingAnchor),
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
    func show(sidebar: CGFloat?, details: CGFloat?, theme: MewtyTheme) -> Bool {
        let previous = (sidebarWidth.constant, detailsWidth.constant)
        sidebarWidth.constant = sidebar ?? 0
        detailsWidth.constant = details ?? 0
        CATransaction.withoutActions {
            layer?.backgroundColor = theme.windowBackground.cgColor
            show(leftDivider, leftDividerWidth, in: sidebar == nil ? nil : theme.sidebarDividerColor)
            show(rightDivider, rightDividerWidth, in: details == nil ? nil : theme.detailsDividerColor)
        }
        return previous != (sidebarWidth.constant, detailsWidth.constant)
    }

    private func show(_ divider: NSView, _ width: NSLayoutConstraint, in color: MewtyColor?) {
        divider.isHidden = color == nil
        width.constant = color == nil ? 0 : 1
        if let color {
            divider.layer?.backgroundColor = color.cgColor
        }
    }
}
