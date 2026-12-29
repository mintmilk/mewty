import AppKit
import Foundation
import QuartzCore

/// Compact sub-row rendered indented beneath a parent `TabRowView` inside `TabRailView`,
/// displaying `Main Agent -> Subagent` hierarchy without encroaching on the main terminal viewport.
/// Clicking a row selects the subagent, focuses its parent tab, and jumps to it in the terminal.
@MainActor
final class SubagentRowView: HoverTrackingView {
    private struct RenderSignature: Equatable {
        let themeID: String
        let subagentID: String
        let name: String
        let task: String?
        let activity: String?
        let status: AgentStatus
        let isFinished: Bool
        let isError: Bool
        let transcriptPath: String?
        let depth: Int
        let isLastSibling: Bool
        let isSelected: Bool
        let groupColor: TabTagColor?
        let isLastInGroup: Bool
        let statusIndicatorStyle: TabStatusIndicatorStyle
    }

    let parentTabID: UUID
    let subagentID: String

    private let onSelectSubagent: (UUID, String) -> Void
    private let onFocusTab: (UUID) -> Void
    private let onToggleTree: (UUID) -> Void
    private let onCopyTranscriptPath: (String) -> Void
    private let onRevealTranscriptInFinder: (String) -> Void
    private let fileExistsCheck: (String) -> Bool

    private var theme: MewtyTheme
    private var displayPreferences: ChromeDisplayPreferences

    private let pillBackgroundView = NSView()
    private let groupRailView = NSView()
    private let verticalGuide = NSView()
    private let horizontalTick = NSView()
    private let dotView = StatusDotView(diameter: 5)
    private let labelField = NSTextField(labelWithString: "")

    private var pillLeadingConstraint: NSLayoutConstraint?
    private var pillTopConstraint: NSLayoutConstraint?
    private var pillBottomConstraint: NSLayoutConstraint?
    private var groupRailBottomConstraint: NSLayoutConstraint?
    private var guideLeadingConstraint: NSLayoutConstraint?
    private var guideBottomToCenterConstraint: NSLayoutConstraint?
    private var guideBottomToEdgeConstraint: NSLayoutConstraint?

    private var currentItem: SubagentTreeItem?
    private var lastRenderSignature: RenderSignature?
    private var isSelectedRow = false
    private var groupColor: TabTagColor?
    private var isLastInGroup = false

    // Clean internal test accessors.
    var contextMenuPresenterForTesting: ((NSMenu) -> Void)?
    var isSelectedForTesting: Bool { isSelectedRow }
    var pillBackgroundViewForTesting: NSView { pillBackgroundView }
    var groupRailBarView: NSView { groupRailView }
    var statusDotView: StatusDotView { dotView }
    var labelTextField: NSTextField { labelField }

    init(
        parentTabID: UUID,
        subagentID: String,
        theme: MewtyTheme,
        displayPreferences: ChromeDisplayPreferences = .default,
        onSelectSubagent: @escaping (UUID, String) -> Void,
        onFocusTab: ((UUID) -> Void)? = nil,
        onToggleTree: @escaping (UUID) -> Void,
        onCopyTranscriptPath: @escaping (String) -> Void = { path in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(path, forType: .string)
        },
        onRevealTranscriptInFinder: @escaping (String) -> Void = { path in
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        },
        fileExistsCheck: @escaping (String) -> Bool = { path in
            FileManager.default.fileExists(atPath: path)
        }
    ) {
        self.parentTabID = parentTabID
        self.subagentID = subagentID
        self.theme = theme
        self.displayPreferences = displayPreferences
        self.onSelectSubagent = onSelectSubagent
        self.onFocusTab = onFocusTab ?? { tabID in onSelectSubagent(tabID, subagentID) }
        self.onToggleTree = onToggleTree
        self.onCopyTranscriptPath = onCopyTranscriptPath
        self.onRevealTranscriptInFinder = onRevealTranscriptInFinder
        self.fileExistsCheck = fileExistsCheck
        super.init(frame: .zero)
        setupViews()
    }

