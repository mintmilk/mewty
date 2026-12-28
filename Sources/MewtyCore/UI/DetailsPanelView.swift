import AppKit
import Foundation

// MARK: - Shared Flipped Document & Drag Header

@MainActor
private final class DetailsDragHeaderView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.zoom(nil)
        }
    }
}

@MainActor
private final class DetailsFlippedView: NSView {
    override var isFlipped: Bool { true }
}

// MARK: - Minimal Segmented Tab Pill Button

@MainActor
private final class DetailsTabButton: NSView {
    var onSelect: (() -> Void)?
    var isSelected: Bool = false {
        didSet { applyStyle() }
    }

    private var theme: MewtyTheme
    private let label = NSTextField(labelWithString: "")
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(title: String, theme: MewtyTheme) {
        self.theme = theme
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        translatesAutoresizingMaskIntoConstraints = false

        label.stringValue = title
        label.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyTheme(_ theme: MewtyTheme) {
        self.theme = theme
        applyStyle()
    }

    func setTitle(_ title: String) {
        if label.stringValue != title {
            label.stringValue = title
        }
    }

    private func applyStyle() {
        if isSelected {
            layer?.backgroundColor = theme.tabActiveBackground.cgColor
            label.textColor = theme.tabActiveForeground.nsColor
        } else if isHovered {
            layer?.backgroundColor = theme.tabHoverBackground.cgColor
            label.textColor = theme.foreground.withAlpha(0.84).nsColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            label.textColor = theme.secondary.nsColor
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        isHovered = true
        applyStyle()
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        applyStyle()
    }

    override func mouseDown(with _: NSEvent) {
        onSelect?()
    }
}

// MARK: - Compact Quick Action Chip (Copy / Finder / New Tab)

@MainActor
private final class DetailsActionChip: NSView {
    var onClick: (() -> Void)?

    private let theme: MewtyTheme
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(symbolName: String, title: String, theme: MewtyTheme) {
        self.theme = theme
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 5
        translatesAutoresizingMaskIntoConstraints = false

        let cfg = NSImage.SymbolConfiguration(pointSize: 10, weight: .medium)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: title)?
            .withSymbolConfiguration(cfg)
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.stringValue = title
        titleLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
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
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func applyStyle() {
        layer?.backgroundColor = (isHovered ? theme.tabActiveBackground : theme.tabHoverBackground).cgColor
        let fg = isHovered ? theme.tabActiveForeground.nsColor : theme.foreground.withAlpha(0.76).nsColor
        iconView.contentTintColor = fg
        titleLabel.textColor = fg
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        isHovered = true
        applyStyle()
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        applyStyle()
    }

    override func mouseDown(with _: NSEvent) {
        onClick?()
    }
}

// MARK: - Compact Theme Swatch Selector Row (Info Tab)

@MainActor
private final class DetailsThemeRowView: NSView {
    var onOpenPicker: (() -> Void)?

    private let theme: MewtyTheme
    private let nameLabel = NSTextField(labelWithString: "")
    private let chevron = NSImageView()
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(theme: MewtyTheme) {
        self.theme = theme
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 6
        layer?.borderWidth = 1
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = "Open Appearance & Themes in Settings (⌘,)"

        let dotsStack = NSStackView()
        dotsStack.orientation = .horizontal
        dotsStack.spacing = 3
        dotsStack.translatesAutoresizingMaskIntoConstraints = false

        for color in theme.swatchColors.prefix(4) {
            let dot = NSView()
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 4
            dot.layer?.backgroundColor = color.cgColor
            dot.layer?.borderWidth = 0.5
            dot.layer?.borderColor = theme.panelBorder.cgColor
            dot.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                dot.widthAnchor.constraint(equalToConstant: 8),
                dot.heightAnchor.constraint(equalToConstant: 8),
            ])
            dotsStack.addArrangedSubview(dot)
        }

        nameLabel.stringValue = theme.name
        nameLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        nameLabel.translatesAutoresizingMaskIntoConstraints = false

        let cfg = NSImage.SymbolConfiguration(pointSize: 9.5, weight: .semibold)
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Switch Theme")?
            .withSymbolConfiguration(cfg)
        chevron.translatesAutoresizingMaskIntoConstraints = false

        addSubview(dotsStack)
        addSubview(nameLabel)
        addSubview(chevron)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            dotsStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            dotsStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            nameLabel.leadingAnchor.constraint(equalTo: dotsStack.trailingAnchor, constant: 7),
            nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: chevron.leadingAnchor, constant: -6),
            nameLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            chevron.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            chevron.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func applyStyle() {
        layer?.backgroundColor = (isHovered ? theme.tabActiveBackground : theme.tabHoverBackground).cgColor
        layer?.borderColor = theme.panelBorder.cgColor
        nameLabel.textColor = isHovered ? theme.tabActiveForeground.nsColor : theme.foreground.withAlpha(0.86).nsColor
        chevron.contentTintColor = theme.tertiary.nsColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with _: NSEvent) {
        isHovered = true
        applyStyle()
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        applyStyle()
    }

    override func mouseDown(with _: NSEvent) {
        onOpenPicker?()
    }
}

// MARK: - File Entry Row (Info Tab)

