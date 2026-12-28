import AppKit
import Foundation
import QuartzCore

// MARK: - CoreAnimation & StackView Helpers

public extension CATransaction {
    /// Executes `body` with CoreAnimation implicit actions disabled so layer updates
    /// stay frame-synchronized with instant `NSTextField` and `NSImageView` changes.
    static func withoutActions(_ body: () -> Void) {
        begin()
        setDisableActions(true)
        defer { commit() }
        body()
    }
}

@MainActor
public extension NSStackView {
    /// Removes all arranged subviews from both the stack and their superview in one pass.
    func removeAllArrangedSubviews() {
        for subview in arrangedSubviews {
            removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
    }
}

@MainActor
public extension NSWindow {
    /// Commits any active `NSTextField` field editor (`NSTextView`) before an interactive
    /// control action or window close runs so pending text edits are never lost.
    func commitActiveTextEditor() {
        if firstResponder is NSTextView {
            makeFirstResponder(nil)
        }
    }
}

// MARK: - Hover & Click Tracking Base View

/// Base class encapsulating `NSTrackingArea` lifecycle, hover/press states, standard macOS
/// `mouseUp`-inside-bounds click semantics with drag-off cancellation, implicit-action-free
/// layer updates, and VoiceOver button accessibility.
@MainActor
open class HoverTrackingView: NSView {
    /// Invoked on `mouseUp` inside bounds (or VoiceOver press) when `isInteractive` is `true`.
    public var onAction: (() -> Void)?

    /// When `true`, hover tracking uses `.activeAlways` (e.g. window chrome buttons);
    /// otherwise uses `.activeInKeyWindow`.
    public var tracksOutsideKeyWindow: Bool = false {
        didSet {
            guard tracksOutsideKeyWindow != oldValue else { return }
            updateTrackingAreas()
        }
    }

    /// When `false`, this view tracks hover only and forwards mouse press/accessibility
    /// to child controls (ideal for hover-highlighted container rows).
    public var isInteractive: Bool = true

    public private(set) var isHovered: Bool = false
    public private(set) var isPressed: Bool = false

    private var trackingArea: NSTrackingArea?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Override in subclasses to apply layer & subview styling for the current
    /// `isHovered` / `isPressed` state. Always called inside `CATransaction.withoutActions`.
    open func updateAppearance() {}

    /// Runs `updateAppearance()` inside `CATransaction.withoutActions`.
    public func performAppearanceUpdate() {
        CATransaction.withoutActions {
            updateAppearance()
        }
    }

    /// Overridable action hook triggered on confirmed click or VoiceOver press.
    open func performAction() {
        onAction?()
    }

    /// Allows subclasses (e.g. pop-up controls) to synchronize pressed visual state cleanly.
    public func setPressedState(_ pressed: Bool) {
        guard isPressed != pressed else { return }
        isPressed = pressed
        performAppearanceUpdate()
    }

    /// Synchronizes `isHovered` with the current cursor location in the owning window.
    public func syncHoverStateFromCursor() {
        let inside = isCursorCurrentlyInside()
        guard isHovered != inside else { return }
        isHovered = inside
        if !inside {
            isPressed = false
        }
        performAppearanceUpdate()
    }

    private func isCursorCurrentlyInside() -> Bool {
        guard let window, !isHiddenOrHasHiddenAncestor, bounds.width > 0, bounds.height > 0 else {
            return false
        }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        return bounds.contains(point)
    }

    open override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea {
            removeTrackingArea(trackingArea)
        }

        let currentlyInside = isCursorCurrentlyInside()
        if isHovered != currentlyInside {
            isHovered = currentlyInside
            if !currentlyInside {
                isPressed = false
            }
            performAppearanceUpdate()
        }

