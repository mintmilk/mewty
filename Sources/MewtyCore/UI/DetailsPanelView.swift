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
/// 1. **Info** (`DetailsInfoTabView`): Live working directory (+ optional Git branch),
///    clickable subagents, and on-demand collapsible Session & Processes technical details.
/// 2. **Prompts** (`DetailsPromptsTabView`): Chronological user prompts with live search
///    filtering, clear button, and single-click scrollback quick jump.
@MainActor
public final class DetailsPanelView: NSView {
    public static let defaultWidth: CGFloat = 220

    public var onHidePanel: (() -> Void)?
    public var onRequestFocusTerminal: (() -> Void)? {
        didSet { promptsTabView.onRequestFocusTerminal = onRequestFocusTerminal }
    }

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
    public var onTechnicalDetailsExpansionChanged: ((Bool) -> Void)? {
        didSet { infoTabView.onTechnicalDetailsExpansionChanged = onTechnicalDetailsExpansionChanged }
    }

    public private(set) var selectedTab: DetailsPanelTab = .info
    public let infoTabView: DetailsInfoTabView
    public let promptsTabView: DetailsPromptsTabView

    public var isFilterFieldFocused: Bool {
        !isHidden && selectedTab == .prompts && promptsTabView.isFilterFieldFocused
    }

    public var isTechnicalDetailsExpanded: Bool {
        infoTabView.isTechnicalDetailsExpanded
    }

    private var theme: MewtyTheme
    private var appliedTheme: MewtyTheme?
    private var accessibilityOptions: AccessibilityDisplayOptions = .current
    private var appliedAccessibility: AccessibilityDisplayOptions?
    private var displayPreferences: ChromeDisplayPreferences

    let materialBackdrop = ChromeMaterialBackdropView(region: .details)
    private let dragHeader = WindowDragHeaderView()
    private let infoTabButton: DetailsTabButton
    private let promptsTabButton: DetailsTabButton
    let hideButton: IconButton

    private var currentSnapshot: TabSnapshot?
    private var currentProcesses: [ProcessDescriptor] = []
    private var isPanelVisible: Bool = true
    private var needsRefreshWhenVisible: Bool = false
    private var needsThemeSyncWhenVisible: Bool = false
    private(set) var contentFlushGeneration: UInt64 = 0
    var updateCallCount: UInt64 { contentFlushGeneration }

    private var dragHeaderHeightConstraint: NSLayoutConstraint?
    private var tabStackCenterYConstraint: NSLayoutConstraint?
    private var hideButtonCenterYConstraint: NSLayoutConstraint?
    private let hover = HoverReveal()

