import AppKit
import Foundation
import QuartzCore

// MARK: - Compact Quick Action Chip (Copy / Finder / New Tab)

@MainActor
private final class DetailsActionChip: HoverTrackingView {
    private var theme: MewtyTheme
    private var symbolName: String
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")

    init(symbolName: String, title: String, theme: MewtyTheme) {
        self.theme = theme
        self.symbolName = symbolName
        super.init(frame: .zero)

        tracksOutsideKeyWindow = true
        isInteractive = true
        layer?.cornerRadius = UIRadius.xs
        translatesAutoresizingMaskIntoConstraints = false

        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = UITypography.badge
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(titleLabel)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 22),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 4),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        configure(symbolName: symbolName, title: title, toolTip: nil)
        performAppearanceUpdate()
    }

    func configure(symbolName: String, title: String, toolTip: String?) {
        if self.symbolName != symbolName || iconView.image == nil {
            self.symbolName = symbolName
            let cfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
            iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: title)?
                .withSymbolConfiguration(cfg)
        }
        if titleLabel.stringValue != title {
            titleLabel.stringValue = title
        }
        self.toolTip = toolTip
        setAccessibilityLabel(toolTip ?? title)
    }

    func applyTheme(_ theme: MewtyTheme) {
        self.theme = theme
        performAppearanceUpdate()
    }

    override func updateAppearance() {
        let highlighted = isHovered || isPressed
        layer?.backgroundColor = (highlighted ? theme.tabActiveBackground : theme.tabHoverBackground).cgColor
        let fg = highlighted ? theme.tabActiveForeground.nsColor : theme.foreground.withAlpha(0.76).nsColor
        iconView.contentTintColor = fg
        titleLabel.textColor = fg
    }
}

// MARK: - Persistent Key / Value Row (TTY, Session ID, Processes)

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

// MARK: - Clickable Pooled Subagent Row (L1 Jump + Selected Highlight)

@MainActor
private final class DetailsSubagentRowView: HoverTrackingView {
    private(set) var tabID: UUID?
    private(set) var subagentID: String?

    private var currentNode: SubagentNode?
    private var isSelectedRow: Bool = false
    private var indicatorStyle: TabStatusIndicatorStyle = .glowDot
    private var theme: MewtyTheme

    private let dotView = StatusDotView(diameter: 5)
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
        item: SubagentTreeItem,
        tabID: UUID,
        isSelected: Bool,
        indicatorStyle: TabStatusIndicatorStyle,
        theme: MewtyTheme
    ) {
        let node = item.node
        self.tabID = tabID
        self.subagentID = node.id
        self.currentNode = node
        self.isSelectedRow = isSelected
        self.indicatorStyle = indicatorStyle
        self.theme = theme

        let indent = 6.0 + CGFloat(min(max(item.depth, 0), 3)) * 10.0
        if dotLeadingConstraint.constant != indent {
            dotLeadingConstraint.constant = indent
        }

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

    func applyTheme(_ theme: MewtyTheme, indicatorStyle: TabStatusIndicatorStyle) {
        self.theme = theme
        self.indicatorStyle = indicatorStyle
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
            dotView.configure(subagentState: node.state, theme: theme, indicatorStyle: indicatorStyle)
        }
    }
}

// MARK: - Pooled Directory File Row (Injected Settings, Standard Click + Double-Click)

@MainActor
private final class DetailsFileRowView: HoverTrackingView {
    var onWillBeginClick: ((DetailsFileRowView) -> Void)?

    private var displayPreferences: ChromeDisplayPreferences
    private var entry: DirectoryEntry?
    private var theme: MewtyTheme
    private var lastIsDirectory: Bool?
    private var lastMouseDownClickCount = 0
    private nonisolated(unsafe) var pendingSingleClickTask: Task<Void, Never>?

    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")

    deinit {
        pendingSingleClickTask?.cancel()
    }

