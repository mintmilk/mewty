import AppKit
import Foundation
import QuartzCore

// MARK: - Minimal Segmented Tab Pill Button

@MainActor
private final class DetailsTabButton: HoverTrackingView {
    var isSelected: Bool = false {
        didSet {
            guard isSelected != oldValue else { return }
            performAppearanceUpdate()
        }
    }

    private var theme: MewtyTheme
    private let label = NSTextField(labelWithString: "")

    init(title: String, theme: MewtyTheme) {
        self.theme = theme
        super.init(frame: .zero)

        tracksOutsideKeyWindow = true
        isInteractive = true
        layer?.cornerRadius = UIRadius.xs
        translatesAutoresizingMaskIntoConstraints = false

        label.stringValue = title
        label.font = UITypography.caption(weight: .medium)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        setAccessibilityLabel(title)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])

        performAppearanceUpdate()
    }

    func applyTheme(_ theme: MewtyTheme) {
        self.theme = theme
        performAppearanceUpdate()
    }

    func setTitle(_ title: String) {
        if label.stringValue != title {
            label.stringValue = title
            setAccessibilityLabel(title)
        }
    }

    override func updateAppearance() {
        if isSelected || isPressed {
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
}

// MARK: - Right Details Panel (Slim Inspector Container)

/// Right-side Details Panel (`220pt` wide, `⌘⇧R` or right-edge hover toggle).
///
/// Hosts two focused sub-views:
/// 1. **Info** (`DetailsInfoTabView`): Working directory, Git branch, quick actions,
///    active Agent/Session status, clickable subagents, processes, and async files.
/// 2. **Prompts** (`DetailsPromptsTabView`): Chronological user prompts with live search
///    filtering, clear button, and single-click scrollback quick jump.
@MainActor
public final class DetailsPanelView: NSView {
    public static let defaultWidth: CGFloat = 220

    public var onHidePanel: (() -> Void)?
    public var onNewTabInDirectory: ((String) -> Void)? {
        didSet { infoTabView.onNewTabInDirectory = onNewTabInDirectory }
    }

    public var onJumpToPrompt: ((UUID, String) -> Void)? {
        didSet { promptsTabView.onJumpToPrompt = onJumpToPrompt }
    }

    public var onSelectSubagent: ((UUID, String) -> Void)? {
        didSet { infoTabView.onSelectSubagent = onSelectSubagent }
    }

    public var onSelectTabChanged: ((DetailsPanelTab) -> Void)?

    public private(set) var selectedTab: DetailsPanelTab = .info

    public var isFilterFieldFocused: Bool {
        selectedTab == .prompts && promptsTabView.isFilterFieldFocused
    }

    /// Exposes the top-right hide sidebar button for layout alignment verification.
    public var headerHideButtonForTesting: NSView { hideButton }

    private var theme: MewtyTheme
    private let settings: MewtySettings

    private let backdropView = TranslucentPanelBackdropView()
    private let dragHeader = WindowDragHeaderView()
    private let infoTabButton: DetailsTabButton
    private let promptsTabButton: DetailsTabButton
    private let hideButton: IconButton
    private let infoTabView: DetailsInfoTabView
    private let promptsTabView: DetailsPromptsTabView

    private var currentSnapshot: TabSnapshot?
    private var currentProcesses: [ProcessDescriptor] = []
    private var isPanelVisible: Bool = true
    private var needsRefreshWhenVisible: Bool = false
    private var contentFlushGeneration: UInt64 = 0

    private var dragHeaderHeightConstraint: NSLayoutConstraint?
    private var tabStackCenterYConstraint: NSLayoutConstraint?
    private var hideButtonCenterYConstraint: NSLayoutConstraint?
    private var isPanelHovered = false
    private var trackingArea: NSTrackingArea?

    public init(
        theme: MewtyTheme = ThemeManager.shared.activeTheme,
        settings: MewtySettings = .shared
    ) {
        self.theme = theme
        self.settings = settings
        self.infoTabButton = DetailsTabButton(title: "Info", theme: theme)
        self.promptsTabButton = DetailsTabButton(title: "Prompts", theme: theme)
        self.hideButton = IconButton(
            symbolName: "sidebar.right",
            accessibilityDescription: "Hide Details Panel",
            theme: theme
        )
        self.infoTabView = DetailsInfoTabView(theme: theme, settings: settings)
        self.promptsTabView = DetailsPromptsTabView(theme: theme)

        super.init(frame: .zero)
        setup()
        applyTheme(theme, opacityPercent: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var isHidden: Bool {
        didSet {
            guard isHidden != oldValue else { return }
            handleVisibilityChange(visible: !isHidden)
        }
    }

    private func setup() {
        wantsLayer = true

        addSubview(backdropView)

        dragHeader.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dragHeader)

        infoTabButton.isSelected = true
        infoTabButton.onAction = { [weak self] in
            self?.selectTab(.info)
        }
        promptsTabButton.onAction = { [weak self] in
            self?.selectTab(.prompts)
        }

        let tabStack = NSStackView(views: [infoTabButton, promptsTabButton])
        tabStack.orientation = .horizontal
        tabStack.alignment = .centerY
        tabStack.spacing = UISpacing.xxs
        tabStack.translatesAutoresizingMaskIntoConstraints = false
        dragHeader.addSubview(tabStack)

        hideButton.toolTip = "Hide Details Panel (⌘⇧R)"
        hideButton.alphaValue = 0
        hideButton.onClick = { [weak self] in
            self?.onHidePanel?()
        }
        dragHeader.addSubview(hideButton)

        promptsTabView.isHidden = true
        addSubview(infoTabView)
        addSubview(promptsTabView)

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

            dragHeader.topAnchor.constraint(equalTo: topAnchor),
            dragHeader.leadingAnchor.constraint(equalTo: leadingAnchor),
            dragHeader.trailingAnchor.constraint(equalTo: trailingAnchor),
            dragHeight,

            tabStack.leadingAnchor.constraint(equalTo: dragHeader.leadingAnchor, constant: 8),
            tabsCenterY,

            hideButton.trailingAnchor.constraint(equalTo: dragHeader.trailingAnchor, constant: -8),
            hideCenterY,

            infoTabView.topAnchor.constraint(equalTo: dragHeader.bottomAnchor),
            infoTabView.leadingAnchor.constraint(equalTo: leadingAnchor),
            infoTabView.trailingAnchor.constraint(equalTo: trailingAnchor),
            infoTabView.bottomAnchor.constraint(equalTo: bottomAnchor),

            promptsTabView.topAnchor.constraint(equalTo: dragHeader.bottomAnchor),
            promptsTabView.leadingAnchor.constraint(equalTo: leadingAnchor),
            promptsTabView.trailingAnchor.constraint(equalTo: trailingAnchor),
            promptsTabView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    // MARK: - Public API

    public func applyChromeLayout(_ layout: WindowChromeMetrics.Layout) {
        dragHeaderHeightConstraint?.constant = layout.headerHeight
        tabStackCenterYConstraint?.constant = layout.trafficLightCenterY
        hideButtonCenterYConstraint?.constant = layout.trafficLightCenterY
    }

    public func applyTheme(_ theme: MewtyTheme, opacityPercent: Int? = nil) {
        self.theme = theme
        let effectiveOpacity = opacityPercent ?? settings.values.clampedBackgroundOpacityPercent
        backdropView.apply(theme: theme, role: .details, opacityPercent: effectiveOpacity)

        infoTabButton.applyTheme(theme)
        promptsTabButton.applyTheme(theme)
        hideButton.applyTheme(theme)
        infoTabView.applyTheme(theme)
        promptsTabView.applyTheme(theme)
    }

    public func setPanelVisible(_ visible: Bool) {
        if isHidden == visible {
            super.isHidden = !visible
        }
        handleVisibilityChange(visible: visible)
    }

    public func selectTab(_ tab: DetailsPanelTab) {
        guard selectedTab != tab else { return }
        selectedTab = tab
        infoTabButton.isSelected = (tab == .info)
        promptsTabButton.isSelected = (tab == .prompts)
        infoTabView.isHidden = (tab != .info)
        promptsTabView.isHidden = (tab != .prompts)
        if tab != .info {
            infoTabView.cancelPendingWork()
        }

        let flushBeforeCallback = contentFlushGeneration
        onSelectTabChanged?(tab)

        guard isPanelVisible && !isHidden else {
            needsRefreshWhenVisible = true
            return
        }
        // Avoid double-flushing when `onSelectTabChanged` already called `update(snapshot:processTree:)`.
        if contentFlushGeneration == flushBeforeCallback {
            flushContentUpdate()
        }
    }

    public func update(snapshot: TabSnapshot?, processTree: [ProcessDescriptor] = []) {
        currentSnapshot = snapshot
        currentProcesses = processTree

        guard isPanelVisible && !isHidden else {
            needsRefreshWhenVisible = true
            return
        }

        needsRefreshWhenVisible = false
        flushContentUpdate()
    }

    // MARK: - Visibility & Content Flush

    private func handleVisibilityChange(visible: Bool) {
        let wasVisible = isPanelVisible
        isPanelVisible = visible
        if !visible {
            infoTabView.cancelPendingWork()
            return
        }
        if !wasVisible || needsRefreshWhenVisible {
            needsRefreshWhenVisible = false
            flushContentUpdate()
            syncHoverStateFromCursor()
        }
    }

    private func flushContentUpdate() {
        contentFlushGeneration &+= 1
        let count = currentSnapshot?.promptHistory.count ?? 0
        promptsTabButton.setTitle(count > 0 ? "Prompts \(count)" : "Prompts")

        if selectedTab == .info {
            infoTabView.update(snapshot: currentSnapshot, processes: currentProcesses)
        } else {
            promptsTabView.update(snapshot: currentSnapshot)
        }
    }

    // MARK: - Hover Reveal for Hide Details Panel Button

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }

        let inside = isCursorCurrentlyInside()
        if isPanelHovered != inside {
            isPanelHovered = inside
            hideButton.alphaValue = inside ? 1.0 : 0.0
        }

        var options: NSTrackingArea.Options = [
            .mouseEnteredAndExited,
            .activeAlways,
            .inVisibleRect,
        ]
        if inside {
            options.insert(.assumeInside)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: options,
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    private func isCursorCurrentlyInside() -> Bool {
        guard let window, !isHiddenOrHasHiddenAncestor, bounds.width > 0, bounds.height > 0 else {
            return false
        }
        let local = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return bounds.contains(local)
    }

    public func syncHoverStateFromCursor() {
        let inside = isCursorCurrentlyInside()
        isPanelHovered = inside
        hideButton.alphaValue = inside ? 1.0 : 0.0
    }

    public override func mouseEntered(with _: NSEvent) {
        isPanelHovered = true
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = MotionTokens.hoverRevealDuration
            hideButton.animator().alphaValue = 1.0
        }
    }

    public override func mouseExited(with _: NSEvent) {
        isPanelHovered = false
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = MotionTokens.hoverRevealDuration
            hideButton.animator().alphaValue = 0.0
        }
    }
}
