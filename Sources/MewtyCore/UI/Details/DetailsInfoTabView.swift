import AppKit
import Foundation
import QuartzCore

// MARK: - Compact Interactive Working Directory Row (Click Copies, Right-Click Menu)

@MainActor
final class DetailsDirectoryRowView: HoverTrackingView {
    var onCopyPath: ((String) -> Void)?
    var onNewTabInDirectory: ((String) -> Void)?
    var onOpenDirectory: ((String) -> Void)?

    private var theme: MewtyTheme
    private(set) var fullPath: String = ""
    private(set) var branchName: String?

    private let stack = NSStackView()
    private let pathRow = NSStackView()
    private let folderIcon = NSImageView()
    private let pathLabel = NSTextField(labelWithString: "")
    private let copiedBadge = NSTextField(labelWithString: "Copied")

    private let branchRow = NSStackView()
    private let branchIcon = NSImageView()
    private let branchLabel = NSTextField(labelWithString: "")

    private nonisolated(unsafe) var copiedResetTask: Task<Void, Never>?

    deinit {
        copiedResetTask?.cancel()
    }

    init(theme: MewtyTheme) {
        self.theme = theme
        super.init(frame: .zero)

        tracksOutsideKeyWindow = true
        isInteractive = true
        layer?.cornerRadius = UIRadius.xs
        translatesAutoresizingMaskIntoConstraints = false

        stack.orientation = .vertical
        stack.alignment = .leading
        stack.detachesHiddenViews = true
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false

        pathRow.orientation = .horizontal
        pathRow.alignment = .centerY
        pathRow.spacing = 6
        pathRow.translatesAutoresizingMaskIntoConstraints = false

        let folderCfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
        folderIcon.image = NSImage(systemSymbolName: "folder", accessibilityDescription: "Working directory")?
            .withSymbolConfiguration(folderCfg)
        folderIcon.setContentHuggingPriority(.required, for: .horizontal)
        folderIcon.translatesAutoresizingMaskIntoConstraints = false

        pathLabel.font = UITypography.monoRow
        pathLabel.lineBreakMode = .byTruncatingMiddle
        pathLabel.maximumNumberOfLines = 1
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pathLabel.translatesAutoresizingMaskIntoConstraints = false

        copiedBadge.font = UITypography.badge
        copiedBadge.isHidden = true
        copiedBadge.setContentHuggingPriority(.required, for: .horizontal)
        copiedBadge.translatesAutoresizingMaskIntoConstraints = false

        pathRow.addArrangedSubview(folderIcon)
        pathRow.addArrangedSubview(pathLabel)
        pathRow.addArrangedSubview(copiedBadge)

        branchRow.orientation = .horizontal
        branchRow.alignment = .centerY
        branchRow.spacing = 5
        branchRow.isHidden = true
        branchRow.translatesAutoresizingMaskIntoConstraints = false

        let branchCfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
        branchIcon.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: "Git branch")?
            .withSymbolConfiguration(branchCfg)
        branchIcon.setContentHuggingPriority(.required, for: .horizontal)
        branchIcon.translatesAutoresizingMaskIntoConstraints = false

        branchLabel.font = UITypography.monoCaption(weight: .regular)
        branchLabel.lineBreakMode = .byTruncatingTail
        branchLabel.maximumNumberOfLines = 1
        branchLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        branchLabel.translatesAutoresizingMaskIntoConstraints = false

        branchRow.addArrangedSubview(branchIcon)
        branchRow.addArrangedSubview(branchLabel)