    init(theme: MewtyTheme, displayPreferences: ChromeDisplayPreferences) {
        self.theme = theme
        self.displayPreferences = displayPreferences
        super.init(frame: .zero)

        tracksOutsideKeyWindow = false
        isInteractive = true
        layer?.cornerRadius = UIRadius.xs
        translatesAutoresizingMaskIntoConstraints = false

        iconView.translatesAutoresizingMaskIntoConstraints = false

        nameLabel.font = UITypography.caption
        nameLabel.lineBreakMode = .byTruncatingMiddle
        nameLabel.maximumNumberOfLines = 1
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(nameLabel)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 22),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 14),
            nameLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 5),
            nameLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            nameLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    func configure(entry: DirectoryEntry, theme: MewtyTheme) {
        pendingSingleClickTask?.cancel()
        pendingSingleClickTask = nil
        self.entry = entry
        self.theme = theme

        if lastIsDirectory != entry.isDirectory {
            lastIsDirectory = entry.isDirectory
            let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .regular)
            iconView.image = NSImage(
                systemSymbolName: entry.isDirectory ? "folder" : "doc.text",
                accessibilityDescription: entry.name
            )?.withSymbolConfiguration(cfg)
        }

        if nameLabel.stringValue != entry.name {
            nameLabel.stringValue = entry.name
        }
        refreshTooltip()
        setAccessibilityLabel(entry.isDirectory ? "Folder \(entry.name)" : "File \(entry.name)")
        syncHoverStateFromCursor()
        performAppearanceUpdate()
    }

    func cancelPendingClick() {
        pendingSingleClickTask?.cancel()
        pendingSingleClickTask = nil
    }

    func applyDisplayPreferences(_ preferences: ChromeDisplayPreferences) {
        guard displayPreferences != preferences else { return }
        displayPreferences = preferences
        refreshTooltip()
    }

    func refreshTooltip() {
        guard let entry else { return }
        let clickHint: String = switch displayPreferences.clickFileBehavior {
        case .copyPath: "Click to copy path"
        case .openInEditor: "Click to open in \(displayPreferences.externalEditor.displayTitle)"
        case .revealInFinder: "Click to reveal in Finder"
        }
        toolTip = "\(entry.path) — \(clickHint), double-click to reveal in Finder"
    }

    func applyTheme(_ theme: MewtyTheme) {
        self.theme = theme
        performAppearanceUpdate()
    }

    override func updateAppearance() {
        let highlighted = isHovered || isPressed
        layer?.backgroundColor = highlighted ? theme.tabHoverBackground.cgColor : NSColor.clear.cgColor
        iconView.contentTintColor = highlighted
            ? theme.foreground.withAlpha(0.76).nsColor
            : theme.tertiary.nsColor
        nameLabel.textColor = highlighted
            ? theme.foreground.withAlpha(0.92).nsColor
            : theme.foreground.withAlpha(0.74).nsColor
    }

    override func mouseDown(with event: NSEvent) {
        lastMouseDownClickCount = event.clickCount
        if event.clickCount >= 2 {
            pendingSingleClickTask?.cancel()
            pendingSingleClickTask = nil
        }
        super.mouseDown(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        defer { lastMouseDownClickCount = 0 }
        super.mouseUp(with: event)
    }

    override func performAction() {
        guard let entry else { return }
        onWillBeginClick?(self)

        let clickCount = lastMouseDownClickCount
        lastMouseDownClickCount = 0
        guard clickCount <= 2 else { return }

        let behavior = displayPreferences.clickFileBehavior
        let editor = displayPreferences.externalEditor
        if clickCount == 2 {
            cancelPendingClick()
            // If single-click already revealed in Finder, ignore click #2 to avoid duplicate activation.
            guard behavior != .revealInFinder else { return }
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
            return
        }

        if behavior == .revealInFinder {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: entry.path)])
            return
        }

        // Defer single-click behavior briefly so a double-click cancels it and only reveals in Finder.
        let targetPath = entry.path
        let delaySeconds = min(0.26, max(0.15, NSEvent.doubleClickInterval * 0.5))
        let delayNs = UInt64(delaySeconds * 1_000_000_000)

        cancelPendingClick()
        pendingSingleClickTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled, let self else { return }
            self.pendingSingleClickTask = nil
            switch behavior {
            case .copyPath:
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(targetPath, forType: .string)
            case .openInEditor:
                editor.open(path: targetPath)
            case .revealInFinder:
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: targetPath)])
            }
        }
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

// MARK: - Dedicated Info Tab View (In-Place Updates + Async Directory Service)

