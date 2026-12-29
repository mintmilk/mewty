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
/// `mouseUp`/`otherMouseUp`-inside-bounds click semantics with drag-off cancellation,
/// implicit-action-free layer updates, and VoiceOver button accessibility.
@MainActor
open class HoverTrackingView: NSView {
    private static let middleMouseButtonNumber = 2

    private enum PressKind {
        case primary
        case middle
    }

    /// Invoked on `mouseUp` inside bounds (or VoiceOver press) when `isInteractive` is `true`.
    public var onAction: (() -> Void)?

    /// Invoked on middle-button (`buttonNumber == 2`) `otherMouseUp` inside bounds
    /// when `isInteractive` is `true`.
    public var onMiddleAction: (() -> Void)?

    /// Whether this view handles middle-button (`buttonNumber == 2`) clicks.
    /// Defaults to `onMiddleAction != nil`; subclasses overriding `performMiddleAction()`
    /// without assigning `onMiddleAction` can override this to return `true`.
    open var handlesMiddleClick: Bool {
        onMiddleAction != nil
    }

    /// When `true`, hover tracking uses `.activeAlways` (e.g. window chrome buttons);
    /// otherwise uses `.activeInKeyWindow`.
    public var tracksOutsideKeyWindow: Bool = false {
        didSet {
            guard tracksOutsideKeyWindow != oldValue else { return }
            updateTrackingAreas()
        }
    }

    #if DEBUG
    private struct TestCursorOverride {
        let pointInWindow: NSPoint
        let isKeyWindow: Bool
    }

    private static var testCursorOverrides: [ObjectIdentifier: TestCursorOverride] = [:]

    /// Test-only window-coordinate cursor override enabling deterministic verification of
    /// cursor-based hover transitions, scroll clipping, and `.assumeInside` tracking areas
    /// without warping the real hardware cursor. Compiled out in Release builds.
    static func setCursorOverrideForTesting(
        pointInWindow: NSPoint,
        isKeyWindow: Bool = true,
        for window: NSWindow
    ) {
        testCursorOverrides[ObjectIdentifier(window)] = TestCursorOverride(
            pointInWindow: pointInWindow,
            isKeyWindow: isKeyWindow
        )
    }

    static func clearCursorOverrideForTesting(for window: NSWindow) {
        testCursorOverrides.removeValue(forKey: ObjectIdentifier(window))
    }

    static func cursorOverrideForTesting(in window: NSWindow) -> (pointInWindow: NSPoint, isKeyWindow: Bool)? {
        guard let override = testCursorOverrides[ObjectIdentifier(window)] else { return nil }
        return (override.pointInWindow, override.isKeyWindow)
    }
    #else
    static func cursorOverrideForTesting(in _: NSWindow) -> (pointInWindow: NSPoint, isKeyWindow: Bool)? {
        nil
    }
    #endif

    /// When `false`, this view tracks hover only and forwards mouse press/accessibility
    /// to child controls (ideal for hover-highlighted container rows).
    public var isInteractive: Bool = true {
        didSet {
            guard isInteractive != oldValue, !isInteractive else { return }
            cancelTrackingPress(clearHover: false)
        }
    }

    public private(set) var isHovered: Bool = false
    public private(set) var isPressed: Bool = false

    /// Whether a primary or middle mouse press sequence is currently being tracked
    /// (remains `true` while dragging outside bounds until `mouseUp`/`otherMouseUp` or cancellation).
    public var isTrackingPress: Bool {
        trackingPress != nil
    }

    private var trackingPress: PressKind?
    private var trackingArea: NSTrackingArea?
    private weak var pressObservedWindow: NSWindow?
    private var isObservingWindowResignKey = false
    private var isObservingAppDeactivation = false
    private var needsAppearanceSyncAfterWindowDetach = false

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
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

    /// Overridable action hook triggered on confirmed middle-click (`buttonNumber == 2`).
    open func performMiddleAction() {
        onMiddleAction?()
    }