        stack.addArrangedSubview(pathRow)
        stack.addArrangedSubview(branchRow)
        addSubview(stack)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            pathRow.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])

        onAction = { [weak self] in
            self?.triggerCopy()
        }

        performAppearanceUpdate()
    }

    func configure(workingDirectory: String, gitBranch: String?, theme: MewtyTheme) {
        self.fullPath = workingDirectory
        self.theme = theme

        let abbreviated = PathUtils.abbreviateHome(workingDirectory)
        if pathLabel.stringValue != abbreviated {
            pathLabel.stringValue = abbreviated
        }

        let trimmedBranch = gitBranch?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedBranch = (trimmedBranch?.isEmpty == false) ? trimmedBranch : nil
        self.branchName = resolvedBranch
        if let resolvedBranch {
            if branchLabel.stringValue != resolvedBranch {
                branchLabel.stringValue = resolvedBranch
            }
            branchRow.isHidden = false
        } else {
            branchLabel.stringValue = ""
            branchRow.isHidden = true
        }

        var tip = "\(workingDirectory)\nClick to copy path · Right-click for actions"
        if let resolvedBranch {
            tip = "\(workingDirectory) (\(resolvedBranch))\nClick to copy path · Right-click for actions"
        }
        if toolTip != tip {
            toolTip = tip
        }
        setAccessibilityLabel("Working directory \(abbreviated)")
        performAppearanceUpdate()
    }

    func applyTheme(_ theme: MewtyTheme) {
        self.theme = theme
        performAppearanceUpdate()
    }

    override func updateAppearance() {
        let highlighted = isHovered || isPressed
        layer?.backgroundColor = highlighted ? theme.tabHoverBackground.cgColor : NSColor.clear.cgColor
        folderIcon.contentTintColor = highlighted ? theme.foreground.withAlpha(0.84).nsColor : theme.secondary.nsColor
        pathLabel.textColor = highlighted ? theme.foreground.nsColor : theme.foreground.withAlpha(0.88).nsColor
        copiedBadge.textColor = theme.success.nsColor
        branchIcon.contentTintColor = theme.accent.nsColor
        branchLabel.textColor = theme.secondary.nsColor
    }

    func buildContextMenu() -> NSMenu {
        let menu = NSMenu(title: "Working Directory")
        let copyItem = NSMenuItem(title: "Copy Path", action: #selector(handleCopyMenuItem), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)

        menu.addItem(.separator())

        let newTabItem = NSMenuItem(
            title: "New Tab in Directory",
            action: #selector(handleNewTabMenuItem),
            keyEquivalent: ""
        )
        newTabItem.target = self
        menu.addItem(newTabItem)

        let openTitle = WorkingDirectoryOpener.isVSCodeInstalled ? "Open in VS Code" : "Reveal in Finder"
        let openItem = NSMenuItem(
            title: openTitle,
            action: #selector(handleOpenDirectoryMenuItem),
            keyEquivalent: ""
        )
        openItem.target = self
        menu.addItem(openItem)
        return menu
    }

    override func menu(for _: NSEvent) -> NSMenu? {
        guard !fullPath.isEmpty else { return nil }
        return buildContextMenu()
    }

    func triggerCopy() {
        guard !fullPath.isEmpty else { return }
        onCopyPath?(fullPath)
        copiedBadge.isHidden = false
        copiedResetTask?.cancel()
        copiedResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            self?.copiedBadge.isHidden = true
        }
    }

    @objc private func handleCopyMenuItem() {
        triggerCopy()
    }

    @objc private func handleNewTabMenuItem() {
        guard !fullPath.isEmpty else { return }
        onNewTabInDirectory?(fullPath)
    }

    @objc private func handleOpenDirectoryMenuItem() {
        guard !fullPath.isEmpty else { return }
        onOpenDirectory?(fullPath)
    }
}

// MARK: - Compact Key / Value Row (On-Demand TTY, Session ID, Processes)

@MainActor
private final class DetailsKeyValueRow: NSView {
    private let keyField = NSTextField(labelWithString: "")
    private let valueField = NSTextField(labelWithString: "")
    private var theme: MewtyTheme

    init(theme: MewtyTheme) {
        self.theme = theme
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        keyField.font = UITypography.monoCaption(weight: .regular)
        keyField.setContentHuggingPriority(.required, for: .horizontal)
        keyField.setContentCompressionResistancePriority(.required, for: .horizontal)
        keyField.translatesAutoresizingMaskIntoConstraints = false

        valueField.font = UITypography.monoRow
        valueField.isSelectable = true
        valueField.lineBreakMode = .byTruncatingTail
        valueField.maximumNumberOfLines = 1
        valueField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        valueField.translatesAutoresizingMaskIntoConstraints = false

        addSubview(keyField)
        addSubview(valueField)

        NSLayoutConstraint.activate([
            keyField.leadingAnchor.constraint(equalTo: leadingAnchor),
            keyField.centerYAnchor.constraint(equalTo: valueField.centerYAnchor),

            valueField.leadingAnchor.constraint(equalTo: keyField.trailingAnchor, constant: 6),
            valueField.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            valueField.topAnchor.constraint(equalTo: topAnchor, constant: 1),
            valueField.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -1),
        ])