@MainActor
public final class DetailsInfoTabView: NSView {
    public var onNewTabInDirectory: ((String) -> Void)?
    public var onSelectSubagent: ((UUID, String) -> Void)?

    private var theme: MewtyTheme
    private var displayPreferences: ChromeDisplayPreferences
    private let directoryService: DirectoryListingService

    private let scrollView = NSScrollView()
    private let documentView = FlippedView()
    private let contentStack = NSStackView()

    // 1. Working Directory & Quick Actions
    private let dirSection = DetailsSectionView(title: "WORKING DIRECTORY", spacing: 6)
    private let pathLabel = NSTextField(wrappingLabelWithString: "")
    private let branchRow = NSStackView()
    private let branchIcon = NSImageView()
    private let branchLabel = NSTextField(labelWithString: "")
    private let copyChip: DetailsActionChip
    private let openChip: DetailsActionChip
    private let newTabChip: DetailsActionChip

    // 2. Session Context
    private let sessionSection = DetailsSectionView(title: "SESSION", spacing: 6)
    private let statusDot = StatusDotView(diameter: 6)
    private let statusLabel = NSTextField(labelWithString: "")
    private let ttyRow: DetailsKeyValueRow
    private let sessionIDRow: DetailsKeyValueRow

    // 3. Subagents
    private let subagentsSection = DetailsSectionView(title: "SUBAGENTS", spacing: 4)
    private let subagentsStack = NSStackView()
    private var subagentRowPool: [DetailsSubagentRowView] = []
    private var visibleSubagentCount: Int = 0

    // 4. Running Processes
    private let processesSection = DetailsSectionView(title: "PROCESSES", spacing: 4)
    private let processesStack = NSStackView()
    private var processRowPool: [DetailsKeyValueRow] = []
    private var visibleProcessCount: Int = 0

    // 5. Directory Files (Async)
    private let filesSection = DetailsSectionView(title: "FILES", spacing: 2)
    private let filesStack = NSStackView()
    private var fileRowPool: [DetailsFileRowView] = []
    private var visibleFileCount: Int = 0
    private let filesOverflowLabel = NSTextField(labelWithString: "")

    private var currentSnapshot: TabSnapshot?
    private var lastDirectoryResult: DirectoryListingResult?
    private var lastDirectoryListedAt: Date?
    private var inFlightDirectoryPath: String?
    private var directoryLoadGeneration: UInt64 = 0
    private nonisolated(unsafe) var directoryLoadTask: Task<Void, Never>?
    private nonisolated(unsafe) var trailingDirectoryRefreshTask: Task<Void, Never>?
    private static let directoryRefreshThrottleSeconds: TimeInterval = 5.0
    private static let maxRetainedPooledRows = 32

