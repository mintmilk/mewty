import AppKit
import Foundation

// MARK: - Native Key-Value Metadata List for Expandable Settings Drawers

@MainActor
final class SettingsMetadataListView: NSView {
    private struct EntryViews {
        let keyLabel: NSTextField
        let valueLabel: NSTextField
    }

    private let stack = NSStackView()
    private var entries: [EntryViews] = []

    init(
        items: [(key: String, value: String, monospaced: Bool)],
        leadingInset: CGFloat = 34
    ) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingInset),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])

        for item in items {
            let row = NSView()
            row.translatesAutoresizingMaskIntoConstraints = false

            let keyLabel = NSTextField(labelWithString: item.key)
            keyLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
            keyLabel.textColor = .tertiaryLabelColor
            keyLabel.lineBreakMode = .byTruncatingTail
            keyLabel.translatesAutoresizingMaskIntoConstraints = false

            let valueLabel = NSTextField(labelWithString: item.value)
            valueLabel.font = item.monospaced
                ? .monospacedSystemFont(ofSize: 11.5, weight: .regular)
                : .systemFont(ofSize: 11.5, weight: .regular)
            valueLabel.textColor = .secondaryLabelColor
            valueLabel.lineBreakMode = .byTruncatingMiddle
            valueLabel.isSelectable = true
            valueLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            valueLabel.translatesAutoresizingMaskIntoConstraints = false

            row.addSubview(keyLabel)
            row.addSubview(valueLabel)

            NSLayoutConstraint.activate([
                keyLabel.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                keyLabel.widthAnchor.constraint(equalToConstant: 104),
                keyLabel.topAnchor.constraint(equalTo: row.topAnchor),
                keyLabel.bottomAnchor.constraint(equalTo: row.bottomAnchor),

                valueLabel.leadingAnchor.constraint(equalTo: keyLabel.trailingAnchor, constant: 10),
                valueLabel.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                valueLabel.centerYAnchor.constraint(equalTo: keyLabel.centerYAnchor),
            ])

            stack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            entries.append(EntryViews(keyLabel: keyLabel, valueLabel: valueLabel))
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateValue(_ value: String, at index: Int) {
        guard entries.indices.contains(index) else { return }
        if entries[index].valueLabel.stringValue != value {
            entries[index].valueLabel.stringValue = value
        }
    }
}

// MARK: - Native Disclosure Accordion Row

@MainActor
final class SettingsExpandableRowView: NSView {
    static let contentLeadingInset: CGFloat = 34

    var onExpandedChange: ((Bool) -> Void)?
    private(set) var isExpanded: Bool = false

    let subtitleLabel: NSTextField
    private let titleText: String
    private var headerSearchText: String
    private var drawerSearchText: String
    private var manualExpandedState: Bool
    private var isSearchExpanded: Bool = false

    private let stack = NSStackView()
    private let headerView = NSView()
    private let searchAccentBar = NSView()
    private let disclosureButton = NSButton()
    private let drawerDivider = NSBox()
    private let drawerContainer = NSView()
    private let drawerSearchableRows: [NativeSettingsRowView]