        applyTheme(theme)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(key: String, value: String, tooltip: String? = nil, theme: MewtyTheme) {
        if keyField.stringValue != key {
            keyField.stringValue = key
        }
        if valueField.stringValue != value {
            valueField.stringValue = value
        }
        let resolvedTooltip = tooltip ?? value
        if self.toolTip != resolvedTooltip {
            self.toolTip = resolvedTooltip
        }
        applyTheme(theme)
    }

    func applyTheme(_ theme: MewtyTheme) {
        self.theme = theme
        keyField.textColor = theme.secondary.nsColor
        valueField.textColor = theme.foreground.withAlpha(0.84).nsColor
    }
}

// MARK: - Click-to-Copy Key / Value Row (Full Session ID Copy + Copied Badge)

@MainActor
final class DetailsCopyableKeyValueRow: HoverTrackingView {
    var onCopyValue: ((String) -> Void)?

    private var theme: MewtyTheme
    private(set) var fullValue: String = ""
    private var copyMenuTitle: String = "Copy"

    private let keyField = NSTextField(labelWithString: "")
    private let valueField = NSTextField(labelWithString: "")
    private let copiedBadge = NSTextField(labelWithString: "Copied")
    private nonisolated(unsafe) var copiedResetTask: Task<Void, Never>?

    var isCopiedBadgeVisible: Bool { !copiedBadge.isHidden }

    deinit {
        copiedResetTask?.cancel()
    }

    init(copyMenuTitle: String = "Copy", theme: MewtyTheme) {
        self.copyMenuTitle = copyMenuTitle
        self.theme = theme
        super.init(frame: .zero)

        tracksOutsideKeyWindow = true
        isInteractive = true
        layer?.cornerRadius = UIRadius.xs
        translatesAutoresizingMaskIntoConstraints = false

        keyField.font = UITypography.monoCaption(weight: .regular)
        keyField.setContentHuggingPriority(.required, for: .horizontal)
        keyField.setContentCompressionResistancePriority(.required, for: .horizontal)
        keyField.translatesAutoresizingMaskIntoConstraints = false

        valueField.font = UITypography.monoRow
        valueField.lineBreakMode = .byTruncatingTail
        valueField.maximumNumberOfLines = 1
        valueField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        valueField.translatesAutoresizingMaskIntoConstraints = false

        copiedBadge.font = UITypography.badge
        copiedBadge.isHidden = true
        copiedBadge.setContentHuggingPriority(.required, for: .horizontal)
        copiedBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        copiedBadge.translatesAutoresizingMaskIntoConstraints = false

        addSubview(keyField)
        addSubview(valueField)
        addSubview(copiedBadge)

        NSLayoutConstraint.activate([
            keyField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            keyField.centerYAnchor.constraint(equalTo: valueField.centerYAnchor),

            valueField.leadingAnchor.constraint(equalTo: keyField.trailingAnchor, constant: 6),
            valueField.trailingAnchor.constraint(lessThanOrEqualTo: copiedBadge.leadingAnchor, constant: -6),
            valueField.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            valueField.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),

            copiedBadge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            copiedBadge.centerYAnchor.constraint(equalTo: valueField.centerYAnchor),
        ])

        onAction = { [weak self] in
            self?.triggerCopy()
        }

        performAppearanceUpdate()
    }

    func configure(key: String, displayValue: String, fullValue: String, theme: MewtyTheme) {
        self.fullValue = fullValue
        self.theme = theme
        if keyField.stringValue != key {
            keyField.stringValue = key
        }
        if valueField.stringValue != displayValue {
            valueField.stringValue = displayValue
        }
        let tip = "\(fullValue)\nClick to copy"
        if toolTip != tip {
            toolTip = tip
        }
        setAccessibilityLabel("\(key) \(fullValue)")
        performAppearanceUpdate()
    }

    func applyTheme(_ theme: MewtyTheme) {
        self.theme = theme
        performAppearanceUpdate()
    }

    override func updateAppearance() {
        let highlighted = isHovered || isPressed
        layer?.backgroundColor = highlighted ? theme.tabHoverBackground.cgColor : NSColor.clear.cgColor
        keyField.textColor = highlighted ? theme.foreground.withAlpha(0.76).nsColor : theme.secondary.nsColor
        valueField.textColor = highlighted ? theme.foreground.nsColor : theme.foreground.withAlpha(0.84).nsColor
        copiedBadge.textColor = theme.success.nsColor
    }

    func buildContextMenu() -> NSMenu {
        let menu = NSMenu(title: copyMenuTitle)
        let copyItem = NSMenuItem(title: copyMenuTitle, action: #selector(handleCopyMenuItem), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)
        return menu
    }

    override func menu(for _: NSEvent) -> NSMenu? {
        guard !fullValue.isEmpty else { return nil }
        return buildContextMenu()
    }

    func triggerCopy() {
        guard !fullValue.isEmpty else { return }
        onCopyValue?(fullValue)
        copiedBadge.isHidden = false
        copiedResetTask?.cancel()
        copiedResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            self?.copiedBadge.isHidden = true
        }
    }

    @objc private func handleCopyMenuItem() {
        triggerCopy()
    }
}