    /// Overridable hook invoked immediately after a tracked mouse press sequence finishes
    /// (via mouse release, cancellation, detach, hide, or disabling interaction).
    open func didEndPressTracking() {}

    /// Allows subclasses (e.g. pop-up controls) to synchronize pressed visual state cleanly.
    public func setPressedState(_ pressed: Bool) {
        let wasTracking: Bool
        if !pressed {
            wasTracking = trackingPress != nil
            trackingPress = nil
            detachPressInterruptionObservers()
        } else {
            wasTracking = false
        }
        if isPressed != pressed {
            isPressed = pressed
            performAppearanceUpdate()
        }
        if wasTracking {
            didEndPressTracking()
        }
    }

    /// Synchronizes `isHovered` with the current cursor location in the owning window,
    /// cancelling any in-flight press and keeping `NSTrackingArea`'s `.assumeInside` state aligned.
    open func syncHoverStateFromCursor() {
        let nextHovered = isCursorCurrentlyInside() && canDisplayHover
        let wasTracking = trackingPress != nil
        trackingPress = nil
        detachPressInterruptionObservers()
        if isHovered != nextHovered || isPressed || wasTracking {
            isHovered = nextHovered
            isPressed = false
            performAppearanceUpdate()
        }
        installTrackingArea(assumeInside: isHovered, force: false)
        if wasTracking {
            didEndPressTracking()
        }
    }

    /// Non-destructively refreshes `isHovered` and `NSTrackingArea` from the current cursor
    /// (e.g. after a sibling row closes, a stack shifts under a stationary cursor, or a scroll view scrolls)
    /// without cancelling an active mouse press.
    open func refreshHoverStateFromCursor(rebuildTrackingArea: Bool = false) {
        if trackingPress != nil {
            if rebuildTrackingArea {
                installTrackingArea(assumeInside: isHovered, force: true)
            }
            return
        }
        let nextHovered = isCursorCurrentlyInside() && canDisplayHover
        if isHovered != nextHovered {
            isHovered = nextHovered
            performAppearanceUpdate()
        }
        installTrackingArea(assumeInside: isHovered, force: rebuildTrackingArea)
    }

    private func currentWindowCursorState() -> (pointInWindow: NSPoint, isKeyWindow: Bool)? {
        guard let window else { return nil }
        if let override = Self.testCursorOverrides[ObjectIdentifier(window)] {
            return (override.pointInWindow, override.isKeyWindow)
        }
        return (window.mouseLocationOutsideOfEventStream, window.isKeyWindow)
    }

    private var canDisplayHover: Bool {
        tracksOutsideKeyWindow || currentWindowCursorState()?.isKeyWindow == true
    }

    private func resetInteractionState() {
        let wasTracking = trackingPress != nil
        trackingPress = nil
        detachPressInterruptionObservers()
        if isHovered || isPressed {
            isHovered = false
            isPressed = false
            performAppearanceUpdate()
        }
        if wasTracking {
            didEndPressTracking()
        }
    }

    private func cancelTrackingPress(clearHover: Bool) {
        let wasTracking = trackingPress != nil
        trackingPress = nil
        detachPressInterruptionObservers()
        let nextHovered = clearHover ? false : isHovered
        if isPressed || isHovered != nextHovered {
            isPressed = false
            isHovered = nextHovered
            performAppearanceUpdate()
        }
        installTrackingArea(assumeInside: isHovered, force: false)
        if wasTracking {
            didEndPressTracking()
        }
    }

    private func attachPressInterruptionObservers() {
        let nc = NotificationCenter.default
        if let window, pressObservedWindow !== window {
            if let previous = pressObservedWindow {
                nc.removeObserver(self, name: NSWindow.didResignKeyNotification, object: previous)
            } else if isObservingWindowResignKey {
                nc.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
            }
            pressObservedWindow = window
            isObservingWindowResignKey = true
            nc.addObserver(
                self,
                selector: #selector(handlePressInterruptionNotification(_:)),
                name: NSWindow.didResignKeyNotification,
                object: window
            )
        }
        if !isObservingAppDeactivation {
            isObservingAppDeactivation = true
            nc.addObserver(
                self,
                selector: #selector(handlePressInterruptionNotification(_:)),
                name: NSApplication.didResignActiveNotification,
                object: nil
            )
        }
    }