        var options: NSTrackingArea.Options = [
            .mouseEnteredAndExited,
            .inVisibleRect,
            tracksOutsideKeyWindow ? .activeAlways : .activeInKeyWindow,
        ]
        if currentlyInside {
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

    open override func mouseEntered(with _: NSEvent) {
        guard !isHovered else { return }
        isHovered = true
        performAppearanceUpdate()
    }

    open override func mouseExited(with _: NSEvent) {
        guard isHovered || isPressed else { return }
        isHovered = false
        isPressed = false
        performAppearanceUpdate()
    }

    open override func mouseDown(with event: NSEvent) {
        guard isInteractive else {
            super.mouseDown(with: event)
            return
        }
        window?.commitActiveTextEditor()
        isPressed = true
        performAppearanceUpdate()
    }

    open override func mouseDragged(with event: NSEvent) {
        guard isInteractive else {
            super.mouseDragged(with: event)
            return
        }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if isPressed != inside {
            isPressed = inside
            performAppearanceUpdate()
        }
    }

    open override func mouseUp(with event: NSEvent) {
        guard isInteractive else {
            super.mouseUp(with: event)
            return
        }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let wasPressed = isPressed
        isPressed = false
        isHovered = inside
        performAppearanceUpdate()
        if inside && wasPressed {
            performAction()
        }
    }

    // MARK: - VoiceOver Accessibility

    open override func isAccessibilityElement() -> Bool {
        isInteractive
    }

    open override func accessibilityRole() -> NSAccessibility.Role? {
        isInteractive ? .button : super.accessibilityRole()
    }

    open override func accessibilityLabel() -> String? {
        super.accessibilityLabel() ?? toolTip
    }

    open override func accessibilityPerformPress() -> Bool {
        guard isInteractive else { return false }
        performAction()
        return true
    }
}

// MARK: - Top-Aligned Flipped Container

/// Top-down flipped `NSView` for `NSScrollView` document containers.
@MainActor
open class FlippedView: NSView {
    open override var isFlipped: Bool { true }
}

// MARK: - Window Drag Header

/// Transparent window-drag region supporting standard macOS double-click titlebar zoom.
@MainActor
open class WindowDragHeaderView: NSView {
    open override var mouseDownCanMoveWindow: Bool { true }

    open override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            window?.zoom(nil)
        } else {
            super.mouseDown(with: event)
        }
    }
}

// MARK: - Unified Translucent Panel Backdrop

/// Combines behind-window `NSVisualEffectView` vibrancy with a theme-tinted overlay
/// using `MewtySettingsValues.opacityRange` consistently across sidebars and inspectors.
@MainActor
public final class TranslucentPanelBackdropView: NSView {
    public enum PanelRole: Sendable {
        case sidebar
        case details
    }

    private let visualEffectView = NSVisualEffectView()
    private let tintOverlay = NSView()

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false

        visualEffectView.blendingMode = .behindWindow
        visualEffectView.state = .followsWindowActiveState
        visualEffectView.isHidden = true
        visualEffectView.translatesAutoresizingMaskIntoConstraints = false

        tintOverlay.wantsLayer = true
        tintOverlay.translatesAutoresizingMaskIntoConstraints = false

        addSubview(visualEffectView)
        addSubview(tintOverlay)