@MainActor
private final class DetailsFileRowView: NSView {
    private let fullPath: String
    private let theme: MewtyTheme
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    init(name: String, fullPath: String, isDirectory: Bool, theme: MewtyTheme) {
        self.fullPath = fullPath
        self.theme = theme
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 4
        translatesAutoresizingMaskIntoConstraints = false
        let settings = MewtySettings.shared.values
        let clickHint: String = switch settings.clickFileBehavior {
        case .copyPath: "Click to copy path"
        case .openInEditor: "Click to open in \(settings.externalEditor.displayTitle)"
        case .revealInFinder: "Click to reveal in Finder"
        }
        toolTip = "\(fullPath) — \(clickHint), double-click to reveal in Finder"

        let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .regular)
        iconView.image = NSImage(
            systemSymbolName: isDirectory ? "folder" : "doc.text",
            accessibilityDescription: name
        )?.withSymbolConfiguration(cfg)
        iconView.translatesAutoresizingMaskIntoConstraints = false

        nameLabel.stringValue = name
        nameLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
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
        applyStyle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func applyStyle() {
        layer?.backgroundColor = isHovered ? theme.tabHoverBackground.cgColor : NSColor.clear.cgColor
        iconView.contentTintColor = isHovered ? theme.foreground.withAlpha(0.76).nsColor : theme.tertiary.nsColor
        nameLabel.textColor = isHovered ? theme.foreground.withAlpha(0.92).nsColor : theme.foreground.withAlpha(0.74).nsColor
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
        applyStyle()
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        applyStyle()
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: fullPath)])
            return
        }
        let settings = MewtySettings.shared.values
        switch settings.clickFileBehavior {
        case .copyPath:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(fullPath, forType: .string)
        case .openInEditor:
            settings.externalEditor.open(path: fullPath)
        case .revealInFinder:
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: fullPath)])
        }
    }
}

// MARK: - Prompt History Row (Prompts / Outline Tab)

@MainActor
private final class PromptHistoryRowView: NSView {
    let entry: PromptHistoryEntry
    private let onJump: (String) -> Void
    private let onCopy: (String) -> Void
    private let theme: MewtyTheme

    private let indexLabel = NSTextField(labelWithString: "")
    private let timeLabel = NSTextField(labelWithString: "")
    private let promptLabel = NSTextField(wrappingLabelWithString: "")
    private var isSelectedRow = false
    private var isHovered = false
    private var trackingArea: NSTrackingArea?