    private func setupViews() {
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityIdentifier("subagentRow.container")

        onAction = { [weak self] in
            guard let self else { return }
            self.onSelectSubagent(self.parentTabID, self.subagentID)
        }

        pillBackgroundView.wantsLayer = true
        pillBackgroundView.layer?.cornerRadius = min(theme.tabCornerRadius, 5)
        pillBackgroundView.translatesAutoresizingMaskIntoConstraints = false
        pillBackgroundView.setAccessibilityIdentifier("subagentRow.pillBackground")

        groupRailView.wantsLayer = true
        groupRailView.isHidden = true
        groupRailView.translatesAutoresizingMaskIntoConstraints = false
        groupRailView.setAccessibilityIdentifier("subagentRow.groupRail")

        verticalGuide.wantsLayer = true
        verticalGuide.translatesAutoresizingMaskIntoConstraints = false

        horizontalTick.wantsLayer = true
        horizontalTick.translatesAutoresizingMaskIntoConstraints = false

        dotView.setAccessibilityIdentifier("subagentRow.dotView")

        labelField.lineBreakMode = .byTruncatingTail
        labelField.maximumNumberOfLines = 1
        labelField.allowsDefaultTighteningForTruncation = true
        labelField.cell?.truncatesLastVisibleLine = true
        labelField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        labelField.translatesAutoresizingMaskIntoConstraints = false
        labelField.setAccessibilityIdentifier("subagentRow.labelField")

        addSubview(pillBackgroundView)
        addSubview(groupRailView)
        addSubview(verticalGuide)
        addSubview(horizontalTick)
        addSubview(dotView)
        addSubview(labelField)

        let pillLeading = pillBackgroundView.leadingAnchor.constraint(equalTo: leadingAnchor)
        let pillTop = pillBackgroundView.topAnchor.constraint(equalTo: topAnchor)
        let pillBottom = pillBackgroundView.bottomAnchor.constraint(equalTo: bottomAnchor)
        let groupRailBottom = groupRailView.bottomAnchor.constraint(equalTo: bottomAnchor)
        let guideLeading = verticalGuide.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12.5)
        let guideToCenter = verticalGuide.bottomAnchor.constraint(equalTo: centerYAnchor, constant: 0.5)
        let guideToEdge = verticalGuide.bottomAnchor.constraint(equalTo: bottomAnchor)
        pillLeadingConstraint = pillLeading
        pillTopConstraint = pillTop
        pillBottomConstraint = pillBottom
        groupRailBottomConstraint = groupRailBottom
        guideLeadingConstraint = guideLeading
        guideBottomToCenterConstraint = guideToCenter
        guideBottomToEdgeConstraint = guideToEdge
        guideToCenter.isActive = false
        guideToEdge.isActive = true

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 22),

            pillLeading,
            pillTop,
            pillBackgroundView.trailingAnchor.constraint(equalTo: trailingAnchor),
            pillBottom,

            groupRailView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            groupRailView.topAnchor.constraint(equalTo: topAnchor),
            groupRailBottom,
            groupRailView.widthAnchor.constraint(equalToConstant: 3),

            guideLeading,
            verticalGuide.topAnchor.constraint(equalTo: topAnchor),
            verticalGuide.widthAnchor.constraint(equalToConstant: 1),

            horizontalTick.leadingAnchor.constraint(equalTo: verticalGuide.trailingAnchor),
            horizontalTick.centerYAnchor.constraint(equalTo: centerYAnchor),
            horizontalTick.widthAnchor.constraint(equalToConstant: 6),
            horizontalTick.heightAnchor.constraint(equalToConstant: 1),

            dotView.leadingAnchor.constraint(equalTo: horizontalTick.trailingAnchor, constant: 4),
            dotView.centerYAnchor.constraint(equalTo: centerYAnchor),

            labelField.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 6),
            labelField.centerYAnchor.constraint(equalTo: centerYAnchor),
            labelField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])
    }

    func applyTheme(_ theme: MewtyTheme) {
        guard self.theme != theme else { return }
        self.theme = theme
        lastRenderSignature = nil

        CATransaction.withoutActions {
            pillBackgroundView.layer?.cornerRadius = min(theme.tabCornerRadius, 5)
        }
        performAppearanceUpdate()
    }

    func configure(
        item: SubagentTreeItem,
        isSelected: Bool = false,
        groupColor: TabTagColor? = nil,
        isLastInGroup: Bool = false,
        displayPreferences: ChromeDisplayPreferences = .default
    ) {
        let node = item.node
        let signature = RenderSignature(
            themeID: theme.id,
            subagentID: node.id,
            name: node.name,
            task: node.task,
            activity: node.activity,
            status: node.status,
            isFinished: node.isFinished,
            isError: node.isError,
            transcriptPath: node.transcriptPath,
            depth: item.depth,
            isLastSibling: item.isLastSibling,
            isSelected: isSelected,
            groupColor: groupColor,
            isLastInGroup: isLastInGroup,
            statusIndicatorStyle: displayPreferences.statusIndicatorStyle
        )
        guard signature != lastRenderSignature else { return }
        lastRenderSignature = signature

        currentItem = item
        isSelectedRow = isSelected
        self.groupColor = groupColor
        self.isLastInGroup = isLastInGroup
        self.displayPreferences = displayPreferences

        let isGrouped = (groupColor != nil)
        pillLeadingConstraint?.constant = isGrouped ? 7 : 0
        pillTopConstraint?.constant = isGrouped ? 0.5 : 0
        pillBottomConstraint?.constant = isGrouped ? -0.5 : 0
        groupRailBottomConstraint?.constant = (isGrouped && isLastInGroup) ? -3 : 0

        let baseIndent: CGFloat = isGrouped ? 18.5 : 12.5
        let indent = baseIndent + CGFloat(min(max(item.depth, 0), 3)) * 10.0
        guideLeadingConstraint?.constant = indent

        guideBottomToCenterConstraint?.isActive = item.isLastSibling
        guideBottomToEdgeConstraint?.isActive = !item.isLastSibling

        toolTip = Self.tooltipText(for: node)
        setAccessibilityLabel(Self.accessibilityDescription(for: node, isSelected: isSelected))
        performAppearanceUpdate()
    }

    override func updateAppearance() {
        if let groupColor {
            groupRailView.isHidden = false
            groupRailView.layer?.backgroundColor = groupColor.color(isDark: theme.isDark)
                .withAlpha(0.75)
                .cgColor
            if isLastInGroup {
                groupRailView.layer?.cornerRadius = 1.5
                groupRailView.layer?.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
            } else {
                groupRailView.layer?.cornerRadius = 0
                groupRailView.layer?.maskedCorners = []
            }
        } else {
            groupRailView.isHidden = true
        }

        if isSelectedRow {
            pillBackgroundView.layer?.backgroundColor = theme.accent.withAlpha(theme.isDark ? 0.18 : 0.14).cgColor
            pillBackgroundView.layer?.borderWidth = 1
            pillBackgroundView.layer?.borderColor = theme.accent.withAlpha(theme.isDark ? 0.36 : 0.28).cgColor
        } else if isPressed {
            pillBackgroundView.layer?.backgroundColor = theme.tabActiveBackground
                .withAlpha(max(0.08, theme.tabActiveBackground.alpha * 0.72))
                .cgColor
            pillBackgroundView.layer?.borderWidth = 0
            pillBackgroundView.layer?.borderColor = nil
        } else if isHovered {
            pillBackgroundView.layer?.backgroundColor = theme.tabHoverBackground.cgColor
            pillBackgroundView.layer?.borderWidth = 0
            pillBackgroundView.layer?.borderColor = nil
        } else {
            pillBackgroundView.layer?.backgroundColor = NSColor.clear.cgColor
            pillBackgroundView.layer?.borderWidth = 0
            pillBackgroundView.layer?.borderColor = nil
        }

        let guideColor = (isSelectedRow ? theme.accent.withAlpha(0.55) : theme.tertiary.withAlpha(theme.isDark ? 0.28 : 0.30)).cgColor
        verticalGuide.layer?.backgroundColor = guideColor
        horizontalTick.layer?.backgroundColor = guideColor

        guard let node = currentItem?.node else { return }

        dotView.configure(
            subagent: node,
            theme: theme,
            indicatorStyle: displayPreferences.statusIndicatorStyle
        )

        labelField.attributedStringValue = Self.attributedLabel(
            for: node,
            isSelected: isSelectedRow,
            theme: theme
        )
    }

    private static func attributedLabel(
        for node: SubagentNode,
        isSelected: Bool,
        theme: MewtyTheme
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail

        let nameWeight: NSFont.Weight
        let nameColor: NSColor
        if !node.isFinished && node.status == .waitingInput {
            nameWeight = .medium
            nameColor = theme.danger.withAlpha(0.96).nsColor
        } else if node.isError {
            nameWeight = isSelected ? .medium : .regular
            nameColor = theme.danger.withAlpha(0.86).nsColor
        } else if isSelected {
            nameWeight = .medium
            nameColor = theme.tabActiveForeground.nsColor
        } else if node.isActive {
            nameWeight = .medium
            nameColor = theme.foreground.withAlpha(0.88).nsColor
        } else {
            nameWeight = .regular
            nameColor = theme.secondary.withAlpha(0.70).nsColor
        }

        let result = NSMutableAttributedString(
            string: node.name,
            attributes: [
                .font: UITypography.badge(weight: nameWeight),
                .foregroundColor: nameColor,
                .paragraphStyle: paragraph,
            ]
        )

        if let detail = node.displayDetail,
           !detail.isEmpty,
           detail.caseInsensitiveCompare(node.name) != .orderedSame
        {
            let detailColor: NSColor
            if isSelected {
                detailColor = theme.tabActiveForeground.withAlpha(0.68).nsColor
            } else if node.isActive {
                detailColor = theme.secondary.withAlpha(0.82).nsColor
            } else {
                detailColor = theme.tertiary.withAlpha(0.75).nsColor
            }
            result.append(
                NSAttributedString(
                    string: " · \(detail)",
                    attributes: [
                        .font: UITypography.compactRowSubtitle,
                        .foregroundColor: detailColor,
                        .paragraphStyle: paragraph,
                    ]
                )
            )
        }

        return result
    }

    private static func stateText(for node: SubagentNode) -> String {
        if node.isError {
            return "error"
        }
        if node.isFinished {
            return "done"
        }
        switch node.status {
        case .running: return "running"
        case .waitingInput: return "waiting for input"
        case .idle: return "idle"
        }
    }

    private static func accessibilityDescription(for node: SubagentNode, isSelected: Bool) -> String {
        var parts = ["Subagent \(node.name)", stateText(for: node)]
        if let detail = node.displayDetail, !detail.isEmpty {
            parts.append(detail)
        }
        if isSelected {
            parts.append("selected")
        }
        return parts.joined(separator: ", ")
    }

    private static func tooltipText(for node: SubagentNode) -> String {
        var parts = ["\(node.name) (\(stateText(for: node)))"]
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

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) {
            rightMouseDown(with: event)
            return
        }
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        setPressedState(false)
        window?.commitActiveTextEditor()
        let menu = NSMenu()

        let jumpItem = NSMenuItem(
            title: "Jump to Subagent in Terminal",
            action: #selector(handleJumpToSubagent),
            keyEquivalent: ""
        )
        jumpItem.target = self
        menu.addItem(jumpItem)

        let focusItem = NSMenuItem(
            title: "Focus Tab",
            action: #selector(handleFocusTab),
            keyEquivalent: ""
        )
        focusItem.target = self
        menu.addItem(focusItem)

        let collapseItem = NSMenuItem(
            title: "Collapse Subagent Tree",
            action: #selector(handleToggleTree),
            keyEquivalent: ""
        )
        collapseItem.target = self
        menu.addItem(collapseItem)

        if let path = currentItem?.node.transcriptPath, !path.isEmpty {
            menu.addItem(.separator())
            let copyItem = NSMenuItem(
                title: "Copy Transcript Path",
                action: #selector(handleCopyTranscriptPath),
                keyEquivalent: ""
            )
            copyItem.target = self
            menu.addItem(copyItem)

            if fileExistsCheck(path) {
                let revealItem = NSMenuItem(
                    title: "Reveal Transcript in Finder",
                    action: #selector(handleRevealTranscript),
                    keyEquivalent: ""
                )
                revealItem.target = self
                menu.addItem(revealItem)
            }
        }

        if let testPresenter = contextMenuPresenterForTesting {
            testPresenter(menu)
        } else {
            NSMenu.popUpContextMenu(menu, with: event, for: self)
        }
        syncHoverStateFromCursor()
    }

    @objc private func handleJumpToSubagent() {
        onSelectSubagent(parentTabID, subagentID)
    }

    @objc private func handleFocusTab() {
        onFocusTab(parentTabID)
    }

    @objc private func handleToggleTree() {
        onToggleTree(parentTabID)
    }

    @objc private func handleCopyTranscriptPath() {
        guard let path = currentItem?.node.transcriptPath, !path.isEmpty else { return }
        onCopyTranscriptPath(path)
    }

    @objc private func handleRevealTranscript() {
        guard let path = currentItem?.node.transcriptPath, !path.isEmpty else { return }
        onRevealTranscriptInFinder(path)
    }
}
