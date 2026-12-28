import AppKit
import Foundation

/// Ultra-compact Otty-style sub-row rendered indented beneath a parent `TabRowView`
/// inside `TabRailView`, displaying `Main Agent -> Subagent` hierarchy without
/// encroaching on the main terminal viewport.
@MainActor
final class SubagentRowView: NSView {
    let parentTabID: UUID
    let subagentID: String

    private let onSelectTab: (UUID) -> Void
    private let onToggleTree: (UUID) -> Void
    private var theme: MewtyTheme

    private let verticalGuide = NSView()
    private let horizontalTick = NSView()
    private let dotView = NSView()
    private let labelField = NSTextField(labelWithString: "")

    private var guideLeadingConstraint: NSLayoutConstraint?
    private var guideBottomToCenterConstraint: NSLayoutConstraint?
    private var guideBottomToEdgeConstraint: NSLayoutConstraint?

    private var currentItem: SubagentTreeItem?
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(
        parentTabID: UUID,
        subagentID: String,
        theme: MewtyTheme,
        onSelectTab: @escaping (UUID) -> Void,
        onToggleTree: @escaping (UUID) -> Void
    ) {
        self.parentTabID = parentTabID
        self.subagentID = subagentID
        self.theme = theme
        self.onSelectTab = onSelectTab
        self.onToggleTree = onToggleTree
        super.init(frame: .zero)
        setupViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setupViews() {
        wantsLayer = true
        layer?.cornerRadius = min(theme.tabCornerRadius, 5)
        translatesAutoresizingMaskIntoConstraints = false

        verticalGuide.wantsLayer = true
        verticalGuide.translatesAutoresizingMaskIntoConstraints = false

        horizontalTick.wantsLayer = true
        horizontalTick.translatesAutoresizingMaskIntoConstraints = false

        dotView.wantsLayer = true
        dotView.layer?.cornerRadius = 2.5
        dotView.layer?.masksToBounds = false
        dotView.translatesAutoresizingMaskIntoConstraints = false

        labelField.lineBreakMode = .byTruncatingTail
        labelField.maximumNumberOfLines = 1
        labelField.allowsDefaultTighteningForTruncation = true
        labelField.cell?.truncatesLastVisibleLine = true
        labelField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        labelField.translatesAutoresizingMaskIntoConstraints = false

        addSubview(verticalGuide)
        addSubview(horizontalTick)
        addSubview(dotView)
        addSubview(labelField)

        let guideLeading = verticalGuide.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12.5)
        let guideToCenter = verticalGuide.bottomAnchor.constraint(equalTo: centerYAnchor, constant: 0.5)
        let guideToEdge = verticalGuide.bottomAnchor.constraint(equalTo: bottomAnchor)
        guideLeadingConstraint = guideLeading
        guideBottomToCenterConstraint = guideToCenter
        guideBottomToEdgeConstraint = guideToEdge
        guideToCenter.isActive = false
        guideToEdge.isActive = true

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 22),

            guideLeading,
            verticalGuide.topAnchor.constraint(equalTo: topAnchor),
            verticalGuide.widthAnchor.constraint(equalToConstant: 1),

            horizontalTick.leadingAnchor.constraint(equalTo: verticalGuide.trailingAnchor),
            horizontalTick.centerYAnchor.constraint(equalTo: centerYAnchor),
            horizontalTick.widthAnchor.constraint(equalToConstant: 6),
            horizontalTick.heightAnchor.constraint(equalToConstant: 1),

            dotView.leadingAnchor.constraint(equalTo: horizontalTick.trailingAnchor, constant: 4),
            dotView.centerYAnchor.constraint(equalTo: centerYAnchor),
            dotView.widthAnchor.constraint(equalToConstant: 5),
            dotView.heightAnchor.constraint(equalToConstant: 5),