// MARK: - Clickable Pooled Subagent Row (L1 Jump + Selected Highlight)

@MainActor
private final class DetailsSubagentRowView: HoverTrackingView {
    private(set) var tabID: UUID?
    private(set) var subagentID: String?

    private var currentNode: SubagentNode?
    private var isSelectedRow: Bool = false
    private var theme: MewtyTheme

    private let dotView = StatusDotView(diameter: 6)
    private let nameLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")

    private var dotLeadingConstraint: NSLayoutConstraint!
    private var nameBottomConstraint: NSLayoutConstraint!
    private var detailBottomConstraint: NSLayoutConstraint!

    init(theme: MewtyTheme) {
        self.theme = theme
        super.init(frame: .zero)

        tracksOutsideKeyWindow = false
        isInteractive = true
        layer?.cornerRadius = UIRadius.xs
        translatesAutoresizingMaskIntoConstraints = false

        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.maximumNumberOfLines = 1
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameLabel.translatesAutoresizingMaskIntoConstraints = false

        detailLabel.font = UITypography.compactRowSubtitle
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.maximumNumberOfLines = 1
        detailLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detailLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(dotView)
        addSubview(nameLabel)
        addSubview(detailLabel)

        dotLeadingConstraint = dotView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6)
        nameBottomConstraint = nameLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4)
        detailBottomConstraint = detailLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4)

        NSLayoutConstraint.activate([
            dotLeadingConstraint,
            dotView.topAnchor.constraint(equalTo: topAnchor, constant: 8),

            nameLabel.leadingAnchor.constraint(equalTo: dotView.trailingAnchor, constant: 6),
            nameLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            nameLabel.topAnchor.constraint(equalTo: topAnchor, constant: 4),

            detailLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
            detailLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            detailLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 1),
            nameBottomConstraint,
        ])
    }

    func configure(
        node: SubagentNode,
        tabID: UUID,
        isSelected: Bool,
        theme: MewtyTheme
    ) {
        self.tabID = tabID
        self.subagentID = node.id
        self.currentNode = node
        self.isSelectedRow = isSelected
        self.theme = theme

        nameLabel.stringValue = node.name
        nameLabel.font = UITypography.caption(weight: (node.isActive || isSelected) ? .medium : .regular)

        let detail = node.displayDetail
        let hasDetail = detail.map { !$0.isEmpty && $0 != node.name } ?? false
        detailLabel.stringValue = hasDetail ? (detail ?? "") : ""
        detailLabel.isHidden = !hasDetail
        if hasDetail {
            nameBottomConstraint.isActive = false
            detailBottomConstraint.isActive = true
        } else {
            detailBottomConstraint.isActive = false
            nameBottomConstraint.isActive = true
        }

        toolTip = [node.name, node.task, node.activity, node.transcriptPath]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")

        if hasDetail, let detail {
            setAccessibilityLabel("Subagent \(node.name), \(detail)")
        } else {
            setAccessibilityLabel("Subagent \(node.name)")
        }

        syncHoverStateFromCursor()
        performAppearanceUpdate()
    }

    func applyTheme(_ theme: MewtyTheme) {
        self.theme = theme
        performAppearanceUpdate()
    }

    override func updateAppearance() {
        if isSelectedRow || isPressed {
            layer?.backgroundColor = theme.tabActiveBackground.cgColor
            nameLabel.textColor = theme.tabActiveForeground.nsColor
            detailLabel.textColor = theme.tabActiveForeground.withAlpha(0.66).nsColor
        } else if isHovered {
            layer?.backgroundColor = theme.tabHoverBackground.cgColor
            nameLabel.textColor = theme.foreground.withAlpha(0.92).nsColor
            detailLabel.textColor = theme.secondary.nsColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            let isActive = currentNode?.isActive ?? false
            nameLabel.textColor = isActive
                ? theme.foreground.withAlpha(0.88).nsColor
                : theme.secondary.nsColor
            detailLabel.textColor = theme.tertiary.nsColor
        }

        if let node = currentNode {
            dotView.configure(subagentState: node.state, theme: theme)
        }
    }
}