    public init(
        theme: MewtyTheme = ThemeManager.shared.activeTheme,
        settings: MewtySettings = .shared,
        displayPreferences: ChromeDisplayPreferences? = nil,
        directoryService: DirectoryListingService = DirectoryListingService()
    ) {
        self.theme = theme
        self.displayPreferences = displayPreferences ?? ChromeDisplayPreferences(from: settings.values)
        self.directoryService = directoryService

        self.copyChip = DetailsActionChip(symbolName: "doc.on.doc", title: "Copy", theme: theme)
        self.openChip = DetailsActionChip(symbolName: "arrow.up.forward.app", title: "Open", theme: theme)
        self.newTabChip = DetailsActionChip(symbolName: "plus", title: "Tab", theme: theme)
        self.ttyRow = DetailsKeyValueRow(theme: theme)
        self.sessionIDRow = DetailsKeyValueRow(theme: theme)

        super.init(frame: .zero)
        setup()
        applyTheme(theme)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        directoryLoadTask?.cancel()
        trailingDirectoryRefreshTask?.cancel()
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
        setupSessionSection()
        setupSubagentsSection()
        setupProcessesSection()
        setupFilesSection()

        for section in [dirSection, sessionSection, subagentsSection, processesSection, filesSection] {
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
        pathLabel.font = UITypography.monoRow
        pathLabel.isSelectable = true
        pathLabel.translatesAutoresizingMaskIntoConstraints = false
        dirSection.addFullWidthSubview(pathLabel)

        branchRow.orientation = .horizontal
        branchRow.alignment = .centerY
        branchRow.spacing = 5
        branchRow.translatesAutoresizingMaskIntoConstraints = false

        let branchCfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .medium)
        branchIcon.image = NSImage(systemSymbolName: "arrow.triangle.branch", accessibilityDescription: "Git branch")?
            .withSymbolConfiguration(branchCfg)
        branchIcon.translatesAutoresizingMaskIntoConstraints = false

        branchLabel.font = UITypography.monoRow
        branchLabel.lineBreakMode = .byTruncatingTail
        branchLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        branchLabel.translatesAutoresizingMaskIntoConstraints = false

        branchRow.addArrangedSubview(branchIcon)
        branchRow.addArrangedSubview(branchLabel)
        branchRow.isHidden = true
        dirSection.addArrangedSubview(branchRow)

        let actionsContainer = NSView()
        actionsContainer.translatesAutoresizingMaskIntoConstraints = false

        let actionsRow = NSStackView(views: [copyChip, openChip, newTabChip])
        actionsRow.orientation = .horizontal
        actionsRow.spacing = UISpacing.sm
        actionsRow.translatesAutoresizingMaskIntoConstraints = false
        actionsContainer.addSubview(actionsRow)

        NSLayoutConstraint.activate([
            actionsRow.topAnchor.constraint(equalTo: actionsContainer.topAnchor),
            actionsRow.leadingAnchor.constraint(equalTo: actionsContainer.leadingAnchor),
            actionsRow.trailingAnchor.constraint(lessThanOrEqualTo: actionsContainer.trailingAnchor),
            actionsRow.bottomAnchor.constraint(equalTo: actionsContainer.bottomAnchor),
        ])

        copyChip.onAction = { [weak self] in
            guard let dir = self?.currentSnapshot?.workingDirectory else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(dir, forType: .string)
        }
        openChip.onAction = { [weak self] in
            guard let self, let dir = self.currentSnapshot?.workingDirectory else { return }
            self.displayPreferences.externalEditor.open(path: dir)
        }
        newTabChip.onAction = { [weak self] in
            guard let dir = self?.currentSnapshot?.workingDirectory else { return }
            self?.onNewTabInDirectory?(dir)
        }

        dirSection.addFullWidthSubview(actionsContainer)
    }

    private func setupSessionSection() {
        let statusRow = NSStackView()
        statusRow.orientation = .horizontal
        statusRow.alignment = .centerY
        statusRow.spacing = UISpacing.sm
        statusRow.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = UITypography.caption(weight: .medium)
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        statusRow.addArrangedSubview(statusDot)
        statusRow.addArrangedSubview(statusLabel)
        sessionSection.addArrangedSubview(statusRow)

        ttyRow.isHidden = true
        sessionIDRow.isHidden = true
        sessionSection.addFullWidthSubview(ttyRow)
        sessionSection.addFullWidthSubview(sessionIDRow)
    }

    private func setupSubagentsSection() {
        subagentsStack.orientation = .vertical
        subagentsStack.alignment = .leading
        subagentsStack.detachesHiddenViews = true
        subagentsStack.spacing = 2
        subagentsStack.translatesAutoresizingMaskIntoConstraints = false
        subagentsSection.addFullWidthSubview(subagentsStack)
    }

    private func setupProcessesSection() {
        processesStack.orientation = .vertical
        processesStack.alignment = .leading
        processesStack.detachesHiddenViews = true
        processesStack.spacing = 4
        processesStack.translatesAutoresizingMaskIntoConstraints = false
        processesSection.addFullWidthSubview(processesStack)
    }

    private func setupFilesSection() {
        filesStack.orientation = .vertical
        filesStack.alignment = .leading
        filesStack.detachesHiddenViews = true
        filesStack.spacing = 1
        filesStack.translatesAutoresizingMaskIntoConstraints = false
        filesSection.addFullWidthSubview(filesStack)

        filesOverflowLabel.font = UITypography.compactRowSubtitle
        filesOverflowLabel.isHidden = true
        filesOverflowLabel.translatesAutoresizingMaskIntoConstraints = false
        filesSection.addFullWidthSubview(filesOverflowLabel)
    }

    // MARK: - Public Updates

