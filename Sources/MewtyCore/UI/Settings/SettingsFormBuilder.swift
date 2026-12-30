import AppKit
import Foundation

/// Constructs native AppKit Settings sections, grouped `NSBox` containers, and rows using
/// macOS semantic colors (`NSColor.labelColor`, `secondaryLabelColor`, `controlBackgroundColor`,
/// `separatorColor`) and standard AppKit controls.
@MainActor
final class SettingsFormBuilder {
    var activeSearchQuery: String = ""

    private(set) var searchableRows: [NativeSettingsRowView] = []
    private(set) var expandableRows: [SettingsExpandableRowView] = []

    func reset(searchQuery: String) {
        activeSearchQuery = searchQuery
        searchableRows.removeAll()
        expandableRows.removeAll()
    }

    func registerExpandableRow(_ row: SettingsExpandableRowView) {
        expandableRows.append(row)
        if !activeSearchQuery.isEmpty {
            row.applySearchQuery(activeSearchQuery)
        }
    }

    func updateSearchHighlights(query: String) {
        activeSearchQuery = query
        for row in searchableRows {
            row.setSearchMatch(row.matchesSearchQuery(query))
        }
        for expandable in expandableRows {
            expandable.applySearchQuery(query)
        }
    }

    // MARK: - Section & Group Builders

    func addPageTitle(_ text: String, to stack: NSStackView) {
        let title = NSTextField(labelWithString: text)
        title.font = .systemFont(ofSize: 20, weight: .semibold)
        title.textColor = .labelColor
        title.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(title)
        stack.setCustomSpacing(16, after: title)
    }

    func addSubsectionHeading(_ text: String, to stack: NSStackView, topGap: Bool = false) {
        if topGap, let last = stack.arrangedSubviews.last {
            stack.setCustomSpacing(22, after: last)
        }
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .labelColor
        label.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(label)
        stack.setCustomSpacing(8, after: label)
    }

    func makeGroupBox() -> NSBox {
        let box = NSBox()
        box.boxType = .custom
        box.borderWidth = 0.75
        box.cornerRadius = 10
        box.fillColor = .controlBackgroundColor
        box.borderColor = .separatorColor
        box.contentViewMargins = .zero
        box.translatesAutoresizingMaskIntoConstraints = false
        return box
    }

