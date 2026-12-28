import AppKit
import Foundation

/// Transparent window-drag region placed in the top traffic-light zone of the left rail.
@MainActor
private final class RailDragHeaderView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.zoom(nil)
        }
    }
}

/// Flipped clip-content container so tab rows stack naturally from top to bottom.
@MainActor
private final class FlippedStackContainerView: NSView {
    override var isFlipped: Bool { true }
}

/// Ultra-minimal single conversation tab row: 3-state status dot + project/tab name + subtle 1-9 hint.
@MainActor
private final class TabRowView: NSView {
    private let tabID: UUID
    private let onSelect: (UUID) -> Void
    private let isDarkTheme: Bool

    private let dotView = NSView()
    private let titleField = NSTextField(labelWithString: "")
    private let indexField = NSTextField(labelWithString: "")
    private var isActive = false
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(tabID: UUID, isDarkTheme: Bool, onSelect: @escaping (UUID) -> Void) {
        self.tabID = tabID
        self.isDarkTheme = isDarkTheme
        self.onSelect = onSelect
        super.init(frame: .zero)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews() {
        wantsLayer = true
        layer?.cornerRadius = 6
        translatesAutoresizingMaskIntoConstraints = false

        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 3
        dotView.translatesAutoresizingMaskIntoConstraints = false

        titleField.lineBreakMode = .byTruncatingTail
        titleField.maximumNumberOfLines = 1
        titleField.cell?.truncatesLastVisibleLine = true
        titleField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleField.translatesAutoresizingMaskIntoConstraints = false

        indexField.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        indexField.alignment = .right
        indexField.setContentHuggingPriority(.required, for: .horizontal)
        indexField.setContentCompressionResistancePriority(.required, for: .horizontal)
        indexField.translatesAutoresizingMaskIntoConstraints = false

        addSubview(dotView)
        addSubview(titleField)
        addSubview(indexField)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),

            dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 9),
            dotView.centerYAnchor.constraint(equalTo: centerYAnchor),
            dotView.widthAnchor.constraint(equalToConstant: 6),
            dotView.heightAnchor.constraint(equalToConstant: 6),

            titleField.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 8),
            titleField.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleField.trailingAnchor.constraint(lessThanOrEqualTo: indexField.leadingAnchor, constant: -6),

            indexField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            indexField.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func configure(snapshot: TabSnapshot, oneBasedIndex: Int) {
        isActive = snapshot.isActive
        titleField.stringValue = snapshot.displayTitle
        indexField.stringValue = oneBasedIndex <= 9 ? "\(oneBasedIndex)" : ""

        dotView.layer?.backgroundColor = Self.statusColor(for: snapshot.status, isDarkTheme: isDarkTheme).cgColor
        applyHighlightStyle()
    }

    private func applyHighlightStyle() {
        let baseFG: NSColor = isDarkTheme ? .white : .black
        if isActive {
            layer?.backgroundColor = baseFG.withAlphaComponent(isDarkTheme ? 0.11 : 0.08).cgColor
            titleField.font = NSFont.systemFont(ofSize: 12.5, weight: .medium)
            titleField.textColor = baseFG.withAlphaComponent(0.92)
            indexField.textColor = baseFG.withAlphaComponent(0.36)
        } else {
            layer?.backgroundColor = isHovered
                ? baseFG.withAlphaComponent(isDarkTheme ? 0.05 : 0.04).cgColor
                : NSColor.clear.cgColor
            titleField.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
            titleField.textColor = baseFG.withAlphaComponent(0.62)
            indexField.textColor = baseFG.withAlphaComponent(0.22)
        }
    }

    private static func statusColor(for status: AgentStatus, isDarkTheme: Bool) -> NSColor {
        switch status {
        case .idle:
            return (isDarkTheme ? NSColor.white : NSColor.black).withAlphaComponent(0.24)
        case .running:
            return NSColor(srgbRed: 0.29, green: 0.87, blue: 0.50, alpha: 0.95)
        case .waitingInput:
            return NSColor(srgbRed: 0.98, green: 0.75, blue: 0.14, alpha: 0.98)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        isHovered = true
        applyHighlightStyle()
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        applyHighlightStyle()
    }

    override func mouseDown(with _: NSEvent) {
        onSelect(tabID)
    }
}

/// Ultra-narrow collapsible Otty-style left conversation rail (176pt wide).
@MainActor
public final class TabRailView: NSView {
    public static let defaultWidth: CGFloat = 176

    public var onSelectTab: ((UUID) -> Void)?

    private let dragHeader = RailDragHeaderView()
    private let scrollView = NSScrollView()
    private let documentContainer = FlippedStackContainerView()
    private let stackView = NSStackView()
    private let isDarkTheme: Bool

    public init(backgroundColor: NSColor, isDarkTheme: Bool) {
        self.isDarkTheme = isDarkTheme
        super.init(frame: .zero)
        setup(backgroundColor: backgroundColor)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup(backgroundColor: NSColor) {
        wantsLayer = true
        // Subtle tonal separation from the terminal canvas without harsh panels.
        let tint: NSColor = isDarkTheme ? .black : .black
        let blended = backgroundColor.blended(withFraction: isDarkTheme ? 0.14 : 0.03, of: tint) ?? backgroundColor
        layer?.backgroundColor = blended.cgColor

        dragHeader.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dragHeader)

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)

        documentContainer.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentContainer

        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = 2
        stackView.translatesAutoresizingMaskIntoConstraints = false
        documentContainer.addSubview(stackView)

        NSLayoutConstraint.activate([
            dragHeader.topAnchor.constraint(equalTo: topAnchor),
            dragHeader.leadingAnchor.constraint(equalTo: leadingAnchor),
            dragHeader.trailingAnchor.constraint(equalTo: trailingAnchor),
            dragHeader.heightAnchor.constraint(equalToConstant: 38),

            scrollView.topAnchor.constraint(equalTo: dragHeader.bottomAnchor, constant: 2),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),

            documentContainer.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            documentContainer.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            documentContainer.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),

            stackView.topAnchor.constraint(equalTo: documentContainer.topAnchor),
            stackView.leadingAnchor.constraint(equalTo: documentContainer.leadingAnchor, constant: 8),
            stackView.trailingAnchor.constraint(equalTo: documentContainer.trailingAnchor, constant: -8),
            stackView.bottomAnchor.constraint(equalTo: documentContainer.bottomAnchor),
        ])
    }

    public func update(snapshots: [TabSnapshot]) {
        for subview in stackView.arrangedSubviews {
            stackView.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }

        for (index, snapshot) in snapshots.enumerated() {
            let row = TabRowView(tabID: snapshot.id, isDarkTheme: isDarkTheme) { [weak self] id in
                self?.onSelectTab?(id)
            }
            row.configure(snapshot: snapshot, oneBasedIndex: index + 1)
            stackView.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stackView.widthAnchor).isActive = true
        }
    }
}