    public func cancelPendingWork() {
        directoryLoadGeneration &+= 1
        inFlightDirectoryPath = nil
        lastDirectoryListedAt = nil
        directoryLoadTask?.cancel()
        directoryLoadTask = nil
        trailingDirectoryRefreshTask?.cancel()
        trailingDirectoryRefreshTask = nil
        for row in fileRowPool {
            row.cancelPendingClick()
        }
    }

    public func applyDisplayPreferences(_ preferences: ChromeDisplayPreferences) {
        guard displayPreferences != preferences else { return }
        displayPreferences = preferences

        let editorApp = preferences.externalEditor
        openChip.configure(
            symbolName: editorApp == .finder ? "folder" : "arrow.up.forward.app",
            title: editorApp == .finder ? "Finder" : "Open",
            toolTip: "Open in \(editorApp.displayTitle)"
        )

        if let snapshot = currentSnapshot {
            statusDot.configure(
                status: snapshot.status,
                theme: theme,
                indicatorStyle: preferences.statusIndicatorStyle,
                hasUnreadNotification: snapshot.hasUnreadNotification,
                isActiveTab: snapshot.isActive,
                agentKind: snapshot.agentKind
            )
        }

        for row in subagentRowPool {
            row.applyTheme(theme, indicatorStyle: preferences.statusIndicatorStyle)
        }
        for row in fileRowPool {
            row.applyDisplayPreferences(preferences)
        }
    }

    public func applyTheme(_ theme: MewtyTheme) {
        self.theme = theme
        let indicatorStyle = displayPreferences.statusIndicatorStyle

        CATransaction.withoutActions {
            for section in [dirSection, sessionSection, subagentsSection, processesSection, filesSection] {
                section.applyTheme(theme)
            }

            pathLabel.textColor = theme.foreground.withAlpha(0.88).nsColor
            branchIcon.contentTintColor = theme.accent.nsColor
            branchLabel.textColor = theme.foreground.withAlpha(0.84).nsColor
            statusLabel.textColor = theme.foreground.withAlpha(0.88).nsColor
            filesOverflowLabel.textColor = theme.tertiary.nsColor
        }

        copyChip.applyTheme(theme)
        openChip.applyTheme(theme)
        newTabChip.applyTheme(theme)
        ttyRow.applyTheme(theme)
        sessionIDRow.applyTheme(theme)

        if let snapshot = currentSnapshot {
            statusDot.configure(
                status: snapshot.status,
                theme: theme,
                indicatorStyle: indicatorStyle,
                hasUnreadNotification: snapshot.hasUnreadNotification,
                isActiveTab: snapshot.isActive,
                agentKind: snapshot.agentKind
            )
        }

        for row in subagentRowPool {
            row.applyTheme(theme, indicatorStyle: indicatorStyle)
        }
        for row in processRowPool {
            row.applyTheme(theme)
        }
        for row in fileRowPool {
            row.applyTheme(theme)
        }
    }

    public func update(snapshot: TabSnapshot?, processes: [ProcessDescriptor]) {
        currentSnapshot = snapshot

        guard let snapshot else {
            cancelPendingWork()
            for section in [dirSection, sessionSection, subagentsSection, processesSection, filesSection] {
                section.isHidden = true
            }
            return
        }

        let editorApp = displayPreferences.externalEditor
        openChip.configure(
            symbolName: editorApp == .finder ? "folder" : "arrow.up.forward.app",
            title: editorApp == .finder ? "Finder" : "Open",
            toolTip: "Open in \(editorApp.displayTitle)"
        )

        // 2. Session & Status
        sessionSection.isHidden = false
        let statusText: String = switch snapshot.status {
        case .idle: snapshot.agentKind == .shell ? "Idle" : "Done"
        case .running: "Working"
        case .waitingInput: "Needs attention"
        }
        statusLabel.stringValue = "\(snapshot.agentKind.displayName) · \(statusText)"
        statusDot.configure(
            status: snapshot.status,
            theme: theme,
            indicatorStyle: displayPreferences.statusIndicatorStyle,
            hasUnreadNotification: snapshot.hasUnreadNotification,
            isActiveTab: snapshot.isActive,
            agentKind: snapshot.agentKind
        )

        if let tty = snapshot.ttyName, !tty.isEmpty {
            ttyRow.configure(key: "TTY", value: tty, theme: theme)
            ttyRow.isHidden = false
        } else {
            ttyRow.isHidden = true
        }

        if let sid = snapshot.sessionID, !sid.isEmpty {
            let shortID = sid.count > 14 ? String(sid.prefix(14)) + "…" : sid
            sessionIDRow.configure(key: "Session", value: shortID, tooltip: sid, theme: theme)
            sessionIDRow.isHidden = false
        } else {
            sessionIDRow.isHidden = true
        }

        // 3. Subagents (clickable -> L1 jump, with selected highlight)
        updateSubagents(snapshot: snapshot, indicatorStyle: displayPreferences.statusIndicatorStyle)

        // 4. Running Processes
        updateProcesses(processes)

        // 5. Directory Files (async off-MainActor with mtime cache invalidation)
        for idx in 0 ..< visibleFileCount where idx < fileRowPool.count {
            fileRowPool[idx].refreshTooltip()
        }
        scheduleDirectoryListing(for: snapshot.workingDirectory)
    }

