import AppKit
import Foundation

// MARK: - Native AppKit Settings Controls

/// Native `NSSwitch` with closure dispatch and automatic active-editor commitment.
@MainActor
public final class NativeSettingsSwitch: NSSwitch {
    public var onToggle: ((Bool) -> Void)?

    public init(isOn: Bool, accessibilityLabel: String, onToggle: @escaping (Bool) -> Void) {
        self.onToggle = onToggle
        super.init(frame: .zero)
        controlSize = .small
        state = isOn ? .on : .off
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel(accessibilityLabel)
        target = self
        action = #selector(handleValueChanged)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func setOn(_ isOn: Bool) {
        state = isOn ? .on : .off
    }

    @objc private func handleValueChanged() {
        window?.commitActiveTextEditor()
        onToggle?(state == .on)
    }
}

/// Native `NSButton` push button with closure dispatch and automatic active-editor commitment.
@MainActor
public final class NativeSettingsButton: NSButton {
    public enum Role: Equatable, Sendable {
        case standard
        case primary
        case destructive
    }

    public var onClick: (() -> Void)?

    public init(
        title: String,
        role: Role = .standard,
        controlSize: NSControl.ControlSize = .regular,
        onClick: (() -> Void)? = nil
    ) {
        self.onClick = onClick
        super.init(frame: .zero)
        self.title = title
        self.controlSize = controlSize
        bezelStyle = .rounded
        setButtonType(.momentaryPushIn)
        translatesAutoresizingMaskIntoConstraints = false
        applyRole(role)
        target = self
        action = #selector(handleClick)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func applyRole(_ role: Role) {
        switch role {
        case .standard:
            hasDestructiveAction = false
            keyEquivalent = ""
            contentTintColor = nil
        case .primary:
            hasDestructiveAction = false
            keyEquivalent = ""
            contentTintColor = .controlAccentColor
        case .destructive:
            hasDestructiveAction = true
            keyEquivalent = ""
            contentTintColor = .systemRed
        }
    }

    public override func mouseDown(with event: NSEvent) {
        window?.commitActiveTextEditor()
        super.mouseDown(with: event)
    }

    @objc private func handleClick() {
        window?.commitActiveTextEditor()
        onClick?()
    }
}

/// Native `NSPopUpButton` with closure dispatch.
@MainActor
public final class NativeSettingsPopUp: NSPopUpButton {
    public var onSelectIndex: ((Int) -> Void)?

    public init(
        titles: [String],
        selectedIndex: Int,
        accessibilityLabel: String,
        onSelectIndex: @escaping (Int) -> Void
    ) {
        self.onSelectIndex = onSelectIndex
        super.init(frame: .zero, pullsDown: false)
        translatesAutoresizingMaskIntoConstraints = false
        addItems(withTitles: titles)
        if !titles.isEmpty {
            selectItem(at: min(max(selectedIndex, 0), titles.count - 1))
        }
        setAccessibilityLabel(accessibilityLabel)
        target = self
        action = #selector(handleSelectionChanged)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func handleSelectionChanged() {
        window?.commitActiveTextEditor()
        let idx = indexOfSelectedItem
        guard idx >= 0 else { return }
        onSelectIndex?(idx)
    }
}

/// Native `NSSegmentedControl` with closure dispatch and duplicate-selection suppression.
@MainActor
public final class NativeSettingsSegmentedControl: NSSegmentedControl {
    public var onSelectIndex: ((Int) -> Void)?
    private var lastSelectedIndex: Int

