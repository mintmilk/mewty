import AppKit

/// Shows a list as full-width rows of a stack view and reuses the rows by position, hiding those left over.
/// For items that must keep their row when the list changes, see `StackRowList`.
@MainActor
final class StackRowPool<Row: NSView> {
    private static var retainedRows: Int { 32 }

    private let stackView: NSStackView
    /// Every row there is, with the hidden ones at the end.
    private(set) var rows: [Row] = []
    private var visibleCount = 0

    init(in stackView: NSStackView) {
        self.stackView = stackView
    }

    var visibleRows: ArraySlice<Row> {
        rows.prefix(visibleCount)
    }

    func show<Item>(_ items: [Item], makeRow: () -> Row, configure: (Row, Item) -> Void) {
        while rows.count < items.count {
            let row = makeRow()
            stackView.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stackView.widthAnchor).isActive = true
            rows.append(row)
        }
        for (row, item) in zip(rows, items) {
            configure(row, item)
            row.setHiddenIfNeeded(false)
        }
        hideRows(from: items.count)

        let retained = max(items.count, Self.retainedRows)
        for row in rows.dropFirst(retained) {
            stackView.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        rows.removeLast(max(0, rows.count - retained))
    }

    func hideAll() {
        hideRows(from: 0)
    }

    private func hideRows(from index: Int) {
        rows.dropFirst(index).forEach { $0.setHiddenIfNeeded(true) }
        visibleCount = index
    }
}

private extension NSView {
    func setHiddenIfNeeded(_ hidden: Bool) {
        if isHidden != hidden {
            isHidden = hidden
        }
    }
}