    // MARK: - Section Updaters

    private func updateSubagents(snapshot: TabSnapshot, indicatorStyle: TabStatusIndicatorStyle) {
        if snapshot.subagents.isEmpty {
            subagentsSection.isHidden = true
            visibleSubagentCount = 0
            for row in subagentRowPool where !row.isHidden {
                row.isHidden = true
            }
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

        let items = snapshot.subagents.flattenedTreeItems()
        while subagentRowPool.count < items.count {
            let row = DetailsSubagentRowView(theme: theme)
            row.onAction = { [weak self, weak row] in
                guard let tabID = row?.tabID, let subID = row?.subagentID else { return }
                self?.onSelectSubagent?(tabID, subID)
            }
            subagentsStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: subagentsStack.widthAnchor).isActive = true
            subagentRowPool.append(row)
        }

        visibleSubagentCount = items.count
        for (idx, item) in items.enumerated() {
            let row = subagentRowPool[idx]
            row.configure(
                item: item,
                tabID: snapshot.id,
                isSelected: snapshot.selectedSubagentID == item.node.id,
                indicatorStyle: indicatorStyle,
                theme: theme
            )
            if row.isHidden {
                row.isHidden = false
            }
        }

        if items.count < subagentRowPool.count {
            let maxRetained = max(items.count, Self.maxRetainedPooledRows)
            if subagentRowPool.count > maxRetained {
                for row in subagentRowPool[maxRetained...] {
                    subagentsStack.removeArrangedSubview(row)
                    row.removeFromSuperview()
                }
                subagentRowPool.removeSubrange(maxRetained...)
            }
            for idx in items.count ..< subagentRowPool.count {
                if !subagentRowPool[idx].isHidden {
                    subagentRowPool[idx].isHidden = true
                }
            }
        }
    }

    private func updateProcesses(_ processes: [ProcessDescriptor]) {
        let capped = Array(processes.prefix(6))
        if capped.isEmpty {
            processesSection.isHidden = true
            visibleProcessCount = 0
            for row in processRowPool where !row.isHidden {
                row.isHidden = true
            }
            return
        }

        processesSection.isHidden = false
        while processRowPool.count < capped.count {
            let row = DetailsKeyValueRow(theme: theme)
            processesStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: processesStack.widthAnchor).isActive = true
            processRowPool.append(row)
        }

        visibleProcessCount = capped.count
        for (idx, proc) in capped.enumerated() {
            let label = proc.arguments.first.map { ($0 as NSString).lastPathComponent }
                ?? proc.processName
                ?? proc.executablePath.map { ($0 as NSString).lastPathComponent }
                ?? "pid \(proc.pid)"
            let row = processRowPool[idx]
            row.configure(
                key: "\(proc.pid)",
                value: label,
                tooltip: proc.arguments.joined(separator: " "),
                theme: theme
            )
            if row.isHidden {
                row.isHidden = false
            }
        }