    public init(
        titles: [String],
        selectedIndex: Int,
        accessibilityLabel: String,
        onSelectIndex: @escaping (Int) -> Void
    ) {
        let clamped = titles.isEmpty ? -1 : min(max(selectedIndex, 0), titles.count - 1)
        self.lastSelectedIndex = clamped
        self.onSelectIndex = onSelectIndex
        super.init(frame: .zero)
        segmentCount = titles.count
        segmentStyle = .rounded
        trackingMode = .selectOne
        translatesAutoresizingMaskIntoConstraints = false
        for (idx, title) in titles.enumerated() {
            setLabel(title, forSegment: idx)
        }
        if clamped >= 0 {
            selectedSegment = clamped
        }
        setAccessibilityLabel(accessibilityLabel)
        target = self
        action = #selector(handleSelectionChanged)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func select(index: Int, notify: Bool) {
        guard segmentCount > 0 else { return }
        let clamped = min(max(index, 0), segmentCount - 1)
        guard clamped != lastSelectedIndex else { return }
        lastSelectedIndex = clamped
        selectedSegment = clamped
        if notify {
            onSelectIndex?(clamped)
        }
    }

    @objc private func handleSelectionChanged() {
        window?.commitActiveTextEditor()
        let idx = selectedSegment
        guard idx >= 0, idx != lastSelectedIndex else { return }
        lastSelectedIndex = idx
        onSelectIndex?(idx)
    }
}

/// Native rounded-bezel `NSTextField` preserving IME composition, Escape revert, and commit-on-change.
@MainActor
public final class NativeSettingsTextField: NSTextField, NSTextFieldDelegate {
    public var onCommit: ((String) -> Void)?
    private var committedValue: String

    public init(
        value: String,
        placeholder: String,
        width: CGFloat = 200,
        accessibilityLabel: String,
        onCommit: @escaping (String) -> Void
    ) {
        self.committedValue = value
        self.onCommit = onCommit
        super.init(frame: .zero)

        isBezeled = true
        bezelStyle = .roundedBezel
        isEditable = true
        isSelectable = true
        drawsBackground = true
        usesSingleLineMode = true
        lineBreakMode = .byTruncatingMiddle
        font = .systemFont(ofSize: 12.5, weight: .regular)
        stringValue = value
        placeholderString = placeholder
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel(accessibilityLabel)
        delegate = self

        widthAnchor.constraint(equalToConstant: width).isActive = true
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func setValue(_ value: String, notify: Bool = false) {
        let changed = value != committedValue
        committedValue = value
        if stringValue != value {
            stringValue = value
        }
        if notify && changed {
            onCommit?(value)
        }
    }

    public func controlTextDidEndEditing(_: Notification) {
        commitIfChanged()
    }

    public func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            if textView.hasMarkedText() {
                return false
            }
            commitIfChanged()
            window?.makeFirstResponder(nil)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            if textView.hasMarkedText() {
                return false
            }
            stringValue = committedValue
            window?.makeFirstResponder(nil)
            return true
        }
        return false
    }

    private func commitIfChanged() {
        let next = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        stringValue = next
        guard next != committedValue else { return }
        committedValue = next
        onCommit?(next)
    }
}

/// Native `NSSlider` snapped to discrete stepped values with a tabular monospaced readout label.
@MainActor
public final class NativeSettingsSteppedSlider: NSView {
    public let slider: NSSlider
    public let valueLabel: NSTextField
    public var onChange: ((Double) -> Void)?

    public private(set) var selectedIndex: Int = 0
    private let values: [Double]
    private let formatValue: (Double) -> String