    private func detachPressInterruptionObservers() {
        let nc = NotificationCenter.default
        if let observed = pressObservedWindow {
            nc.removeObserver(self, name: NSWindow.didResignKeyNotification, object: observed)
            pressObservedWindow = nil
            isObservingWindowResignKey = false
        } else if isObservingWindowResignKey {
            nc.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
            isObservingWindowResignKey = false
        }
        if isObservingAppDeactivation {
            nc.removeObserver(self, name: NSApplication.didResignActiveNotification, object: nil)
            isObservingAppDeactivation = false
        }
    }

    @objc private func handlePressInterruptionNotification(_: Notification) {
        guard trackingPress != nil else {
            detachPressInterruptionObservers()
            return
        }
        cancelTrackingPress(clearHover: !tracksOutsideKeyWindow)
    }

    private func removeInstalledTrackingArea() {
        if let trackingArea {
            removeTrackingArea(trackingArea)
            self.trackingArea = nil
        }
    }

    private func installTrackingArea(assumeInside: Bool, force: Bool) {
        guard window != nil, !isHiddenOrHasHiddenAncestor else {
            removeInstalledTrackingArea()
            return
        }

        let activeOption: NSTrackingArea.Options = tracksOutsideKeyWindow ? .activeAlways : .activeInKeyWindow
        if !force,
           let existing = trackingArea,
           existing.rect == bounds,
           existing.options.contains(.assumeInside) == assumeInside,
           existing.options.contains(activeOption)
        {
            return
        }

        removeInstalledTrackingArea()

        var options: NSTrackingArea.Options = [
            .mouseEnteredAndExited,
            .inVisibleRect,
            activeOption,
        ]
        if assumeInside {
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
        guard let cursor = currentWindowCursorState(),
              !isHiddenOrHasHiddenAncestor,
              bounds.width > 0,
              bounds.height > 0
        else {
            return false
        }
        let activeRect = bounds.intersection(visibleRect)
        guard !activeRect.isNull, !activeRect.isEmpty else { return false }
        let point = convert(cursor.pointInWindow, from: nil)
        return activeRect.contains(point)
    }

    private func beginPress(_ kind: PressKind) {
        if kind == .primary {
            let hadWindow = (window != nil)
            window?.commitActiveTextEditor()
            guard (!hadWindow || window != nil), !isHiddenOrHasHiddenAncestor, isInteractive else { return }
        }
        trackingPress = kind
        isPressed = true
        attachPressInterruptionObservers()
        performAppearanceUpdate()
    }

    private func updatePress(_ kind: PressKind, with event: NSEvent) {
        guard trackingPress == kind else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        if isPressed != inside {
            isPressed = inside
            performAppearanceUpdate()
        }
    }

    private func endPress(_ kind: PressKind, with event: NSEvent) {
        guard trackingPress == kind else { return }
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let wasPressed = isPressed
        trackingPress = nil
        detachPressInterruptionObservers()
        isPressed = false
        isHovered = inside && canDisplayHover
        performAppearanceUpdate()
        installTrackingArea(assumeInside: isHovered, force: false)
        didEndPressTracking()
        guard inside && wasPressed else { return }
        switch kind {
        case .primary:
            performAction()
        case .middle:
            performMiddleAction()
        }
    }

    open override func viewWillMove(toSuperview newSuperview: NSView?) {
        if newSuperview == nil {
            removeInstalledTrackingArea()
            resetInteractionState()
        }
        super.viewWillMove(toSuperview: newSuperview)
    }

    open override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            removeInstalledTrackingArea()
            let wasTracking = trackingPress != nil
            trackingPress = nil
            detachPressInterruptionObservers()
            if isHovered || isPressed {
                isHovered = false
                isPressed = false
                needsAppearanceSyncAfterWindowDetach = true
            }
            if wasTracking {
                didEndPressTracking()
            }
        }
        super.viewWillMove(toWindow: newWindow)
    }

    open override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil, needsAppearanceSyncAfterWindowDetach {
            needsAppearanceSyncAfterWindowDetach = false
            performAppearanceUpdate()
        } else if window != nil {
            needsAppearanceSyncAfterWindowDetach = false
        }
    }

    open override func viewDidHide() {
        super.viewDidHide()
        removeInstalledTrackingArea()
        resetInteractionState()
    }

    open override func viewDidUnhide() {
        super.viewDidUnhide()
        if window != nil {
            refreshHoverStateFromCursor(rebuildTrackingArea: true)
        }
    }

    open override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        if let event, event.type == .otherMouseDown, event.buttonNumber == Self.middleMouseButtonNumber {
            if isInteractive && handlesMiddleClick {
                return true
            }
            return superview?.acceptsFirstMouse(for: event) ?? false
        }
        return super.acceptsFirstMouse(for: event)
    }

    open override func updateTrackingAreas() {
        super.updateTrackingAreas()

        guard window != nil, !isHiddenOrHasHiddenAncestor else {
            removeInstalledTrackingArea()
            if isHovered || isPressed {
                isHovered = false
                isPressed = false
                performAppearanceUpdate()
            }
            return
        }

        let currentlyInside = isCursorCurrentlyInside()
        let nextHovered = currentlyInside && canDisplayHover
        let clearPress = !currentlyInside && isPressed
        if isHovered != nextHovered || clearPress {
            isHovered = nextHovered
            if !currentlyInside {
                isPressed = false
            }
            performAppearanceUpdate()
        }

        installTrackingArea(assumeInside: nextHovered, force: true)
    }

    open override func mouseEntered(with _: NSEvent) {
        guard !isHovered, !isHiddenOrHasHiddenAncestor else { return }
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
        guard trackingPress != .middle else { return }
        if trackingPress == .primary {
            cancelTrackingPress(clearHover: false)
        }
        beginPress(.primary)
    }

    open override func mouseDragged(with event: NSEvent) {
        guard isInteractive else {
            super.mouseDragged(with: event)
            return
        }
        updatePress(.primary, with: event)
    }

    open override func mouseUp(with event: NSEvent) {
        guard isInteractive else {
            super.mouseUp(with: event)
            return
        }
        endPress(.primary, with: event)
    }

    open override func rightMouseDown(with event: NSEvent) {
        setPressedState(false)
        super.rightMouseDown(with: event)
    }

    open override func otherMouseDown(with event: NSEvent) {
        guard event.buttonNumber == Self.middleMouseButtonNumber else {
            super.otherMouseDown(with: event)
            return
        }
        if isInteractive && trackingPress == .primary {
            return
        }
        guard isInteractive, handlesMiddleClick else {
            super.otherMouseDown(with: event)
            return
        }
        if trackingPress == .middle {
            cancelTrackingPress(clearHover: false)
        }
        beginPress(.middle)
    }

    open override func otherMouseDragged(with event: NSEvent) {
        guard isInteractive, trackingPress == .middle, event.buttonNumber == Self.middleMouseButtonNumber else {
            super.otherMouseDragged(with: event)
            return
        }
        updatePress(.middle, with: event)
    }

    open override func otherMouseUp(with event: NSEvent) {
        guard isInteractive, trackingPress == .middle, event.buttonNumber == Self.middleMouseButtonNumber else {
            super.otherMouseUp(with: event)
            return
        }
        endPress(.middle, with: event)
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
    private var wasDetachedFromWindow = false
    private weak var observedWindow: NSWindow?
    private var observedWindowID: ObjectIdentifier?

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

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil || observedWindowID != newWindow.map(ObjectIdentifier.init) {
            removeWindowObservers()
        }
        if newWindow == nil && window != nil {
            wasDetachedFromWindow = true
            layer?.removeAnimation(forKey: Self.breathingAnimationKey)
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window {
            wasDetachedFromWindow = false
            if isBreathing {
                attachWindowObservers(to: window)
            }
        }
        syncBreathingAnimation(forceRestart: false)
    }

    public override func viewWillMove(toSuperview newSuperview: NSView?) {
        super.viewWillMove(toSuperview: newSuperview)
        if newSuperview == nil {
            layer?.removeAnimation(forKey: Self.breathingAnimationKey)
        }
    }

    public override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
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

    private func attachWindowObservers(to window: NSWindow) {
        let windowID = ObjectIdentifier(window)
        guard observedWindowID != windowID else { return }
        removeWindowObservers()
        observedWindowID = windowID
        observedWindow = window
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(handleWindowVisibilityChanged), name: NSWindow.didChangeOcclusionStateNotification, object: window)
        nc.addObserver(self, selector: #selector(handleWindowVisibilityChanged), name: NSWindow.didBecomeKeyNotification, object: window)
        nc.addObserver(self, selector: #selector(handleWindowVisibilityChanged), name: NSWindow.didMiniaturizeNotification, object: window)
        nc.addObserver(self, selector: #selector(handleWindowVisibilityChanged), name: NSWindow.didDeminiaturizeNotification, object: window)
        nc.addObserver(self, selector: #selector(handleWindowWillClose), name: NSWindow.willCloseNotification, object: window)
    }

    private func removeWindowObservers() {
        guard observedWindowID != nil || observedWindow != nil else { return }
        let nc = NotificationCenter.default
        if let prev = observedWindow {
            nc.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: prev)
            nc.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: prev)
            nc.removeObserver(self, name: NSWindow.didMiniaturizeNotification, object: prev)
            nc.removeObserver(self, name: NSWindow.didDeminiaturizeNotification, object: prev)
            nc.removeObserver(self, name: NSWindow.willCloseNotification, object: prev)
        } else {
            nc.removeObserver(self)
        }
        observedWindow = nil
        observedWindowID = nil
    }

    @objc private func handleWindowVisibilityChanged() {
        syncBreathingAnimation(forceRestart: false)
    }

    @objc private func handleWindowWillClose() {
        layer?.removeAnimation(forKey: Self.breathingAnimationKey)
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

        if breathing {
            if let window, !wasDetachedFromWindow {
                attachWindowObservers(to: window)
            }
        } else {
            removeWindowObservers()
        }

        if breathing || breathingChanged {
            syncBreathingAnimation(forceRestart: breathing && glowChanged)
        } else {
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

        let windowAllowsAnimation: Bool
        if let window {
            windowAllowsAnimation = window.isVisible
                && window.occlusionState.contains(.visible)
                && !window.isMiniaturized
        } else {
            windowAllowsAnimation = !wasDetachedFromWindow
        }

        let shouldAnimate = isBreathing
            && !isHiddenOrHasHiddenAncestor
            && windowAllowsAnimation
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
        setFocusedState(true)
    }

    public override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(textField)
        setFocusedState(true)
        super.mouseDown(with: event)
    }

    private func setFocusedState(_ focused: Bool) {
        guard isFocused != focused else { return }
        isFocused = focused
        CATransaction.withoutActions {
            layer?.borderWidth = focused ? 1.25 : 0
            if focused {
                layer?.borderColor = focusBorderColor.cgColor
            }
        }
        onFocusChange?(focused)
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
        setFocusedState(true)
    }

    public func controlTextDidEndEditing(_: Notification) {
        setFocusedState(false)
    }

    public func controlTextDidChange(_: Notification) {
        let value = textField.stringValue
        clearButton.isHidden = value.isEmpty
        onTextChange?(value)
    }

    public func control(_: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if textView.hasMarkedText() {
            return false
        }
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