        NSLayoutConstraint.activate([
            visualEffectView.topAnchor.constraint(equalTo: topAnchor),
            visualEffectView.leadingAnchor.constraint(equalTo: leadingAnchor),
            visualEffectView.trailingAnchor.constraint(equalTo: trailingAnchor),
            visualEffectView.bottomAnchor.constraint(equalTo: bottomAnchor),

            tintOverlay.topAnchor.constraint(equalTo: topAnchor),
            tintOverlay.leadingAnchor.constraint(equalTo: leadingAnchor),
            tintOverlay.trailingAnchor.constraint(equalTo: trailingAnchor),
            tintOverlay.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    public func apply(theme: MewtyTheme, role: PanelRole, opacityPercent: Int = 100) {
        switch role {
        case .sidebar:
            apply(
                material: theme.sidebarMaterial,
                background: theme.sidebarBackground,
                windowUsesTranslucency: theme.windowMaterial.isTranslucent,
                opacityPercent: opacityPercent
            )
        case .details:
            apply(
                material: theme.detailsMaterial,
                background: theme.detailsBackground,
                windowUsesTranslucency: theme.windowMaterial.isTranslucent,
                opacityPercent: opacityPercent
            )
        }
    }

    public func apply(
        material: MewtyMaterial,
        background: MewtyColor,
        windowUsesTranslucency: Bool,
        opacityPercent: Int = 100
    ) {
        let range = MewtySettingsValues.opacityRange
        let clampedOpacity = min(max(opacityPercent, range.lowerBound), range.upperBound)
        let effectiveOpacity = Double(clampedOpacity) / 100.0
        let customOpacityActive = clampedOpacity < range.upperBound && !windowUsesTranslucency

        CATransaction.withoutActions {
            layer?.backgroundColor = NSColor.clear.cgColor
            if let sidebarMaterial = material.sidebarVisualEffectMaterial,
               !windowUsesTranslucency,
               !customOpacityActive
            {
                visualEffectView.material = sidebarMaterial
                visualEffectView.isHidden = false
                tintOverlay.layer?.backgroundColor = background.cgColor
            } else {
                visualEffectView.isHidden = true
                if customOpacityActive && background.alpha > 0.05 {
                    let scaledAlpha = min(background.alpha, max(0.76, effectiveOpacity))
                    tintOverlay.layer?.backgroundColor = background.withAlpha(scaledAlpha).cgColor
                } else {
                    tintOverlay.layer?.backgroundColor = background.cgColor
                }
            }
        }
    }
}

// MARK: - Unified Status Dot Indicator

/// Shared 3-state status dot supporting `.glowDot`, `.minimalDot`, and `.accentBar`
/// rendering across the tab rail, subagent tree, stage header, and Settings diagnostics.
///
/// Active `.running` dots animate with a slow, GPU-composited CoreAnimation breath
/// (`3.6s` full cycle, respecting Reduce Motion and window attachment).
@MainActor
public final class StatusDotView: NSView {
    public static let breathingAnimationKey = "mewty.statusDot.breathing"

    /// Half-cycle duration in seconds (`autoreverses = true` yields a calm 3.6s full breath).
    public static let breathingHalfCycleDuration: CFTimeInterval = 1.8

    public let diameter: CGFloat

    /// Whether this dot is configured to breathe slowly (true for active `.running` states).
    public private(set) var isBreathing: Bool = false

    private var configuredGlowOpacity: Float = 0

    public init(diameter: CGFloat = 6) {
        self.diameter = diameter
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = diameter / 2
        layer?.masksToBounds = false
        translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: diameter),
            heightAnchor.constraint(equalToConstant: diameter),
        ])
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncBreathingAnimation(forceRestart: false)
    }

    public override var isHidden: Bool {
        didSet {
            guard isHidden != oldValue else { return }
            syncBreathingAnimation(forceRestart: false)
        }
    }

    public override func viewDidHide() {
        super.viewDidHide()
        layer?.removeAnimation(forKey: Self.breathingAnimationKey)
    }

    public override func viewDidUnhide() {
        super.viewDidUnhide()
        syncBreathingAnimation(forceRestart: false)
    }

    public func configure(
        color: NSColor,
        glowOpacity: Float = 0,
        glowRadius: CGFloat = 0,
        breathing: Bool = false
    ) {
        let glowChanged = abs(configuredGlowOpacity - glowOpacity) > 0.001
        let breathingChanged = (isBreathing != breathing)
        configuredGlowOpacity = glowOpacity
        isBreathing = breathing

        CATransaction.withoutActions {
            layer?.backgroundColor = color.cgColor
            if glowOpacity > 0 && glowRadius > 0 {
                layer?.shadowColor = color.cgColor
                layer?.shadowOpacity = glowOpacity
                layer?.shadowRadius = glowRadius
                layer?.shadowOffset = .zero
            } else {
                layer?.shadowOpacity = 0
                layer?.shadowRadius = 0
            }
        }

        if breathingChanged || (breathing && glowChanged) {
            syncBreathingAnimation(forceRestart: glowChanged)
        } else if !breathing {
            layer?.removeAnimation(forKey: Self.breathingAnimationKey)
        }
    }

    public func configure(
        status: AgentStatus,
        theme: MewtyTheme,
        indicatorStyle: TabStatusIndicatorStyle = .glowDot,
        hasUnreadNotification: Bool = false,
        isActiveTab: Bool = false,
        agentKind: AgentKind? = nil
    ) {
        let isPlainIdleShell = (agentKind == .shell && status == .idle)
        let hasUnreadIdle = !isActiveTab && status == .idle && hasUnreadNotification
        let dotColor: NSColor
        if let agentKind {
            dotColor = theme.statusColor(for: status, agentKind: agentKind)
        } else {
            dotColor = theme.statusColor(for: status)
        }

        let glowOpacity: Float
        let glowRadius: CGFloat
        if indicatorStyle == .glowDot {
            switch status {
            case .waitingInput:
                glowOpacity = 0.80
                glowRadius = 3.5
            case .running:
                glowOpacity = 0.65
                glowRadius = 3.2
            case .idle:
                if hasUnreadIdle {
                    glowOpacity = 0.55
                    glowRadius = 2.8
                } else if !isPlainIdleShell {
                    glowOpacity = 0.28
                    glowRadius = 2.0
                } else {
                    glowOpacity = 0
                    glowRadius = 0
                }
            }
        } else {
            glowOpacity = 0
            glowRadius = 0
        }

        configure(
            color: dotColor,
            glowOpacity: glowOpacity,
            glowRadius: glowRadius,
            breathing: status == .running
        )
    }

    public func configure(
        subagent: SubagentNode,
        theme: MewtyTheme,
        indicatorStyle: TabStatusIndicatorStyle = .glowDot
    ) {
        let dotColor = theme.subagentStatusColor(for: subagent)
        let isActiveRunning = !subagent.isFinished && !subagent.isError && subagent.status == .running
        let glowOpacity: Float
        let glowRadius: CGFloat

        if indicatorStyle == .glowDot {
            if subagent.isError || (!subagent.isFinished && subagent.status == .waitingInput) {
                glowOpacity = 0.80
                glowRadius = 3.2
            } else if isActiveRunning {
                glowOpacity = 0.65
                glowRadius = 2.8
            } else {
                glowOpacity = 0
                glowRadius = 0
            }
        } else {
            glowOpacity = 0
            glowRadius = 0
        }

        configure(
            color: dotColor,
            glowOpacity: glowOpacity,
            glowRadius: glowRadius,
            breathing: isActiveRunning
        )
    }

    private func syncBreathingAnimation(forceRestart: Bool) {
        guard let layer else { return }

        let shouldAnimate = isBreathing
            && !isHidden
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion

        guard shouldAnimate else {
            layer.removeAnimation(forKey: Self.breathingAnimationKey)
            return
        }

        if !forceRestart, layer.animation(forKey: Self.breathingAnimationKey) != nil {
            return
        }

        let timing = CAMediaTimingFunction(name: .easeInEaseOut)

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = 1.0
        opacityAnim.toValue = 0.34

        var animations: [CAAnimation] = [opacityAnim]
        if configuredGlowOpacity > 0 {
            let shadowAnim = CABasicAnimation(keyPath: "shadowOpacity")
            shadowAnim.fromValue = configuredGlowOpacity
            shadowAnim.toValue = configuredGlowOpacity * 0.22
            animations.append(shadowAnim)
        }

        let group = CAAnimationGroup()
        group.animations = animations
        group.duration = Self.breathingHalfCycleDuration
        group.autoreverses = true
        group.repeatCount = .infinity
        group.timingFunction = timing
        group.isRemovedOnCompletion = false

        layer.add(group, forKey: Self.breathingAnimationKey)
    }
}