    public init(
        values: [Double],
        selectedValue: Double,
        sliderWidth: CGFloat = 132,
        formatValue: @escaping (Double) -> String,
        accessibilityLabel: String,
        onChange: @escaping (Double) -> Void
    ) {
        let normalized = values.isEmpty ? [selectedValue] : values
        self.values = normalized
        self.formatValue = formatValue
        self.onChange = onChange

        let nearestIndex = Self.nearestIndex(for: selectedValue, in: normalized)
        self.selectedIndex = nearestIndex

        let maxIndex = Double(max(normalized.count - 1, 0))
        self.slider = NSSlider(
            value: Double(nearestIndex),
            minValue: 0,
            maxValue: maxIndex > 0 ? maxIndex : 1,
            target: nil,
            action: nil
        )
        // The value itself, which a config file may have set to something the slider has no stop for.
        self.valueLabel = NSTextField(labelWithString: formatValue(selectedValue))
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        slider.controlSize = .small
        slider.isContinuous = true
        slider.allowsTickMarkValuesOnly = normalized.count > 1
        slider.numberOfTickMarks = normalized.count > 1 ? normalized.count : 0
        slider.isEnabled = normalized.count > 1
        slider.setAccessibilityLabel(accessibilityLabel)
        slider.translatesAutoresizingMaskIntoConstraints = false
        slider.target = self
        slider.action = #selector(handleSliderChanged)

        valueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        valueLabel.textColor = .secondaryLabelColor
        valueLabel.alignment = .right
        valueLabel.setContentHuggingPriority(.required, for: .horizontal)
        valueLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        valueLabel.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [slider, valueLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)

        NSLayoutConstraint.activate([
            slider.widthAnchor.constraint(equalToConstant: sliderWidth),
            valueLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 58),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func setSelectedValue(_ value: Double) {
        let nextIndex = Self.nearestIndex(for: value, in: values)
        selectedIndex = nextIndex
        slider.doubleValue = Double(nextIndex)
        valueLabel.stringValue = formatValue(value)
    }

    @objc private func handleSliderChanged() {
        window?.commitActiveTextEditor()
        let rawIndex = Int(slider.doubleValue.rounded())
        let clamped = min(max(rawIndex, 0), values.count - 1)
        slider.doubleValue = Double(clamped)
        valueLabel.stringValue = formatValue(values[clamped])
        guard clamped != selectedIndex else { return }
        selectedIndex = clamped
        onChange?(values[clamped])
    }

    private static func nearestIndex(for value: Double, in values: [Double]) -> Int {
        guard !values.isEmpty else { return 0 }
        var bestIdx = 0
        var bestDist = abs(values[0] - value)
        for idx in 1 ..< values.count {
            let dist = abs(values[idx] - value)
            if dist < bestDist {
                bestDist = dist
                bestIdx = idx
            }
        }
        return bestIdx
    }
}

/// Native macOS help button (`bezelStyle = .helpButton`) showing an `NSPopover` on click.
@MainActor
final class NativeSettingsHelpButton: NSButton {
    private let helpText: String
    private var popover: NSPopover?

    init(helpText: String) {
        self.helpText = helpText
        super.init(frame: .zero)
        bezelStyle = .helpButton
        title = ""
        controlSize = .small
        toolTip = helpText
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel("Help")
        setAccessibilityHelp(helpText)
        target = self
        action = #selector(toggleHelpPopover)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func toggleHelpPopover() {
        if let popover, popover.isShown {
            popover.performClose(self)
            return
        }
        let label = NSTextField(wrappingLabelWithString: helpText)
        label.font = .systemFont(ofSize: 12)
        label.textColor = .labelColor
        label.preferredMaxLayoutWidth = 240
        label.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView()
        container.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            label.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -10),
            label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -12),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 240),
        ])

        let vc = NSViewController()
        vc.view = container
        let pop = NSPopover()
        pop.behavior = .transient
        pop.contentViewController = vc
        popover = pop
        pop.show(relativeTo: bounds, of: self, preferredEdge: .maxY)
    }
}

// MARK: - Semantic Status Badge

enum SettingsStatusTone: Equatable, Sendable {
    case positive
    case warning
    case neutral

    var color: NSColor {
        switch self {
        case .positive: .systemGreen
        case .warning: .systemOrange
        case .neutral: .secondaryLabelColor
        }
    }
}

@MainActor
final class NativeSettingsStatusBadge: NSView {
    private let dotView = StatusDotView(diameter: 6)
    private let label: NSTextField
    private var tone: SettingsStatusTone