            labelField.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 6),
            labelField.centerYAnchor.constraint(equalTo: centerYAnchor),
            labelField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])
    }

    func applyTheme(_ theme: MewtyTheme) {
        self.theme = theme
        layer?.cornerRadius = min(theme.tabCornerRadius, 5)
        applyVisualStyle()
    }

    func configure(item: SubagentTreeItem) {
        currentItem = item
        let indent = 12.5 + CGFloat(min(max(item.depth, 0), 3)) * 10.0
        guideLeadingConstraint?.constant = indent

        guideBottomToCenterConstraint?.isActive = item.isLastSibling
        guideBottomToEdgeConstraint?.isActive = !item.isLastSibling

        toolTip = Self.tooltipText(for: item.node)
        applyVisualStyle()
    }

    private func applyVisualStyle() {
        layer?.backgroundColor = isHovered
            ? theme.tabHoverBackground.cgColor
            : NSColor.clear.cgColor

        let guideColor = theme.tertiary.withAlpha(theme.isDark ? 0.28 : 0.30).cgColor
        verticalGuide.layer?.backgroundColor = guideColor
        horizontalTick.layer?.backgroundColor = guideColor

        guard let node = currentItem?.node else { return }
        let indicatorStyle = MewtySettings.shared.values.statusIndicatorStyle

        let dotColor: NSColor
        if node.isError {
            dotColor = theme.danger.withAlpha(0.92).nsColor
        } else if node.isFinished {
            dotColor = theme.tertiary.withAlpha(theme.isDark ? 0.40 : 0.48).nsColor
        } else {
            dotColor = theme.statusColor(for: node.status)
        }
        dotView.layer?.backgroundColor = dotColor.cgColor

        if indicatorStyle == .glowDot && !node.isFinished {
            switch node.status {
            case .waitingInput:
                dotView.layer?.shadowColor = dotColor.cgColor
                dotView.layer?.shadowOpacity = 0.80
                dotView.layer?.shadowRadius = 3.2
                dotView.layer?.shadowOffset = .zero
            case .running:
                dotView.layer?.shadowColor = dotColor.cgColor
                dotView.layer?.shadowOpacity = 0.58
                dotView.layer?.shadowRadius = 2.6
                dotView.layer?.shadowOffset = .zero
            case .idle:
                dotView.layer?.shadowOpacity = 0
                dotView.layer?.shadowRadius = 0
            }
        } else {
            dotView.layer?.shadowOpacity = 0
            dotView.layer?.shadowRadius = 0
        }

        labelField.attributedStringValue = Self.attributedLabel(for: node, theme: theme)
    }

    private static func attributedLabel(for node: SubagentNode, theme: MewtyTheme) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail

        let nameWeight: NSFont.Weight
        let nameColor: NSColor
        if !node.isFinished && node.status == .waitingInput {
            nameWeight = .medium
            nameColor = theme.warning.withAlpha(0.96).nsColor
        } else if node.isActive {
            nameWeight = .medium
            nameColor = theme.foreground.withAlpha(0.88).nsColor
        } else if node.isError {
            nameWeight = .regular
            nameColor = theme.danger.withAlpha(0.82).nsColor
        } else {
            nameWeight = .regular
            nameColor = theme.secondary.withAlpha(0.70).nsColor
        }

        let result = NSMutableAttributedString(
            string: node.name,
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.2, weight: nameWeight),
                .foregroundColor: nameColor,
                .paragraphStyle: paragraph,
            ]
        )

        if let detail = node.displayDetail,
           !detail.isEmpty,
           detail.caseInsensitiveCompare(node.name) != .orderedSame
        {
            let detailColor: NSColor = node.isActive
                ? theme.secondary.withAlpha(0.82).nsColor
                : theme.tertiary.withAlpha(0.75).nsColor
            result.append(
                NSAttributedString(
                    string: " · \(detail)",
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 10.5, weight: .regular),
                        .foregroundColor: detailColor,
                        .paragraphStyle: paragraph,
                    ]
                )
            )
        }

        return result
    }

    private static func tooltipText(for node: SubagentNode) -> String {
        let stateText: String
        if node.isError {
            stateText = "error"
        } else if node.isFinished {
            stateText = "done"
        } else {
            switch node.status {
            case .running: stateText = "running"
            case .waitingInput: stateText = "waiting for input"
            case .idle: stateText = "idle"
            }
        }

        var parts = ["\(node.name) (\(stateText))"]
        if let task = node.task, !task.isEmpty {
            parts.append(task)
        }
        if let activity = node.activity, !activity.isEmpty, activity != node.task {
            parts.append("Activity: \(activity)")
        }
        if let path = node.transcriptPath, !path.isEmpty {
            parts.append((path as NSString).lastPathComponent)
        }
        return parts.joined(separator: "\n")
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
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
        applyVisualStyle()
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        applyVisualStyle()
    }

    override func mouseDown(with _: NSEvent) {
        onSelectTab(parentTabID)
    }

    override func rightMouseDown(with event: NSEvent) {
        let menu = NSMenu()

        let focusItem = NSMenuItem(title: "Focus Tab", action: #selector(handleFocusTab), keyEquivalent: "")
        focusItem.target = self
        menu.addItem(focusItem)

        let collapseItem = NSMenuItem(title: "Collapse Subagent Tree", action: #selector(handleToggleTree), keyEquivalent: "")
        collapseItem.target = self
        menu.addItem(collapseItem)

        if let path = currentItem?.node.transcriptPath, !path.isEmpty {
            menu.addItem(.separator())
            let copyItem = NSMenuItem(title: "Copy Transcript Path", action: #selector(handleCopyTranscriptPath), keyEquivalent: "")
            copyItem.target = self
            menu.addItem(copyItem)

            if FileManager.default.fileExists(atPath: path) {
                let revealItem = NSMenuItem(title: "Reveal Transcript in Finder", action: #selector(handleRevealTranscript), keyEquivalent: "")
                revealItem.target = self
                menu.addItem(revealItem)
            }
        }

        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func handleFocusTab() {
        onSelectTab(parentTabID)
    }

    @objc private func handleToggleTree() {
        onToggleTree(parentTabID)
    }

    @objc private func handleCopyTranscriptPath() {
        guard let path = currentItem?.node.transcriptPath else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }

    @objc private func handleRevealTranscript() {
        guard let path = currentItem?.node.transcriptPath else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}
