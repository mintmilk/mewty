import AppKit

/// Shows a list of IDs as full-width rows of a stack view. An ID keeps its row for as long as it is listed.
@MainActor
final class StackRowList<ID: Hashable> {
    private let stackView: NSStackView
    private(set) var ids: [ID] = []
    private var rows: [ID: (view: NSView, width: NSLayoutConstraint)] = [:]

    init(in stackView: NSStackView) {
        self.stackView = stackView
    }

    var views: [NSView] {
        rows.values.map(\.view)
    }

    subscript(id: ID) -> NSView? {
        rows[id]?.view
    }

    /// Returns whether the rows or their order changed.
    func show(_ nextIDs: [ID], makeRow: (ID) -> NSView) -> Bool {
        guard nextIDs != ids else { return false }

        let kept = Set(nextIDs)
        for (id, row) in rows where !kept.contains(id) {
            row.width.isActive = false
            row.view.removeFromSuperview()
            rows[id] = nil
        }
        stackView.arrangedSubviews.forEach(stackView.removeArrangedSubview)
        for id in nextIDs {
            if let row = rows[id] {
                stackView.addArrangedSubview(row.view)
            } else {
                let view = makeRow(id)
                stackView.addArrangedSubview(view)
                let width = view.widthAnchor.constraint(equalTo: stackView.widthAnchor)
                width.isActive = true
                rows[id] = (view, width)
            }
        }
        ids = nextIDs
        return true
    }

    /// Returns whether the space after the row changed.
    func setSpacing(_ spacing: CGFloat, after id: ID) -> Bool {
        guard let view = self[id], stackView.customSpacing(after: view) != spacing else { return false }
        stackView.setCustomSpacing(spacing, after: view)
        return true
    }
}