// MARK: - Collapsible Disclosure Header (On-Demand Technical Details)

@MainActor
private final class DetailsDisclosureHeaderView: HoverTrackingView {
    private let chevronView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private var theme: MewtyTheme

    var isExpanded: Bool = false {
        didSet {
            guard isExpanded != oldValue else { return }
            updateChevron()
        }
    }

    init(title: String, theme: MewtyTheme) {
        self.theme = theme
        super.init(frame: .zero)
        tracksOutsideKeyWindow = false
        isInteractive = true
        layer?.cornerRadius = UIRadius.xs
        translatesAutoresizingMaskIntoConstraints = false

        chevronView.imageScaling = .scaleProportionallyDown
        chevronView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.stringValue = title
        titleLabel.font = UITypography.microLabel
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(chevronView)
        addSubview(titleLabel)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 20),
            chevronView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            chevronView.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevronView.widthAnchor.constraint(equalToConstant: 10),
            chevronView.heightAnchor.constraint(equalToConstant: 10),
            titleLabel.leadingAnchor.constraint(equalTo: chevronView.trailingAnchor, constant: 4),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -4),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        setAccessibilityLabel(title)
        updateChevron()
        performAppearanceUpdate()
    }

    func applyTheme(_ theme: MewtyTheme) {
        self.theme = theme
        performAppearanceUpdate()
    }

    private func updateChevron() {
        let symbol = isExpanded ? "chevron.down" : "chevron.right"
        let cfg = NSImage.SymbolConfiguration(pointSize: 9, weight: .semibold)
        chevronView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(cfg)
    }

    override func updateAppearance() {
        let highlighted = isHovered || isPressed
        layer?.backgroundColor = highlighted ? theme.tabHoverBackground.cgColor : NSColor.clear.cgColor
        let color = highlighted ? theme.foreground.withAlpha(0.84).nsColor : theme.tertiary.nsColor
        chevronView.contentTintColor = color
        titleLabel.textColor = color
    }
}

// MARK: - Persistent Section Container

@MainActor
private final class DetailsSectionView: NSStackView {
    let headerLabel: NSTextField

    init(title: String, spacing: CGFloat = UISpacing.sm) {
        self.headerLabel = NSTextField(labelWithString: title)
        super.init(frame: .zero)

        orientation = .vertical
        alignment = .leading
        detachesHiddenViews = true
        self.spacing = spacing
        translatesAutoresizingMaskIntoConstraints = false

        headerLabel.font = UITypography.microLabel
        headerLabel.translatesAutoresizingMaskIntoConstraints = false
        addArrangedSubview(headerLabel)
        headerLabel.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }

    func addFullWidthSubview(_ view: NSView) {
        addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func setTitle(_ title: String) {
        if headerLabel.stringValue != title {
            headerLabel.stringValue = title
        }
    }

    func applyTheme(_ theme: MewtyTheme) {
        headerLabel.textColor = theme.tertiary.nsColor
    }
}

// MARK: - Streamlined Info Tab View

/// Focused Info tab inside `DetailsPanelView`:
/// - One live working-directory row (with Git branch only when present; click copies, right-click opens new tab or VS Code / Finder)
/// - Clickable Subagents tree (when present)
/// - On-demand collapsible Session & Processes technical details (TTY, Session ID, process tree)
/// - Never duplicates the stage header's title or status, and never lists directory files.
@MainActor
public final class DetailsInfoTabView: NSView {
    public var onNewTabInDirectory: ((String) -> Void)?
    public var onSelectSubagent: ((UUID, String) -> Void)?
    public var onTechnicalDetailsExpansionChanged: ((Bool) -> Void)?
    public var copyPathHandler: (String) -> Void = { path in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }
    public var copySessionIDHandler: (String) -> Void = { sessionID in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(sessionID, forType: .string)
    }
    public var openDirectoryHandler: (String) -> Void = { path in
        _ = WorkingDirectoryOpener.openInVSCodeOrFinder(path: path)
    }