// MARK: - Reusable Recessed Capsule Search Field

/// Recessed search box with magnifying glass icon, live text callback, focus ring,
/// and one-click clear button shared across Settings, Theme Swatches, and Details Panel.
@MainActor
public final class CapsuleSearchField: NSView, NSTextFieldDelegate, PaletteUpdatable {
    public enum Shape: Sendable {
        case pill
        case rounded(CGFloat)
    }

    public var onTextChange: ((String) -> Void)?
    public var onFocusChange: ((Bool) -> Void)?
    public var onSubmit: ((String) -> Void)?
    public var onCancel: (() -> Void)?

    public let textField = NSTextField()

    private let iconView = NSImageView()
    private let clearButton = NSButton()
    private let fieldFont: NSFont
    private let placeholderText: String
    private var focusBorderColor: MewtyColor = MewtyColor.white.withAlpha(0.35)
    private var isFocused = false

    public var stringValue: String {
        get { textField.stringValue }
        set { setText(newValue, notify: false) }
    }

    public init(
        placeholder: String = "Search",
        height: CGFloat = 30,
        font: NSFont = UITypography.searchInput,
        shape: Shape = .pill
    ) {
        self.placeholderText = placeholder
        self.fieldFont = font
        super.init(frame: .zero)

        wantsLayer = true
        switch shape {
        case .pill:
            layer?.cornerRadius = UIRadius.pill(forHeight: height)
        case let .rounded(radius):
            layer?.cornerRadius = radius
        }
        layer?.borderWidth = 0
        translatesAutoresizingMaskIntoConstraints = false

        let iconSize = max(10, font.pointSize - 1)
        let searchCfg = NSImage.SymbolConfiguration(pointSize: iconSize, weight: .medium)
        iconView.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: placeholder)?
            .withSymbolConfiguration(searchCfg)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)

        textField.isBordered = false
        textField.drawsBackground = false
        textField.focusRingType = .none
        textField.usesSingleLineMode = true
        textField.lineBreakMode = .byClipping
        textField.cell?.isScrollable = true
        textField.font = font
        textField.delegate = self
        textField.setAccessibilityLabel(placeholder)
        textField.translatesAutoresizingMaskIntoConstraints = false
        addSubview(textField)

        let clearCfg = NSImage.SymbolConfiguration(pointSize: max(10, font.pointSize - 1.5), weight: .medium)
        clearButton.image = NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Clear search")?
            .withSymbolConfiguration(clearCfg)
        clearButton.isBordered = false
        clearButton.target = self
        clearButton.action = #selector(handleClear)
        clearButton.isHidden = true
        clearButton.toolTip = "Clear search"
        clearButton.setAccessibilityLabel("Clear search")
        clearButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(clearButton)

        let leadingInset: CGFloat = height >= 30 ? 11 : 9
        let trailingInset: CGFloat = height >= 30 ? 9 : 7

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: height),

            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leadingInset),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),

            textField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 6),
            textField.trailingAnchor.constraint(equalTo: clearButton.leadingAnchor, constant: -4),
            textField.centerYAnchor.constraint(equalTo: centerYAnchor),

            clearButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -trailingInset),
            clearButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            clearButton.widthAnchor.constraint(equalToConstant: 16),
        ])
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func setText(_ text: String, notify: Bool = false) {
        textField.stringValue = text
        clearButton.isHidden = text.isEmpty
        if notify {
            onTextChange?(text)
        }
    }

    public func focus() {
        window?.makeFirstResponder(textField)
    }

    public func applyPalette(_ palette: SurfacePalette) {
        applyColors(
            fill: palette.sidebarSearchFill,
            focusBorder: palette.sidebarSearchFocusBorder,
            text: palette.primaryText,
            placeholder: palette.tertiaryText
        )
    }

    public func applyTheme(_ theme: MewtyTheme) {
        applyColors(
            fill: theme.tabHoverBackground,
            focusBorder: theme.accent.withAlpha(0.55),
            text: theme.foreground,
            placeholder: theme.tertiary
        )
    }

    public func applyColors(
        fill: MewtyColor,
        focusBorder: MewtyColor,
        text: MewtyColor,
        placeholder: MewtyColor
    ) {
        focusBorderColor = focusBorder
        CATransaction.withoutActions {
            layer?.backgroundColor = fill.cgColor
            if isFocused {
                layer?.borderWidth = 1.25
                layer?.borderColor = focusBorder.cgColor
            } else {
                layer?.borderWidth = 0
            }
            iconView.contentTintColor = placeholder.nsColor
            clearButton.contentTintColor = placeholder.nsColor
            textField.textColor = text.nsColor
            textField.placeholderAttributedString = NSAttributedString(
                string: placeholderText,
                attributes: [
                    .font: fieldFont,
                    .foregroundColor: placeholder.nsColor,
                ]
            )
        }
    }

    @objc private func handleClear() {
        setText("", notify: true)
    }

    // MARK: - NSTextFieldDelegate

    public func controlTextDidBeginEditing(_: Notification) {
        isFocused = true
        CATransaction.withoutActions {
            layer?.borderWidth = 1.25
            layer?.borderColor = focusBorderColor.cgColor
        }
        onFocusChange?(true)
    }

    public func controlTextDidEndEditing(_: Notification) {
        isFocused = false
        CATransaction.withoutActions {
            layer?.borderWidth = 0
        }
        onFocusChange?(false)
    }

    public func controlTextDidChange(_: Notification) {
        let value = textField.stringValue
        clearButton.isHidden = value.isEmpty
        onTextChange?(value)
    }

    public func control(_: NSControl, textView _: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            onSubmit?(textField.stringValue)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            if !textField.stringValue.isEmpty {
                setText("", notify: true)
            } else {
                onCancel?()
            }
            return true
        }
        return false
    }
}