        if capped.count < processRowPool.count {
            for idx in capped.count ..< processRowPool.count {
                if !processRowPool[idx].isHidden {
                    processRowPool[idx].isHidden = true
                }
            }
        }
    }

    private func scheduleDirectoryListing(for directory: String) {
        let normalizedTarget = PathUtils.normalize(PathUtils.expandTilde(directory))
        if let last = lastDirectoryResult, last.directoryPath != normalizedTarget {
            lastDirectoryResult = nil
            lastDirectoryListedAt = nil
            trailingDirectoryRefreshTask?.cancel()
            trailingDirectoryRefreshTask = nil
            filesSection.isHidden = true
            visibleFileCount = 0
        }

        // Throttle rapid metadata ticks for the same directory while scheduling a single
        // trailing refresh so newly created/deleted files are never permanently missed.
        if let last = lastDirectoryResult,
           last.directoryPath == normalizedTarget,
           let listedAt = lastDirectoryListedAt
        {
            let elapsed = Date().timeIntervalSince(listedAt)
            if elapsed < Self.directoryRefreshThrottleSeconds {
                let remaining = max(0.1, Self.directoryRefreshThrottleSeconds - elapsed)
                if trailingDirectoryRefreshTask == nil {
                    let generation = directoryLoadGeneration
                    trailingDirectoryRefreshTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(remaining))
                        guard !Task.isCancelled,
                              let self,
                              self.directoryLoadGeneration == generation,
                              let activeDir = self.currentSnapshot?.workingDirectory
                        else { return }
                        self.trailingDirectoryRefreshTask = nil
                        self.lastDirectoryListedAt = nil
                        self.scheduleDirectoryListing(for: activeDir)
                    }
                }
                return
            }
        }

        // Coalesce rapid updates for the exact same directory while a listing is already in flight.
        if directoryLoadTask != nil && inFlightDirectoryPath == normalizedTarget {
            return
        }

        trailingDirectoryRefreshTask?.cancel()
        trailingDirectoryRefreshTask = nil

        directoryLoadGeneration &+= 1
        let generation = directoryLoadGeneration
        inFlightDirectoryPath = normalizedTarget
        let service = directoryService

        directoryLoadTask?.cancel()
        directoryLoadTask = Task { @MainActor [weak self] in
            let result = await service.list(
                directory: directory,
                maxItems: DirectoryListingService.defaultMaxItems
            )
            guard !Task.isCancelled,
                  let self,
                  self.directoryLoadGeneration == generation
            else { return }
            self.inFlightDirectoryPath = nil
            self.directoryLoadTask = nil
            self.lastDirectoryListedAt = Date()
            self.applyDirectoryListing(result)
        }
    }

    private func applyDirectoryListing(_ result: DirectoryListingResult) {
        if lastDirectoryResult == result {
            filesSection.isHidden = result.entries.isEmpty
            return
        }
        lastDirectoryResult = result

        if result.entries.isEmpty {
            filesSection.isHidden = true
            visibleFileCount = 0
            filesOverflowLabel.isHidden = true
            for row in fileRowPool where !row.isHidden {
                row.cancelPendingClick()
                row.isHidden = true
            }
            return
        }

        filesSection.isHidden = false
        while fileRowPool.count < result.entries.count {
            let row = DetailsFileRowView(theme: theme, displayPreferences: displayPreferences)
            row.onWillBeginClick = { [weak self] clickedRow in
                guard let self else { return }
                for other in self.fileRowPool where other !== clickedRow {
                    other.cancelPendingClick()
                }
            }
            filesStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: filesStack.widthAnchor).isActive = true
            fileRowPool.append(row)
        }

        visibleFileCount = result.entries.count
        for (idx, entry) in result.entries.enumerated() {
            let row = fileRowPool[idx]
            row.configure(entry: entry, theme: theme)
            if row.isHidden {
                row.isHidden = false
            }
        }

        if result.entries.count < fileRowPool.count {
            let maxRetained = max(result.entries.count, Self.maxRetainedPooledRows)
            if fileRowPool.count > maxRetained {
                for row in fileRowPool[maxRetained...] {
                    filesStack.removeArrangedSubview(row)
                    row.removeFromSuperview()
                }
                fileRowPool.removeSubrange(maxRetained...)
            }
            for idx in result.entries.count ..< fileRowPool.count {
                if !fileRowPool[idx].isHidden {
                    fileRowPool[idx].isHidden = true
                }
            }
        }

        if result.overflowCount > 0 {
            filesOverflowLabel.stringValue = "… \(result.overflowCount) more"
            filesOverflowLabel.isHidden = false
        } else {
            filesOverflowLabel.isHidden = true
        }
    }
}