    public private(set) var isTechnicalDetailsExpanded: Bool = false

    private var theme: MewtyTheme

    private let scrollView = NSScrollView()
    private let documentView = FlippedView()
    private let contentStack = NSStackView()

    // 1. Working Directory (single real row + optional Git branch)
    private let dirSection = DetailsSectionView(title: "WORKING DIRECTORY", spacing: 4)
    let directoryRow: DetailsDirectoryRowView

    // 2. Subagents (only when present)
    private let subagentsSection = DetailsSectionView(title: "SUBAGENTS", spacing: 4)
    private let subagentsStack = NSStackView()
    private lazy var subagentRows = StackRowPool<DetailsSubagentRowView>(in: subagentsStack)

    // 2b. Background tasks (only when active)
    private let backgroundTasksSection = DetailsSectionView(title: "BACKGROUND TASKS", spacing: 4)
    private let backgroundTasksStack = NSStackView()
    private lazy var backgroundTaskRows = StackRowPool<DetailsKeyValueRow>(in: backgroundTasksStack)

    // 3. Technical Details (on-demand collapsible: TTY, Session ID, Processes)
    private let technicalSection = NSStackView()
    private let technicalHeader: DetailsDisclosureHeaderView
    private let technicalContent = NSStackView()
    private let ttyRow: DetailsKeyValueRow
    let sessionIDRow: DetailsCopyableKeyValueRow
    private let processesStack = NSStackView()
    private lazy var processRows = StackRowPool<DetailsKeyValueRow>(in: processesStack)

    private var currentSnapshot: TabSnapshot?
    private var currentProcesses: [ProcessDescriptor] = []

    public init(
        theme: MewtyTheme = ThemeManager.shared.activeTheme
    ) {
        self.theme = theme
        self.directoryRow = DetailsDirectoryRowView(theme: theme)
        self.technicalHeader = DetailsDisclosureHeaderView(title: "SESSION & PROCESSES", theme: theme)
        self.ttyRow = DetailsKeyValueRow(theme: theme)
        self.sessionIDRow = DetailsCopyableKeyValueRow(copyMenuTitle: "Copy Session ID", theme: theme)

        super.init(frame: .zero)
        setup()
        applyTheme(theme)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup() {
        translatesAutoresizingMaskIntoConstraints = false

        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.borderType = .noBorder
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scrollView)

        documentView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = documentView

        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.detachesHiddenViews = true
        contentStack.spacing = UISpacing.lg
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(contentStack)

        setupDirectorySection()
        setupSubagentsSection()
        setupBackgroundTasksSection()
        setupTechnicalSection()

        for section in [dirSection, subagentsSection, backgroundTasksSection, technicalSection] {
            contentStack.addArrangedSubview(section)
            section.widthAnchor.constraint(equalTo: contentStack.widthAnchor).isActive = true
            section.isHidden = true
        }

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),

            documentView.topAnchor.constraint(equalTo: scrollView.contentView.topAnchor),
            documentView.leadingAnchor.constraint(equalTo: scrollView.contentView.leadingAnchor),
            documentView.trailingAnchor.constraint(equalTo: scrollView.contentView.trailingAnchor),