    func addCard(
        to detailStack: NSStackView,
        headerAccessory: NSView? = nil,
        rows: [NSView]
    ) {
        let box = makeGroupBox()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        box.contentView?.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: box.topAnchor, constant: 2),
            stack.leadingAnchor.constraint(equalTo: box.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: box.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -2),
        ])

        if let headerAccessory {
            stack.addArrangedSubview(headerAccessory)
            headerAccessory.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            let sep = makeSeparator()
            stack.addArrangedSubview(sep)
            sep.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        for (rowIdx, row) in rows.enumerated() {
            if rowIdx > 0 {
                let sep = makeSeparator(inset: 16)
                stack.addArrangedSubview(sep)
                sep.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
                if let settingsRow = row as? NativeSettingsRowView {
                    settingsRow.precedingDivider = sep
                }
            }
            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        detailStack.addArrangedSubview(box)
        box.widthAnchor.constraint(equalTo: detailStack.widthAnchor).isActive = true
    }

    private func makeSeparator(inset: CGFloat = 0) -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        let sep = NSBox()
        sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(sep)
        NSLayoutConstraint.activate([
            container.heightAnchor.constraint(equalToConstant: 1),
            sep.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: inset),
            sep.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -inset),
            sep.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        return container
    }

    // MARK: - Native Control Row Builders

    func makeToggleRow(
        title: String,
        subtitle: String,
        isOn: Bool,
        onToggle: @escaping (Bool) -> Void
    ) -> NativeSettingsRowView {
        let toggle = NativeSettingsSwitch(isOn: isOn, accessibilityLabel: title, onToggle: onToggle)
        return makeControlRow(title: title, subtitle: subtitle, control: toggle)
    }

    func makePopUpRow(
        title: String,
        subtitle: String,
        options: [String],
        selectedIndex: Int,
        onSelectIndex: @escaping (Int) -> Void
    ) -> NativeSettingsRowView {
        let popup = NativeSettingsPopUp(
            titles: options,
            selectedIndex: selectedIndex,
            accessibilityLabel: title,
            onSelectIndex: onSelectIndex
        )
        return makeControlRow(title: title, subtitle: subtitle, control: popup)
    }

    func makeSegmentedRowWithSubtitleRef(
        title: String,
        subtitle: String,
        options: [String],
        selectedIndex: Int,
        onSelectIndex: @escaping (Int) -> Void
    ) -> (row: NativeSettingsRowView, subtitleLabel: NSTextField) {
        let seg = NativeSettingsSegmentedControl(
            titles: options,
            selectedIndex: selectedIndex,
            accessibilityLabel: title,
            onSelectIndex: onSelectIndex
        )
        return makeControlRowWithSubtitleRef(
            title: title,
            subtitle: subtitle,
            control: seg
        )
    }

    func makeSegmentedRow(
        title: String,
        subtitle: String,
        options: [String],
        selectedIndex: Int,
        onSelectIndex: @escaping (Int) -> Void
    ) -> NativeSettingsRowView {
        makeSegmentedRowWithSubtitleRef(
            title: title,
            subtitle: subtitle,
            options: options,
            selectedIndex: selectedIndex,
            onSelectIndex: onSelectIndex
        ).row
    }

    func makeSliderRow(
        title: String,
        subtitle: String,
        values: [Double],
        selectedValue: Double,
        formatValue: @escaping (Double) -> String,
        onChange: @escaping (Double) -> Void
    ) -> NativeSettingsRowView {
        let slider = NativeSettingsSteppedSlider(
            values: values,
            selectedValue: selectedValue,
            formatValue: formatValue,
            accessibilityLabel: title,
            onChange: onChange
        )
        return makeControlRow(title: title, subtitle: subtitle, control: slider)
    }

    func makeControlRow(
        title: String,
        subtitle: String,
        control: NSView
    ) -> NativeSettingsRowView {
        makeControlRowWithSubtitleRef(
            title: title,
            subtitle: subtitle,
            control: control
        ).row
    }

    func makeControlRowWithSubtitleRef(
        title: String,
        subtitle: String,
        control: NSView,
        leadingInset: CGFloat = 16,
        extraSearchText: String? = nil,
        registerInFormBuilder: Bool = true
    ) -> (row: NativeSettingsRowView, subtitleLabel: NSTextField) {
        let searchableText = [title, subtitle, extraSearchText]
            .compactMap { $0 }
            .joined(separator: " ")
        let isMatch = !activeSearchQuery.isEmpty && searchableText.lowercased().contains(activeSearchQuery)
        let row = NativeSettingsRowView(isSearchMatch: isMatch, searchableText: searchableText)

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .regular)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        let subtitleLabel = NSTextField(wrappingLabelWithString: subtitle)
        subtitleLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.maximumNumberOfLines = 2
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        control.translatesAutoresizingMaskIntoConstraints = false
        control.setContentHuggingPriority(.required, for: .horizontal)
        control.setContentCompressionResistancePriority(.required, for: .horizontal)

        row.addSubview(titleLabel)
        row.addSubview(subtitleLabel)
        row.addSubview(control)

        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 56),

            titleLabel.topAnchor.constraint(equalTo: row.topAnchor, constant: 11),
            titleLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: leadingInset),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: control.leadingAnchor, constant: -14),

            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            subtitleLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: leadingInset),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: control.leadingAnchor, constant: -14),
            subtitleLabel.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -11),

            control.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -16),
            control.centerYAnchor.constraint(equalTo: row.centerYAnchor),
        ])

        if registerInFormBuilder {
            searchableRows.append(row)
        }
        return (row, subtitleLabel)
    }
}