    private static let timeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    init(
        entry: PromptHistoryEntry,
        index: Int,
        isSelected: Bool,
        theme: MewtyTheme,
        onJump: @escaping (String) -> Void,
        onCopy: @escaping (String) -> Void
    ) {
        self.entry = entry
        self.isSelectedRow = isSelected
        self.theme = theme
        self.onJump = onJump
        self.onCopy = onCopy
        super.init(frame: .zero)
        setup(index: index)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup(index: Int) {
        wantsLayer = true
        layer?.cornerRadius = min(theme.tabCornerRadius, 8)
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = entry.text

        indexLabel.stringValue = "#\(index)"
        indexLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        indexLabel.translatesAutoresizingMaskIntoConstraints = false

        timeLabel.stringValue = Self.timeFormatter.string(from: entry.timestamp)
        timeLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .regular)
        timeLabel.alignment = .right
        timeLabel.translatesAutoresizingMaskIntoConstraints = false

        promptLabel.stringValue = entry.preview
        promptLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        promptLabel.maximumNumberOfLines = 2
        promptLabel.lineBreakMode = .byTruncatingTail
        promptLabel.cell?.truncatesLastVisibleLine = true
        promptLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(indexLabel)
        addSubview(timeLabel)
        addSubview(promptLabel)

        NSLayoutConstraint.activate([
            indexLabel.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            indexLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),

            timeLabel.centerYAnchor.constraint(equalTo: indexLabel.centerYAnchor),
            timeLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),

            promptLabel.topAnchor.constraint(equalTo: indexLabel.bottomAnchor, constant: 3),
            promptLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            promptLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            promptLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
        ])

        applyStyle()
    }

    func setSelected(_ selected: Bool) {
        guard isSelectedRow != selected else { return }
        isSelectedRow = selected
        applyStyle()
    }

    private func applyStyle() {
        if isSelectedRow {
            layer?.backgroundColor = theme.tabActiveBackground.cgColor
            indexLabel.textColor = theme.accent.nsColor
            timeLabel.textColor = theme.tabActiveForeground.withAlpha(0.52).nsColor
            promptLabel.textColor = theme.tabActiveForeground.nsColor
        } else if isHovered {
            layer?.backgroundColor = theme.tabHoverBackground.cgColor
            indexLabel.textColor = theme.secondary.nsColor
            timeLabel.textColor = theme.tertiary.nsColor
            promptLabel.textColor = theme.foreground.withAlpha(0.92).nsColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            indexLabel.textColor = theme.tertiary.nsColor
            timeLabel.textColor = theme.tertiary.withAlpha(0.75).nsColor
            promptLabel.textColor = theme.foreground.withAlpha(0.78).nsColor
        }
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
        applyStyle()
    }

    override func mouseExited(with _: NSEvent) {
        isHovered = false
        applyStyle()
    }

    override func mouseDown(with _: NSEvent) {
        onJump(entry.id)
    }

    override func rightMouseDown(with event: NSEvent) {
        let menu = NSMenu()
        let jumpItem = NSMenuItem(title: "Jump to Prompt", action: #selector(handleJumpMenu), keyEquivalent: "")
        jumpItem.target = self
        menu.addItem(jumpItem)

        let copyItem = NSMenuItem(title: "Copy Prompt", action: #selector(handleCopyMenu), keyEquivalent: "")
        copyItem.target = self
        menu.addItem(copyItem)

        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    @objc private func handleJumpMenu() {
        onJump(entry.id)
    }

    @objc private func handleCopyMenu() {
        onCopy(entry.text)
    }
}

// MARK: - Right Details Panel (Otty-style 220pt Right Inspector)

/// Right-side Otty-style Details Panel (`220pt` wide, `⌘⇧R` or right-edge hover toggle).
///
/// Contains two focused tabs:
/// 1. **Info**: Working directory, Git branch, quick actions (Copy / Finder / New Tab),
///    active Agent/Session status, current Otty theme quick-picker row, on-demand
///    running processes, and directory contents.
/// 2. **Prompts**: Chronological historical user prompts sent in the active Agent/Tab
///    with instant filter and single-click scrollback quick jump.
@MainActor
public final class DetailsPanelView: NSView, NSTextFieldDelegate {
    public static let defaultWidth: CGFloat = 220

    public var onHidePanel: (() -> Void)?
    public var onNewTabInDirectory: ((String) -> Void)?
    public var onJumpToPrompt: ((UUID, String) -> Void)?
    public var onSelectTabChanged: ((DetailsPanelTab) -> Void)?
    public var onOpenThemePicker: (() -> Void)?

    public private(set) var selectedTab: DetailsPanelTab = .info

    private var theme: MewtyTheme
    private let backdropView = NSVisualEffectView()
    private let tintOverlay = NSView()
    private let dragHeader = DetailsDragHeaderView()
    private let infoTabButton: DetailsTabButton
    private let promptsTabButton: DetailsTabButton
    private let hideButton: OttyIconButton
    private let headerDivider = NSView()

    // Info tab container
    private let infoScrollView = NSScrollView()
    private let infoDocument = DetailsFlippedView()
    private let infoStack = NSStackView()

    // Prompts tab container
    private let promptsContainer = NSView()
    private let filterContainer = NSView()
    private let filterIcon = NSImageView()
    private let filterField = NSTextField()
    private let promptsScrollView = NSScrollView()
    private let promptsDocument = DetailsFlippedView()
    private let promptsStack = NSStackView()
    private let emptyPromptsLabel = NSTextField(wrappingLabelWithString: "No prompts yet.\nPrompts sent in this tab appear here for quick jump.")

    private var currentSnapshot: TabSnapshot?
    private var currentProcesses: [ProcessDescriptor] = []
    private var cachedFilesDirectory: String?
    private var cachedDirectoryEntries: [(name: String, path: String, isDir: Bool)] = []
    private var lastSelectedPromptID: String?
    private var lastRenderedPromptsSignature: String = ""
    private var lastRenderedInfoSignature: String = ""
    private var dragHeaderHeightConstraint: NSLayoutConstraint?
    private var tabStackCenterYConstraint: NSLayoutConstraint?
    private var hideButtonCenterYConstraint: NSLayoutConstraint?
    private var isPanelHovered = false
    private var trackingArea: NSTrackingArea?

    public init(theme: MewtyTheme) {
        self.theme = theme
        self.infoTabButton = DetailsTabButton(title: "Info", theme: theme)
        self.promptsTabButton = DetailsTabButton(title: "Prompts", theme: theme)
        self.hideButton = OttyIconButton(
            symbolName: "sidebar.right",
            accessibilityDescription: "Hide Details Panel",
            theme: theme
        )
        super.init(frame: .zero)
        setup()
        applyTheme(theme)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup() {
        wantsLayer = true

        backdropView.blendingMode = .behindWindow
        backdropView.state = .followsWindowActiveState
        backdropView.isHidden = true
        backdropView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(backdropView)

        tintOverlay.wantsLayer = true
        tintOverlay.translatesAutoresizingMaskIntoConstraints = false
        addSubview(tintOverlay)

        dragHeader.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dragHeader)

        infoTabButton.isSelected = true
        infoTabButton.onSelect = { [weak self] in
            self?.selectTab(.info)
        }
        promptsTabButton.onSelect = { [weak self] in
            self?.selectTab(.prompts)
        }

        let tabStack = NSStackView(views: [infoTabButton, promptsTabButton])
        tabStack.orientation = .horizontal
        tabStack.alignment = .centerY
        tabStack.spacing = 2
        tabStack.translatesAutoresizingMaskIntoConstraints = false
        dragHeader.addSubview(tabStack)

        hideButton.toolTip = "Hide Details Panel (⌘⇧R)"
        hideButton.alphaValue = 0
        hideButton.onClick = { [weak self] in
            self?.onHidePanel?()
        }
        dragHeader.addSubview(hideButton)

        headerDivider.wantsLayer = true
        headerDivider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(headerDivider)

        // --- Info Tab ---
        infoScrollView.drawsBackground = false
        infoScrollView.hasVerticalScroller = false
        infoScrollView.hasHorizontalScroller = false
        infoScrollView.borderType = .noBorder
        infoScrollView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(infoScrollView)

        infoDocument.translatesAutoresizingMaskIntoConstraints = false
        infoScrollView.documentView = infoDocument

        infoStack.orientation = .vertical
        infoStack.alignment = .leading
        infoStack.spacing = 14
        infoStack.translatesAutoresizingMaskIntoConstraints = false
        infoDocument.addSubview(infoStack)

        // --- Prompts Tab ---
        promptsContainer.isHidden = true
        promptsContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(promptsContainer)

        filterContainer.wantsLayer = true
        filterContainer.layer?.cornerRadius = 6
        filterContainer.translatesAutoresizingMaskIntoConstraints = false
        promptsContainer.addSubview(filterContainer)

        let searchCfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .medium)
        filterIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: "Filter")?
            .withSymbolConfiguration(searchCfg)
        filterIcon.translatesAutoresizingMaskIntoConstraints = false
        filterContainer.addSubview(filterIcon)

        filterField.isBordered = false
        filterField.drawsBackground = false
        filterField.focusRingType = .none
        filterField.font = NSFont.systemFont(ofSize: 11.5)
        filterField.delegate = self
        filterField.translatesAutoresizingMaskIntoConstraints = false
        filterContainer.addSubview(filterField)

        promptsScrollView.drawsBackground = false
        promptsScrollView.hasVerticalScroller = false
        promptsScrollView.hasHorizontalScroller = false
        promptsScrollView.borderType = .noBorder
        promptsScrollView.translatesAutoresizingMaskIntoConstraints = false
        promptsContainer.addSubview(promptsScrollView)

        promptsDocument.translatesAutoresizingMaskIntoConstraints = false
        promptsScrollView.documentView = promptsDocument

        promptsStack.orientation = .vertical
        promptsStack.alignment = .leading
        promptsStack.spacing = 3
        promptsStack.translatesAutoresizingMaskIntoConstraints = false
        promptsDocument.addSubview(promptsStack)

        emptyPromptsLabel.font = NSFont.systemFont(ofSize: 11.5)
        emptyPromptsLabel.alignment = .center
        emptyPromptsLabel.isHidden = true
        emptyPromptsLabel.translatesAutoresizingMaskIntoConstraints = false
        promptsContainer.addSubview(emptyPromptsLabel)

        let dragHeight = dragHeader.heightAnchor.constraint(equalToConstant: WindowChromeMetrics.defaultHeaderHeight)
        let tabsCenterY = tabStack.centerYAnchor.constraint(
            equalTo: dragHeader.topAnchor,
            constant: WindowChromeMetrics.defaultTrafficLightCenterY
        )
        let hideCenterY = hideButton.centerYAnchor.constraint(
            equalTo: dragHeader.topAnchor,
            constant: WindowChromeMetrics.defaultTrafficLightCenterY
        )
        dragHeaderHeightConstraint = dragHeight
        tabStackCenterYConstraint = tabsCenterY
        hideButtonCenterYConstraint = hideCenterY

        NSLayoutConstraint.activate([
            backdropView.topAnchor.constraint(equalTo: topAnchor),
            backdropView.leadingAnchor.constraint(equalTo: leadingAnchor),
            backdropView.trailingAnchor.constraint(equalTo: trailingAnchor),
            backdropView.bottomAnchor.constraint(equalTo: bottomAnchor),

            tintOverlay.topAnchor.constraint(equalTo: topAnchor),
            tintOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            tintOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            tintOverlay.bottomAnchor.constraint(equalTo: bottomAnchor),

            dragHeader.topAnchor.constraint(equalTo: topAnchor),
            dragHeader.leadingAnchor.constraint(equalTo: leadingAnchor),
            dragHeader.trailingAnchor.constraint(equalTo: trailingAnchor),
            dragHeight,

            tabStack.leadingAnchor.constraint(equalTo: dragHeader.leadingAnchor, constant: 8),
            tabsCenterY,

            hideButton.trailingAnchor.constraint(equalTo: dragHeader.trailingAnchor, constant: -8),
            hideCenterY,

            headerDivider.topAnchor.constraint(equalTo: dragHeader.bottomAnchor),
            headerDivider.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerDivider.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerDivider.heightAnchor.constraint(equalToConstant: 1),

            // Info layout
            infoScrollView.topAnchor.constraint(equalTo: headerDivider.bottomAnchor),
            infoScrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            infoScrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            infoScrollView.bottomAnchor.constraint(equalTo: bottomAnchor),

            infoDocument.topAnchor.constraint(equalTo: infoScrollView.contentView.topAnchor),
            infoDocument.leadingAnchor.constraint(equalTo: infoScrollView.contentView.leadingAnchor),
            infoDocument.trailingAnchor.constraint(equalTo: infoScrollView.contentView.trailingAnchor),

            infoStack.topAnchor.constraint(equalTo: infoDocument.topAnchor, constant: 12),
            infoStack.leadingAnchor.constraint(equalTo: infoDocument.leadingAnchor, constant: 12),
            infoStack.trailingAnchor.constraint(equalTo: infoDocument.trailingAnchor, constant: -12),
            infoStack.bottomAnchor.constraint(equalTo: infoDocument.bottomAnchor, constant: -14),

            // Prompts layout
            promptsContainer.topAnchor.constraint(equalTo: headerDivider.bottomAnchor),
            promptsContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            promptsContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            promptsContainer.bottomAnchor.constraint(equalTo: bottomAnchor),

            filterContainer.topAnchor.constraint(equalTo: promptsContainer.topAnchor, constant: 10),
            filterContainer.leadingAnchor.constraint(equalTo: promptsContainer.leadingAnchor, constant: 10),
            filterContainer.trailingAnchor.constraint(equalTo: promptsContainer.trailingAnchor, constant: -10),
            filterContainer.heightAnchor.constraint(equalToConstant: 26),

            filterIcon.leadingAnchor.constraint(equalTo: filterContainer.leadingAnchor, constant: 7),
            filterIcon.centerYAnchor.constraint(equalTo: filterContainer.centerYAnchor),

            filterField.leadingAnchor.constraint(equalTo: filterIcon.trailingAnchor, constant: 5),
            filterField.trailingAnchor.constraint(equalTo: filterContainer.trailingAnchor, constant: -7),
            filterField.centerYAnchor.constraint(equalTo: filterContainer.centerYAnchor),

            promptsScrollView.topAnchor.constraint(equalTo: filterContainer.bottomAnchor, constant: 8),
            promptsScrollView.leadingAnchor.constraint(equalTo: promptsContainer.leadingAnchor),
            promptsScrollView.trailingAnchor.constraint(equalTo: promptsContainer.trailingAnchor),
            promptsScrollView.bottomAnchor.constraint(equalTo: promptsContainer.bottomAnchor, constant: -8),

            promptsDocument.topAnchor.constraint(equalTo: promptsScrollView.contentView.topAnchor),
            promptsDocument.leadingAnchor.constraint(equalTo: promptsScrollView.contentView.leadingAnchor),
            promptsDocument.trailingAnchor.constraint(equalTo: promptsScrollView.contentView.trailingAnchor),

            promptsStack.topAnchor.constraint(equalTo: promptsDocument.topAnchor),
            promptsStack.leadingAnchor.constraint(equalTo: promptsDocument.leadingAnchor, constant: 8),
            promptsStack.trailingAnchor.constraint(equalTo: promptsDocument.trailingAnchor, constant: -8),
            promptsStack.bottomAnchor.constraint(equalTo: promptsDocument.bottomAnchor),

            emptyPromptsLabel.leadingAnchor.constraint(equalTo: promptsContainer.leadingAnchor, constant: 18),
            emptyPromptsLabel.trailingAnchor.constraint(equalTo: promptsContainer.trailingAnchor, constant: -18),
            emptyPromptsLabel.topAnchor.constraint(equalTo: filterContainer.bottomAnchor, constant: 28),
        ])
    }

    public func applyChromeLayout(_ layout: WindowChromeMetrics.Layout) {
        dragHeaderHeightConstraint?.constant = layout.headerHeight
        tabStackCenterYConstraint?.constant = layout.trafficLightCenterY
        hideButtonCenterYConstraint?.constant = layout.trafficLightCenterY
    }

    /// Exposes the top-right hide sidebar button for layout alignment verification.
    public var headerHideButtonForTesting: NSView { hideButton }

    public func applyTheme(_ theme: MewtyTheme, opacityPercent: Int = 100) {
        self.theme = theme

        let effectiveOpacity = Double(min(max(opacityPercent, 60), 100)) / 100.0
        let customOpacityActive = opacityPercent < 100 && !theme.windowMaterial.isTranslucent

        if let detailsMat = theme.detailsMaterial.sidebarVisualEffectMaterial,
           !theme.windowMaterial.isTranslucent,
           !customOpacityActive
        {
            backdropView.material = detailsMat
            backdropView.isHidden = false
            layer?.backgroundColor = NSColor.clear.cgColor
            tintOverlay.layer?.backgroundColor = theme.detailsBackground.cgColor
        } else {
            backdropView.isHidden = true
            layer?.backgroundColor = NSColor.clear.cgColor
            if customOpacityActive && theme.detailsBackground.alpha > 0.05 {
                let scaledAlpha = min(theme.detailsBackground.alpha, max(0.76, effectiveOpacity))
                tintOverlay.layer?.backgroundColor = theme.detailsBackground.withAlpha(scaledAlpha).cgColor
            } else {
                tintOverlay.layer?.backgroundColor = theme.detailsBackground.cgColor
            }
        }

        headerDivider.layer?.backgroundColor = (theme.detailsDividerColor ?? theme.panelBorder).cgColor
        filterContainer.layer?.backgroundColor = theme.tabHoverBackground.cgColor
        filterIcon.contentTintColor = theme.tertiary.nsColor
        filterField.textColor = theme.foreground.nsColor
        filterField.placeholderAttributedString = NSAttributedString(
            string: "Filter prompts…",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11.5),
                .foregroundColor: theme.tertiary.nsColor,
            ]
        )
        emptyPromptsLabel.textColor = theme.tertiary.nsColor

        infoTabButton.applyTheme(theme)
        promptsTabButton.applyTheme(theme)
        hideButton.applyTheme(theme)

        if let snapshot = currentSnapshot {
            rebuildInfoSection(snapshot: snapshot, force: true)
            rebuildPromptsSection(snapshot: snapshot, force: true)
        }
    }

    public func selectTab(_ tab: DetailsPanelTab) {
        guard selectedTab != tab else { return }
        selectedTab = tab
        infoTabButton.isSelected = (tab == .info)
        promptsTabButton.isSelected = (tab == .prompts)
        infoScrollView.isHidden = (tab != .info)
        promptsContainer.isHidden = (tab != .prompts)
        onSelectTabChanged?(tab)

        if let snapshot = currentSnapshot {
            if tab == .info {
                rebuildInfoSection(snapshot: snapshot, force: true)
            } else {
                rebuildPromptsSection(snapshot: snapshot, force: true)
            }
        }
    }

    public func update(snapshot: TabSnapshot?, processes: [ProcessDescriptor]) {
        currentSnapshot = snapshot
        currentProcesses = processes

        let count = snapshot?.promptHistory.count ?? 0
        promptsTabButton.setTitle(count > 0 ? "Prompts \(count)" : "Prompts")

        guard let snapshot else {
            clearStack(infoStack)
            clearStack(promptsStack)
            emptyPromptsLabel.isHidden = false
            return
        }

        if selectedTab == .info {
            rebuildInfoSection(snapshot: snapshot, force: false)
        } else {
            rebuildPromptsSection(snapshot: snapshot, force: false)
        }
    }

    // MARK: - Info Tab Rendering

    private func rebuildInfoSection(snapshot: TabSnapshot, force: Bool) {
        let settings = MewtySettings.shared.values
        let procSig = currentProcesses.map { "\($0.pid):\($0.processName ?? "")" }.joined(separator: ",")
        let subSig = snapshot.subagents.map {
            "\($0.id):\($0.status.rawValue):\($0.isFinished):\($0.isError):\($0.name):\($0.displayDetail ?? "")"
        }.joined(separator: ",")
        let signature = [
            theme.id,
            settings.externalEditor.rawValue,
            settings.clickFileBehavior.rawValue,
            snapshot.id.uuidString,
            snapshot.workingDirectory,
            snapshot.gitBranch ?? "",
            snapshot.agentKind.rawValue,
            snapshot.status.rawValue,
            snapshot.ttyName ?? "",
            snapshot.sessionID ?? "",
            subSig,
            procSig,
        ].joined(separator: "|")

        guard force || signature != lastRenderedInfoSignature else { return }
        lastRenderedInfoSignature = signature

        clearStack(infoStack)

        // 1. Working Directory + Git + Quick Open Actions
        let dirSection = makeSection(title: "WORKING DIRECTORY")
        let pathLabel = NSTextField(wrappingLabelWithString: Self.abbreviateHome(snapshot.workingDirectory))
        pathLabel.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        pathLabel.textColor = theme.foreground.withAlpha(0.88).nsColor
        pathLabel.isSelectable = true
        pathLabel.toolTip = snapshot.workingDirectory
        pathLabel.translatesAutoresizingMaskIntoConstraints = false
        dirSection.addArrangedSubview(pathLabel)
        pathLabel.widthAnchor.constraint(equalTo: dirSection.widthAnchor).isActive = true

        if let branch = snapshot.gitBranch, !branch.isEmpty {
            let branchRow = makeIconValueRow(
                symbol: "arrow.triangle.branch",
                text: branch,
                tint: theme.accent.nsColor
            )
            dirSection.addArrangedSubview(branchRow)
        }

        let actionsRow = NSStackView()
        actionsRow.orientation = .horizontal
        actionsRow.spacing = 6
        actionsRow.translatesAutoresizingMaskIntoConstraints = false

        let copyChip = DetailsActionChip(symbolName: "doc.on.doc", title: "Copy", theme: theme)
        copyChip.onClick = {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(snapshot.workingDirectory, forType: .string)
        }
        let editorApp = settings.externalEditor
        let openChip = DetailsActionChip(
            symbolName: editorApp == .finder ? "folder" : "arrow.up.forward.app",
            title: editorApp == .finder ? "Finder" : "Open",
            theme: theme
        )
        openChip.toolTip = "Open in \(editorApp.displayTitle)"
        openChip.onClick = {
            editorApp.open(path: snapshot.workingDirectory)
        }
        let newTabChip = DetailsActionChip(symbolName: "plus", title: "Tab", theme: theme)
        newTabChip.onClick = { [weak self] in
            self?.onNewTabInDirectory?(snapshot.workingDirectory)
        }
        actionsRow.addArrangedSubview(copyChip)
        actionsRow.addArrangedSubview(openChip)
        actionsRow.addArrangedSubview(newTabChip)
        dirSection.addArrangedSubview(actionsRow)

        infoStack.addArrangedSubview(dirSection)
        dirSection.widthAnchor.constraint(equalTo: infoStack.widthAnchor).isActive = true

        // 2. Session & Agent Context
        let sessionSection = makeSection(title: "SESSION")
        let statusText: String = switch snapshot.status {
        case .idle: "Idle"
        case .running: "Running"
        case .waitingInput: "Waiting for input"
        }
        sessionSection.addArrangedSubview(
            makeStatusRow(
                agentName: snapshot.agentKind.displayName,
                statusText: statusText,
                status: snapshot.status
            )
        )
        if let tty = snapshot.ttyName, !tty.isEmpty {
            sessionSection.addArrangedSubview(makeKeyValueRow(key: "TTY", value: tty))
        }
        if let sid = snapshot.sessionID, !sid.isEmpty {
            let shortID = sid.count > 14 ? String(sid.prefix(14)) + "…" : sid
            sessionSection.addArrangedSubview(makeKeyValueRow(key: "Session", value: shortID, fullValueTooltip: sid))
        }
        infoStack.addArrangedSubview(sessionSection)
        sessionSection.widthAnchor.constraint(equalTo: infoStack.widthAnchor).isActive = true

        // 2b. Subagents hierarchy summary (shown only when subagents exist)
        if !snapshot.subagents.isEmpty {
            let activeCount = snapshot.subagents.reduce(into: 0) { count, node in
                if node.isActive { count += 1 }
            }
            let title = activeCount > 0
                ? "SUBAGENTS (\(activeCount)/\(snapshot.subagents.count))"
                : "SUBAGENTS (\(snapshot.subagents.count))"
            let subSection = makeSection(title: title)
            subSection.spacing = 4
            for item in snapshot.subagents.flattenedTreeItems() {
                let row = makeSubagentInfoRow(item: item)
                subSection.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: subSection.widthAnchor).isActive = true
            }
            infoStack.addArrangedSubview(subSection)
            subSection.widthAnchor.constraint(equalTo: infoStack.widthAnchor).isActive = true
        }

        // 3. Appearance / Active Otty Theme quick switcher
        let themeSection = makeSection(title: "THEME")
        let themeRow = DetailsThemeRowView(theme: theme)
        themeRow.onOpenPicker = { [weak self] in
            self?.onOpenThemePicker?()
        }
        themeSection.addArrangedSubview(themeRow)
        themeRow.widthAnchor.constraint(equalTo: themeSection.widthAnchor).isActive = true
        infoStack.addArrangedSubview(themeSection)
        themeSection.widthAnchor.constraint(equalTo: infoStack.widthAnchor).isActive = true

        // 4. Running Processes (on-demand snapshot)
        if !currentProcesses.isEmpty {
            let procSection = makeSection(title: "PROCESSES")
            for proc in currentProcesses.prefix(6) {
                let label = proc.arguments.first.map { ($0 as NSString).lastPathComponent }
                    ?? proc.processName
                    ?? proc.executablePath.map { ($0 as NSString).lastPathComponent }
                    ?? "pid \(proc.pid)"
                procSection.addArrangedSubview(
                    makeKeyValueRow(key: "\(proc.pid)", value: label, fullValueTooltip: proc.arguments.joined(separator: " "))
                )
            }
            infoStack.addArrangedSubview(procSection)
            procSection.widthAnchor.constraint(equalTo: infoStack.widthAnchor).isActive = true
        }

        // 5. Directory Contents (lightweight cached single-level listing)
        let entries = directoryEntries(for: snapshot.workingDirectory)
        if !entries.isEmpty {
            let filesSection = makeSection(title: "FILES")
            filesSection.spacing = 1
            for item in entries.prefix(32) {
                let row = DetailsFileRowView(
                    name: item.name,
                    fullPath: item.path,
                    isDirectory: item.isDir,
                    theme: theme
                )
                filesSection.addArrangedSubview(row)
                row.widthAnchor.constraint(equalTo: filesSection.widthAnchor).isActive = true
            }
            if entries.count > 32 {
                let more = NSTextField(labelWithString: "… \(entries.count - 32) more")
                more.font = NSFont.systemFont(ofSize: 10.5)
                more.textColor = theme.tertiary.nsColor
                filesSection.addArrangedSubview(more)
            }
            infoStack.addArrangedSubview(filesSection)
            filesSection.widthAnchor.constraint(equalTo: infoStack.widthAnchor).isActive = true
        }
    }

    // MARK: - Prompts Tab Rendering (Click to Quick Jump)

    private func rebuildPromptsSection(snapshot: TabSnapshot, force: Bool) {
        let query = filterField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered: [(index: Int, entry: PromptHistoryEntry)] = snapshot.promptHistory.enumerated().compactMap { idx, entry in
            if query.isEmpty { return (idx + 1, entry) }
            if entry.text.lowercased().contains(query) || entry.preview.lowercased().contains(query) {
                return (idx + 1, entry)
            }
            return nil
        }

        let signature = "\(theme.id)|\(snapshot.id.uuidString)|\(query)|\(lastSelectedPromptID ?? "")|"
            + filtered.map { "\($0.index):\($0.entry.id):\($0.entry.preview.count)" }.joined(separator: ",")
        guard force || signature != lastRenderedPromptsSignature else { return }
        lastRenderedPromptsSignature = signature

        clearStack(promptsStack)
        emptyPromptsLabel.isHidden = !filtered.isEmpty

        if snapshot.promptHistory.isEmpty {
            emptyPromptsLabel.stringValue = "No prompts yet.\nPrompts sent in this tab appear here for quick jump."
        } else if filtered.isEmpty {
            emptyPromptsLabel.stringValue = "No matching prompts."
        }

        for item in filtered {
            let row = PromptHistoryRowView(
                entry: item.entry,
                index: item.index,
                isSelected: item.entry.id == lastSelectedPromptID,
                theme: theme,
                onJump: { [weak self] promptID in
                    guard let self, let tabID = self.currentSnapshot?.id else { return }
                    self.lastSelectedPromptID = promptID
                    for arranged in self.promptsStack.arrangedSubviews {
                        if let promptRow = arranged as? PromptHistoryRowView {
                            promptRow.setSelected(promptRow.entry.id == promptID)
                        }
                    }
                    self.onJumpToPrompt?(tabID, promptID)
                },
                onCopy: { text in
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
            )
            promptsStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: promptsStack.widthAnchor).isActive = true
        }
    }

    public func controlTextDidChange(_: Notification) {
        guard let snapshot = currentSnapshot, selectedTab == .prompts else { return }
        rebuildPromptsSection(snapshot: snapshot, force: true)
    }

    // MARK: - Section & Row Helpers

    private func makeSection(title: String) -> NSStackView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        let header = NSTextField(labelWithString: title)
        header.font = NSFont.systemFont(ofSize: 9.5, weight: .semibold)
        header.textColor = theme.tertiary.nsColor
        header.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(header)
        return stack
    }

    private func makeIconValueRow(symbol: String, text: String, tint: NSColor) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 5
        row.translatesAutoresizingMaskIntoConstraints = false

        let cfg = NSImage.SymbolConfiguration(pointSize: 10.5, weight: .medium)
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: text)?
            .withSymbolConfiguration(cfg)
        icon.contentTintColor = tint
        icon.translatesAutoresizingMaskIntoConstraints = false

        let label = NSTextField(labelWithString: text)
        label.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        label.textColor = theme.foreground.withAlpha(0.84).nsColor
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false

        row.addArrangedSubview(icon)
        row.addArrangedSubview(label)
        return row
    }

    private func makeStatusRow(agentName: String, statusText: String, status: AgentStatus) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.translatesAutoresizingMaskIntoConstraints = false

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 3
        dot.layer?.backgroundColor = theme.statusColor(for: status).cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 6),
            dot.heightAnchor.constraint(equalToConstant: 6),
        ])

        let label = NSTextField(labelWithString: "\(agentName) · \(statusText)")
        label.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        label.textColor = theme.foreground.withAlpha(0.88).nsColor
        label.translatesAutoresizingMaskIntoConstraints = false

        row.addArrangedSubview(dot)
        row.addArrangedSubview(label)
        return row
    }

    private func makeSubagentInfoRow(item: SubagentTreeItem) -> NSView {
        let node = item.node
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false

        let dot = NSView()
        dot.wantsLayer = true
        dot.layer?.cornerRadius = 2.5
        let dotColor: NSColor
        if node.isError {
            dotColor = theme.danger.withAlpha(0.92).nsColor
        } else if node.isFinished {
            dotColor = theme.tertiary.withAlpha(theme.isDark ? 0.42 : 0.50).nsColor
        } else {
            dotColor = theme.statusColor(for: node.status)
        }
        dot.layer?.backgroundColor = dotColor.cgColor
        dot.translatesAutoresizingMaskIntoConstraints = false

        let nameLabel = NSTextField(labelWithString: node.name)
        nameLabel.font = NSFont.systemFont(ofSize: 11.2, weight: node.isActive ? .medium : .regular)
        nameLabel.textColor = node.isActive
            ? theme.foreground.withAlpha(0.88).nsColor
            : theme.secondary.nsColor
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(dot)
        container.addSubview(nameLabel)

        let indent = CGFloat(min(max(item.depth, 0), 3)) * 10.0
        var constraints: [NSLayoutConstraint] = [
            dot.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: indent),
            dot.topAnchor.constraint(equalTo: container.topAnchor, constant: 5),
            dot.widthAnchor.constraint(equalToConstant: 5),
            dot.heightAnchor.constraint(equalToConstant: 5),

            nameLabel.leadingAnchor.constraint(equalTo: dot.trailingAnchor, constant: 6),
            nameLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            nameLabel.topAnchor.constraint(equalTo: container.topAnchor),
        ]

        if let detail = node.displayDetail, !detail.isEmpty, detail != node.name {
            let detailLabel = NSTextField(labelWithString: detail)
            detailLabel.font = NSFont.systemFont(ofSize: 10.2, weight: .regular)
            detailLabel.textColor = theme.tertiary.nsColor
            detailLabel.lineBreakMode = .byTruncatingTail
            detailLabel.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(detailLabel)
            constraints.append(contentsOf: [
                detailLabel.leadingAnchor.constraint(equalTo: nameLabel.leadingAnchor),
                detailLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                detailLabel.topAnchor.constraint(equalTo: nameLabel.bottomAnchor, constant: 1),
                detailLabel.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
        } else {
            constraints.append(nameLabel.bottomAnchor.constraint(equalTo: container.bottomAnchor))
        }

        NSLayoutConstraint.activate(constraints)
        container.toolTip = [node.name, node.task, node.activity, node.transcriptPath]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        return container
    }

    private func makeKeyValueRow(key: String, value: String, fullValueTooltip: String? = nil) -> NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 6
        row.toolTip = fullValueTooltip ?? value
        row.translatesAutoresizingMaskIntoConstraints = false

        let keyField = NSTextField(labelWithString: key)
        keyField.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        keyField.textColor = theme.secondary.nsColor
        keyField.setContentHuggingPriority(.required, for: .horizontal)
        keyField.setContentCompressionResistancePriority(.required, for: .horizontal)

        let valField = NSTextField(labelWithString: value)
        valField.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        valField.textColor = theme.foreground.withAlpha(0.84).nsColor
        valField.lineBreakMode = .byTruncatingTail
        valField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        row.addArrangedSubview(keyField)
        row.addArrangedSubview(valField)
        return row
    }

    private func directoryEntries(for path: String) -> [(name: String, path: String, isDir: Bool)] {
        if cachedFilesDirectory == path {
            return cachedDirectoryEntries
        }
        cachedFilesDirectory = path
        let url = URL(fileURLWithPath: path, isDirectory: true)
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            cachedDirectoryEntries = []
            return []
        }

        let mapped: [(name: String, path: String, isDir: Bool)] = urls.map { itemURL in
            let isDir = (try? itemURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            return (itemURL.lastPathComponent, itemURL.path, isDir)
        }
        .sorted { lhs, rhs in
            if lhs.isDir != rhs.isDir { return lhs.isDir }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        cachedDirectoryEntries = mapped
        return mapped
    }

    private func clearStack(_ stack: NSStackView) {
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
    }

    private static func abbreviateHome(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    // MARK: - Hover Reveal for Hide Details Panel Button

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    public func syncHoverStateFromCursor() {
        guard let window else { return }
        let local = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let inside = bounds.contains(local)
        isPanelHovered = inside
        hideButton.alphaValue = inside ? 1.0 : 0.0
    }

    public override func mouseEntered(with _: NSEvent) {
        isPanelHovered = true
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            hideButton.animator().alphaValue = 1.0
        }
    }

    public override func mouseExited(with _: NSEvent) {
        isPanelHovered = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.14
            hideButton.animator().alphaValue = 0.0
        }
    }
}