            contentStack.topAnchor.constraint(equalTo: documentView.topAnchor, constant: 12),
            contentStack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor, constant: 12),
            contentStack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor, constant: -12),
            contentStack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor, constant: -14),
        ])
    }

    private func setupDirectorySection() {
        directoryRow.onCopyPath = { [weak self] path in
            self?.copyPathHandler(path)
        }
        directoryRow.onNewTabInDirectory = { [weak self] path in
            self?.onNewTabInDirectory?(path)
        }
        directoryRow.onOpenDirectory = { [weak self] path in
            self?.openDirectoryHandler(path)
        }
        dirSection.addFullWidthSubview(directoryRow)
    }

    private func setupSubagentsSection() {
        subagentsStack.orientation = .vertical
        subagentsStack.alignment = .leading
        subagentsStack.detachesHiddenViews = true
        subagentsStack.spacing = 2
        subagentsStack.translatesAutoresizingMaskIntoConstraints = false
        subagentsSection.addFullWidthSubview(subagentsStack)
    }

    private func setupBackgroundTasksSection() {
        backgroundTasksStack.orientation = .vertical
        backgroundTasksStack.alignment = .leading
        backgroundTasksStack.detachesHiddenViews = true
        backgroundTasksStack.spacing = 3
        backgroundTasksStack.translatesAutoresizingMaskIntoConstraints = false
        backgroundTasksSection.addFullWidthSubview(backgroundTasksStack)
    }

    private func setupTechnicalSection() {
        technicalSection.orientation = .vertical
        technicalSection.alignment = .leading
        technicalSection.detachesHiddenViews = true
        technicalSection.spacing = 6
        technicalSection.translatesAutoresizingMaskIntoConstraints = false

        technicalHeader.onAction = { [weak self] in
            guard let self else { return }
            self.setTechnicalDetailsExpanded(!self.isTechnicalDetailsExpanded)
        }
        technicalSection.addArrangedSubview(technicalHeader)
        technicalHeader.widthAnchor.constraint(equalTo: technicalSection.widthAnchor).isActive = true

        technicalContent.orientation = .vertical
        technicalContent.alignment = .leading
        technicalContent.detachesHiddenViews = true
        technicalContent.spacing = 4
        technicalContent.isHidden = true
        technicalContent.translatesAutoresizingMaskIntoConstraints = false

        ttyRow.isHidden = true
        sessionIDRow.isHidden = true
        sessionIDRow.onCopyValue = { [weak self] sid in
            self?.copySessionIDHandler(sid)
        }
        technicalContent.addArrangedSubview(ttyRow)
        ttyRow.widthAnchor.constraint(equalTo: technicalContent.widthAnchor).isActive = true
        technicalContent.addArrangedSubview(sessionIDRow)
        sessionIDRow.widthAnchor.constraint(equalTo: technicalContent.widthAnchor).isActive = true

        processesStack.orientation = .vertical
        processesStack.alignment = .leading
        processesStack.detachesHiddenViews = true
        processesStack.spacing = 3
        processesStack.translatesAutoresizingMaskIntoConstraints = false
        technicalContent.addArrangedSubview(processesStack)
        processesStack.widthAnchor.constraint(equalTo: technicalContent.widthAnchor).isActive = true

        technicalSection.addArrangedSubview(technicalContent)
        technicalContent.widthAnchor.constraint(equalTo: technicalSection.widthAnchor).isActive = true
    }

    // MARK: - Public API

    public func setTechnicalDetailsExpanded(_ expanded: Bool) {
        guard isTechnicalDetailsExpanded != expanded else { return }
        isTechnicalDetailsExpanded = expanded
        technicalHeader.isExpanded = expanded
        technicalContent.isHidden = !expanded
        if expanded, let snapshot = currentSnapshot {
            updateTechnicalRows(snapshot: snapshot, processes: currentProcesses)
        }
        onTechnicalDetailsExpansionChanged?(expanded)
    }

    public func applyTheme(_ theme: MewtyTheme) {
        self.theme = theme

        CATransaction.withoutActions {
            dirSection.applyTheme(theme)
            subagentsSection.applyTheme(theme)
            backgroundTasksSection.applyTheme(theme)
        }

        directoryRow.applyTheme(theme)
        technicalHeader.applyTheme(theme)
        ttyRow.applyTheme(theme)
        sessionIDRow.applyTheme(theme)

        for row in subagentRows.rows {
            row.applyTheme(theme)
        }
        for row in backgroundTaskRows.rows {
            row.applyTheme(theme)
        }
        for row in processRows.rows {
            row.applyTheme(theme)
        }
    }

    public func update(snapshot: TabSnapshot?, processes: [ProcessDescriptor]) {
        currentSnapshot = snapshot
        currentProcesses = processes

        guard let snapshot else {
            dirSection.isHidden = true
            subagentsSection.isHidden = true
            backgroundTasksSection.isHidden = true
            technicalSection.isHidden = true
            subagentRows.hideAll()
            backgroundTaskRows.hideAll()
            processRows.hideAll()
            return
        }

        // 1. Working directory (single real row; Git branch only when present)
        if !snapshot.workingDirectory.isEmpty {
            directoryRow.configure(
                workingDirectory: snapshot.workingDirectory,
                gitBranch: snapshot.gitBranch,
                theme: theme
            )
            dirSection.isHidden = false
        } else {
            dirSection.isHidden = true
        }

        // 2. Subagents
        updateSubagents(snapshot: snapshot)

        // 2b. Background tasks
        updateBackgroundTasks(snapshot: snapshot)

        // 3. Technical details (on-demand collapsible: TTY, Session ID, Processes)
        let hasTTY = snapshot.ttyName?.isEmpty == false
        let hasSessionID = snapshot.sessionID?.isEmpty == false
        let hasTechnicalInfo = hasTTY || hasSessionID || !processes.isEmpty
        technicalSection.isHidden = !hasTechnicalInfo
        technicalContent.isHidden = !(hasTechnicalInfo && isTechnicalDetailsExpanded)
        if hasTechnicalInfo && isTechnicalDetailsExpanded {
            updateTechnicalRows(snapshot: snapshot, processes: processes)
        }
    }

    // MARK: - Section Updaters

    private func updateSubagents(snapshot: TabSnapshot) {
        if snapshot.subagents.isEmpty {
            subagentsSection.isHidden = true
            subagentRows.hideAll()
            return
        }

        let activeCount = snapshot.subagents.reduce(into: 0) { count, node in
            if node.isActive { count += 1 }
        }
        let title = activeCount > 0
            ? "SUBAGENTS (\(activeCount)/\(snapshot.subagents.count))"
            : "SUBAGENTS (\(snapshot.subagents.count))"
        subagentsSection.setTitle(title)
        subagentsSection.isHidden = false

        subagentRows.show(snapshot.subagents.inOrder) {
            let row = DetailsSubagentRowView(theme: theme)
            row.onAction = { [weak self, weak row] in
                guard let tabID = row?.tabID, let subID = row?.subagentID else { return }
                self?.onSelectSubagent?(tabID, subID)
            }
            return row
        } configure: { row, node in
            row.configure(
                node: node,
                tabID: snapshot.id,
                isSelected: snapshot.selectedSubagentID == node.id,
                theme: theme
            )
        }
    }

    private func updateBackgroundTasks(snapshot: TabSnapshot) {
        if snapshot.activeBackgroundTasks.isEmpty {
            backgroundTasksSection.isHidden = true
            backgroundTaskRows.hideAll()
            return
        }

        backgroundTasksSection.setTitle("BACKGROUND TASKS (\(snapshot.activeBackgroundTasks.count))")
        backgroundTasksSection.isHidden = false
        backgroundTaskRows.show(snapshot.activeBackgroundTasks) {
            DetailsKeyValueRow(theme: theme)
        } configure: { row, task in
            let shortKey = task.id.split(separator: "/").last.map(String.init) ?? task.id
            let label = task.summary?.isEmpty == false ? task.summary! : "Running"
            row.configure(key: shortKey, value: label, tooltip: "\(task.id)\n\(label)", theme: theme)
        }
    }

    private func updateTechnicalRows(snapshot: TabSnapshot, processes: [ProcessDescriptor]) {
        if let tty = snapshot.ttyName, !tty.isEmpty {
            ttyRow.configure(key: "TTY", value: tty, theme: theme)
            ttyRow.isHidden = false
        } else {
            ttyRow.isHidden = true
        }

        if let sid = snapshot.sessionID, !sid.isEmpty {
            let shortID = sid.count > 14 ? String(sid.prefix(14)) + "…" : sid
            sessionIDRow.configure(key: "Session", displayValue: shortID, fullValue: sid, theme: theme)
            sessionIDRow.isHidden = false
        } else {
            sessionIDRow.isHidden = true
        }

        let capped = Array(processes.prefix(6))
        if capped.isEmpty {
            processesStack.isHidden = true
            processRows.hideAll()
        } else {
            processesStack.isHidden = false
            processRows.show(capped) {
                DetailsKeyValueRow(theme: theme)
            } configure: { row, process in
                let label = process.arguments.first.map { ($0 as NSString).lastPathComponent }
                    ?? process.processName
                    ?? process.executablePath.map { ($0 as NSString).lastPathComponent }
                    ?? "pid \(process.pid)"
                row.configure(
                    key: "\(process.pid)",
                    value: label,
                    tooltip: process.arguments.joined(separator: " "),
                    theme: theme
                )
            }
        }
    }
}