    public init(
        theme: MewtyTheme = ThemeManager.shared.activeTheme,
        settings: MewtySettings = .shared,
        displayPreferences: ChromeDisplayPreferences? = nil
    ) {
        let resolvedPrefs = displayPreferences ?? ChromeDisplayPreferences(from: settings.values)
        self.theme = theme
        self.displayPreferences = resolvedPrefs
        self.infoTabButton = DetailsTabButton(title: "Info", theme: theme)
        self.promptsTabButton = DetailsTabButton(title: "Prompts", theme: theme)
        self.hideButton = IconButton(
            symbolName: "sidebar.right",
            accessibilityDescription: "Hide Details Panel",
            theme: theme
        )
        self.infoTabView = DetailsInfoTabView(theme: theme, settings: settings, displayPreferences: resolvedPrefs)
        self.promptsTabView = DetailsPromptsTabView(theme: theme)

        super.init(frame: .zero)
        setup()
        applyThemeNow(theme)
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

    private var isEffectivelyVisible: Bool {
        guard isPanelVisible && !isHidden else { return false }
        if let window {
            return !window.isMiniaturized
        }
        return true
    }

    private func setup() {
        wantsLayer = true
        hover.onChange = { [weak self] animated in
            guard let self else { return }
            self.hideButton.setRevealed(self.hover.isHovered, animated: animated)
        }

        addSubview(materialBackdrop)
        NSLayoutConstraint.activate([
            materialBackdrop.topAnchor.constraint(equalTo: topAnchor),
            materialBackdrop.leadingAnchor.constraint(equalTo: leadingAnchor),
            materialBackdrop.trailingAnchor.constraint(equalTo: trailingAnchor),
            materialBackdrop.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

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

        hideButton.toolTip = "Hide Details Panel (\(Shortcut.toggleDetailsPanel))"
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

    public func applyDisplayPreferences(_ preferences: ChromeDisplayPreferences) {
        guard displayPreferences != preferences else { return }
        displayPreferences = preferences
        infoTabView.applyDisplayPreferences(preferences)
        if !isEffectivelyVisible {
            needsRefreshWhenVisible = true
        }
    }

    public func applyTheme(
        _ theme: MewtyTheme,
        accessibility: AccessibilityDisplayOptions = .current
    ) {
        self.theme = theme
        self.accessibilityOptions = accessibility
        guard isEffectivelyVisible else {
            needsThemeSyncWhenVisible = true
            return
        }
        applyThemeNow(theme)
    }

    /// Flushes any deferred theme or content updates when the host window is restored from Dock
    /// or becomes visible again.
    public func syncPendingUpdatesIfVisible() {
        guard isEffectivelyVisible else { return }
        if needsThemeSyncWhenVisible || appliedTheme != theme || appliedAccessibility != accessibilityOptions {
            applyThemeNow(theme)
        }
        if needsRefreshWhenVisible {
            needsRefreshWhenVisible = false
            flushContentUpdate()
        }
    }

    public func setPanelVisible(_ visible: Bool) {
        if isHidden == visible {
            super.isHidden = !visible
        }
        handleVisibilityChange(visible: visible)
    }

    public func selectTab(_ tab: DetailsPanelTab) {
        guard selectedTab != tab else { return }
        let leavingPromptsWithFocus = (selectedTab == .prompts && promptsTabView.isFilterFieldFocused)
        selectedTab = tab
        infoTabButton.isSelected = (tab == .info)
        promptsTabButton.isSelected = (tab == .prompts)
        infoTabView.isHidden = (tab != .info)
        promptsTabView.isHidden = (tab != .prompts)
        if leavingPromptsWithFocus {
            if let onRequestFocusTerminal {
                onRequestFocusTerminal()
            } else {
                window?.makeFirstResponder(nil)
            }
        }

        let flushBeforeCallback = contentFlushGeneration
        onSelectTabChanged?(tab)

        guard isEffectivelyVisible else {
            needsRefreshWhenVisible = true
            return
        }
        if needsThemeSyncWhenVisible || appliedTheme != theme {
            applyThemeNow(theme)
        }
        if contentFlushGeneration == flushBeforeCallback {
            flushContentUpdate()
        }
    }

    public func update(snapshot: TabSnapshot?, processTree: [ProcessDescriptor] = []) {
        currentSnapshot = snapshot
        currentProcesses = processTree

        guard isEffectivelyVisible else {
            needsRefreshWhenVisible = true
            return
        }

        if needsThemeSyncWhenVisible || appliedTheme != theme {
            applyThemeNow(theme)
        }
        needsRefreshWhenVisible = false
        flushContentUpdate()
    }

    // MARK: - Visibility & Content Flush

    private func applyThemeNow(_ theme: MewtyTheme) {
        appliedTheme = theme
        appliedAccessibility = accessibilityOptions
        needsThemeSyncWhenVisible = false
        materialBackdrop.apply(theme: theme, accessibility: accessibilityOptions)
        CATransaction.withoutActions {
            layer?.backgroundColor = NSColor.clear.cgColor
        }

        infoTabButton.applyTheme(theme)
        promptsTabButton.applyTheme(theme)
        hideButton.applyTheme(theme)
        infoTabView.applyTheme(theme)
        promptsTabView.applyTheme(theme)
    }

    private func handleVisibilityChange(visible: Bool) {
        let wasVisible = isPanelVisible
        isPanelVisible = visible
        if !visible {
            if promptsTabView.isFilterFieldFocused {
                onRequestFocusTerminal?()
            }
            hover.reset()
            return
        }
        guard isEffectivelyVisible else {
            needsRefreshWhenVisible = true
            return
        }
        if needsThemeSyncWhenVisible || appliedTheme != theme {
            applyThemeNow(theme)
        }
        if !wasVisible || needsRefreshWhenVisible {
            needsRefreshWhenVisible = false
            flushContentUpdate()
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

    public override func viewDidHide() {
        super.viewDidHide()
        hover.reset()
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        syncPendingUpdatesIfVisible()
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            hover.removeTrackingArea(from: self)
            hover.reset()
        }
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        hover.updateTrackingArea(of: self)
    }

    public func syncHoverStateFromCursor() {
        hover.syncWithPointer(over: self)
        hideButton.refreshHoverStateFromCursor(rebuildTrackingArea: true)
    }
}