    init(text: String, tone: SettingsStatusTone) {
        self.tone = tone
        self.label = NSTextField(labelWithString: text)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        label.font = .systemFont(ofSize: 11.5, weight: .medium)
        label.translatesAutoresizingMaskIntoConstraints = false

        addSubview(dotView)
        addSubview(label)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 20),
            dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            dotView.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyTone(tone)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(text: String, tone: SettingsStatusTone) {
        self.tone = tone
        if label.stringValue != text {
            label.stringValue = text
        }
        applyTone(tone)
    }

    private func applyTone(_ tone: SettingsStatusTone) {
        let color = tone.color
        dotView.configure(color: color)
        label.textColor = color
    }
}

// MARK: - Native Row Container & Sidebar Navigation Row

@MainActor
final class NativeSettingsRowView: NSView {
    weak var precedingDivider: NSView?
    private let searchAccentBar = NSView()
    private var searchableText: String

    init(isSearchMatch: Bool, searchableText: String) {
        self.searchableText = searchableText.lowercased()
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        searchAccentBar.wantsLayer = true
        searchAccentBar.layer?.cornerRadius = 1.5
        searchAccentBar.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        searchAccentBar.isHidden = !isSearchMatch
        searchAccentBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(searchAccentBar)

        NSLayoutConstraint.activate([
            searchAccentBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            searchAccentBar.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            searchAccentBar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            searchAccentBar.widthAnchor.constraint(equalToConstant: 3),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func matchesSearchQuery(_ query: String) -> Bool {
        !query.isEmpty && searchableText.contains(query)
    }

    func setSearchMatch(_ matched: Bool) {
        searchAccentBar.isHidden = !matched
    }

    func setRowHidden(_ hidden: Bool) {
        isHidden = hidden
        precedingDivider?.isHidden = hidden
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        effectiveAppearance.performAsCurrentDrawingAppearance {
            searchAccentBar.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        }
    }
}

@MainActor
final class NativeSettingsSidebarButton: NSButton {
    let section: SettingsSection
    var onSelect: ((SettingsSection) -> Void)?

    var isSelectedSection: Bool = false {
        didSet {
            guard isSelectedSection != oldValue else { return }
            updateVisualState()
        }
    }

    override class var cellClass: AnyClass? {
        get { SidebarCell.self }
        set {}
    }

    init(section: SettingsSection) {
        self.section = section
        super.init(frame: .zero)
        title = section.title
        image = NSImage(systemSymbolName: section.symbolName, accessibilityDescription: section.title)?
            .withSymbolConfiguration(.init(pointSize: 13.5, weight: .regular))
        imagePosition = .imageLeading
        alignment = .left
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 6
        font = .systemFont(ofSize: 13, weight: .regular)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel(section.title)

        heightAnchor.constraint(equalToConstant: 32).isActive = true

        target = self
        action = #selector(handleSelect)
        updateVisualState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Keeps the icons in one column and the titles in another, clear of the edge of the highlight.
    private final class SidebarCell: NSButtonCell {
        override func imageRect(forBounds rect: NSRect) -> NSRect {
            let size = image?.size ?? .zero
            return NSRect(x: 8 + (20 - size.width) / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height)
        }

        override func titleRect(forBounds rect: NSRect) -> NSRect {
            var title = super.titleRect(forBounds: rect)
            title.origin.x = 34
            title.size.width = rect.width - 34 - 8
            return title
        }
    }

    @objc private func handleSelect() {
        window?.commitActiveTextEditor()
        onSelect?(section)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateVisualState()
    }

    private func updateVisualState() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            if isSelectedSection {
                layer?.backgroundColor = NSColor.selectedContentBackgroundColor.withAlphaComponent(0.24).cgColor
                contentTintColor = .labelColor
                font = .systemFont(ofSize: 13, weight: .medium)
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                contentTintColor = .secondaryLabelColor
                font = .systemFont(ofSize: 13, weight: .regular)
            }
        }
        setAccessibilityValue(NSNumber(value: isSelectedSection))
    }
}