    init(
        title: String,
        subtitle: String,
        trailingControl: NSView,
        drawerViews: [NSView],
        drawerSearchableRows: [NativeSettingsRowView],
        extraHeaderSearchText: String = "",
        extraDrawerSearchText: String = "",
        initiallyExpanded: Bool = false
    ) {
        self.titleText = title
        self.subtitleLabel = NSTextField(wrappingLabelWithString: subtitle)
        self.headerSearchText = "\(title) \(subtitle) \(extraHeaderSearchText)".lowercased()
        self.drawerSearchText = extraDrawerSearchText.lowercased()
        self.drawerSearchableRows = drawerSearchableRows
        self.manualExpandedState = initiallyExpanded
        self.isExpanded = initiallyExpanded

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.detachesHiddenViews = true
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        // Header
        headerView.translatesAutoresizingMaskIntoConstraints = false
        searchAccentBar.wantsLayer = true
        searchAccentBar.layer?.cornerRadius = 1.5
        searchAccentBar.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        searchAccentBar.isHidden = true
        searchAccentBar.translatesAutoresizingMaskIntoConstraints = false
        headerView.addSubview(searchAccentBar)

        disclosureButton.bezelStyle = .disclosure
        disclosureButton.setButtonType(.pushOnPushOff)
        disclosureButton.title = ""
        disclosureButton.state = initiallyExpanded ? .on : .off
        disclosureButton.translatesAutoresizingMaskIntoConstraints = false
        disclosureButton.setAccessibilityLabel("Toggle \(title) details")
        disclosureButton.target = self
        disclosureButton.action = #selector(handleDisclosureToggle)
        headerView.addSubview(disclosureButton)

        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        subtitleLabel.font = .systemFont(ofSize: 11.5, weight: .regular)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.maximumNumberOfLines = 2
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

        trailingControl.translatesAutoresizingMaskIntoConstraints = false
        trailingControl.setContentHuggingPriority(.required, for: .horizontal)
        trailingControl.setContentCompressionResistancePriority(.required, for: .horizontal)

        headerView.addSubview(titleLabel)
        headerView.addSubview(subtitleLabel)
        headerView.addSubview(trailingControl)

        let headerClick = NSClickGestureRecognizer(target: self, action: #selector(handleHeaderClick(_:)))
        headerView.addGestureRecognizer(headerClick)

        NSLayoutConstraint.activate([
            headerView.heightAnchor.constraint(greaterThanOrEqualToConstant: 56),

            searchAccentBar.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 4),
            searchAccentBar.topAnchor.constraint(equalTo: headerView.topAnchor, constant: 10),
            searchAccentBar.bottomAnchor.constraint(equalTo: headerView.bottomAnchor, constant: -10),
            searchAccentBar.widthAnchor.constraint(equalToConstant: 3),

            disclosureButton.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 12),
            disclosureButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),

            titleLabel.topAnchor.constraint(equalTo: headerView.topAnchor, constant: 11),
            titleLabel.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: Self.contentLeadingInset),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingControl.leadingAnchor, constant: -14),

            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 2),
            subtitleLabel.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: Self.contentLeadingInset),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingControl.leadingAnchor, constant: -14),
            subtitleLabel.bottomAnchor.constraint(equalTo: headerView.bottomAnchor, constant: -11),

            trailingControl.trailingAnchor.constraint(equalTo: headerView.trailingAnchor, constant: -16),
            trailingControl.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
        ])

        stack.addArrangedSubview(headerView)
        headerView.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Drawer divider + container
        drawerDivider.boxType = .separator
        drawerDivider.translatesAutoresizingMaskIntoConstraints = false
        drawerDivider.isHidden = !initiallyExpanded
        stack.addArrangedSubview(drawerDivider)
        drawerDivider.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        drawerContainer.translatesAutoresizingMaskIntoConstraints = false
        drawerContainer.isHidden = !initiallyExpanded
        let drawerStack = NSStackView()
        drawerStack.orientation = .vertical
        drawerStack.alignment = .leading
        drawerStack.spacing = 0
        drawerStack.translatesAutoresizingMaskIntoConstraints = false
        drawerContainer.addSubview(drawerStack)

        NSLayoutConstraint.activate([
            drawerStack.topAnchor.constraint(equalTo: drawerContainer.topAnchor),
            drawerStack.leadingAnchor.constraint(equalTo: drawerContainer.leadingAnchor),
            drawerStack.trailingAnchor.constraint(equalTo: drawerContainer.trailingAnchor),
            drawerStack.bottomAnchor.constraint(equalTo: drawerContainer.bottomAnchor),
        ])

        for (idx, view) in drawerViews.enumerated() {
            if idx > 0 {
                let sep = NSBox()
                sep.boxType = .separator
                sep.translatesAutoresizingMaskIntoConstraints = false
                drawerStack.addArrangedSubview(sep)
                sep.widthAnchor.constraint(equalTo: drawerStack.widthAnchor).isActive = true
            }
            drawerStack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: drawerStack.widthAnchor).isActive = true
        }

        stack.addArrangedSubview(drawerContainer)
        drawerContainer.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func toggleExpanded() {
        setExpanded(!isExpanded, userInitiated: true)
    }

    func updateSearchableText(subtitle: String, extraHeader: String, extraDrawer: String) {
        headerSearchText = "\(titleText) \(subtitle) \(extraHeader)".lowercased()
        drawerSearchText = extraDrawer.lowercased()
    }

    func applySearchQuery(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.isEmpty {
            searchAccentBar.isHidden = true
            for row in drawerSearchableRows {
                row.setSearchMatch(false)
            }
            if isSearchExpanded {
                isSearchExpanded = false
                setExpanded(manualExpandedState, userInitiated: false)
            }
            return
        }

        let headerMatched = headerSearchText.contains(trimmed)
        var drawerMatched = drawerSearchText.contains(trimmed)
        for row in drawerSearchableRows {
            let matched = row.matchesSearchQuery(trimmed)
            row.setSearchMatch(matched)
            if matched {
                drawerMatched = true
            }
        }

        searchAccentBar.isHidden = !(headerMatched || drawerMatched)
        if drawerMatched {
            if !isExpanded {
                isSearchExpanded = true
                setExpanded(true, userInitiated: false)
            }
        } else if isSearchExpanded {
            isSearchExpanded = false
            setExpanded(manualExpandedState, userInitiated: false)
        }
    }

    private func setExpanded(_ expanded: Bool, userInitiated: Bool) {
        if userInitiated {
            manualExpandedState = expanded
            isSearchExpanded = false
        }
        guard isExpanded != expanded else { return }
        isExpanded = expanded
        disclosureButton.state = expanded ? .on : .off
        drawerDivider.isHidden = !expanded
        drawerContainer.isHidden = !expanded
        if userInitiated {
            onExpandedChange?(expanded)
        }
    }

    @objc private func handleDisclosureToggle() {
        window?.commitActiveTextEditor()
        setExpanded(disclosureButton.state == .on, userInitiated: true)
    }

    @objc private func handleHeaderClick(_ recognizer: NSClickGestureRecognizer) {
        let pt = recognizer.location(in: headerView)
        if let hit = headerView.hitTest(pt), hit is NSControl, hit !== disclosureButton {
            return
        }
        window?.commitActiveTextEditor()
        toggleExpanded()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            searchAccentBar.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        }
    }
}
