import AppKit
import CoreText
import Foundation
import GhosttyTerminal

/// Exact cursor-cell geometry extracted from Ghostty's live renderer in overlay coordinates.
public struct CursorCellGeometry: Equatable, Sendable {
    /// Cursor cell rectangle in the overlay host's AppKit bottom-up coordinates:
    /// `minX` = left edge of the cursor cell, `minY` = bottom edge of the cursor cell,
    /// `width` = exact Ghostty cell width (pt), `height` = exact Ghostty cell height (pt).
    public let overlayRect: NSRect

    /// Exact distance in points from `overlayRect.minY` (cell bottom) UP to Ghostty's text baseline.
    /// `nil` falls back to CoreText font-metric baseline centering inside `overlayRect.height`.
    public let baselineFromCellBottom: CGFloat?

    /// 0-based terminal column index of the cursor on its current row (when measurable from Ghostty).
    public let cursorColumn: Int?

    public init(overlayRect: NSRect, baselineFromCellBottom: CGFloat?, cursorColumn: Int? = nil) {
        self.overlayRect = overlayRect
        self.baselineFromCellBottom = baselineFromCellBottom
        self.cursorColumn = cursorColumn
    }
}

// MARK: - Inline Faded Ghost Text Overlay (Sub-Pixel CoreText Cell-Grid Renderer)

/// Click-through faded grey ghost-text preview rendered directly onto Ghostty's exact
/// cell grid and font baseline using CoreText `CTLineDraw`, mounted on a non-Metal sibling
/// overlay layer strictly above `MewtyTerminalView`.
@MainActor
public final class InlineSuggestionOverlayView: NSView {
    private var suffixText: String = ""
    private var resolvedFont: NSFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
    private var ghostColor: NSColor = NSColor.gray
    private var cellWidth: CGFloat = 8
    private var baselineY: CGFloat = 3

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        isHidden = true
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var isOpaque: Bool { false }

    public override func hitTest(_: NSPoint) -> NSView? {
        nil
    }

    public func show(
        suffix: String,
        geometry: CursorCellGeometry,
        in overlayBounds: NSRect,
        theme: MewtyTheme,
        settings: MewtySettingsValues
    ) {
        let cursorRect = geometry.overlayRect
        guard !suffix.isEmpty, cursorRect.height > 1 else {
            hide()
            return
        }

        let baseFont = Self.resolveTerminalFont(settings: settings)
        let baseAdvance = Self.measureSingleCellAdvance(font: baseFont)
        let resolvedCellWidth = cursorRect.width > 3 ? cursorRect.width : baseAdvance

        // If the user zoomed Ghostty's font via ⌘+/⌘-, scale our CoreText font to match cellWidth.
        let font: NSFont
        if cursorRect.width > 3, baseAdvance > 3 {
            let ratio = cursorRect.width / baseAdvance
            if abs(ratio - 1.0) > 0.10 {
                let scaledSize = max(8, min(36, baseFont.pointSize * ratio))
                font = NSFont(descriptor: baseFont.fontDescriptor, size: scaledSize) ?? baseFont
            } else {
                font = baseFont
            }
        } else {
            font = baseFont
        }

        let ctFont = font as CTFont
        let ascent = CTFontGetAscent(ctFont)
        let descent = CTFontGetDescent(ctFont)

        // Balanced mid-tone ghost grey that stays cleanly legible against both the terminal
        // background and an active block cursor (whether blinking on or off) in dark & light themes.
        let color = theme.terminalForeground
            .blended(withFraction: 0.52, of: theme.terminalBackground)
            .withAlpha(0.88)
            .nsColor

        // Prefer Ghostty's exact reported baseline offset (`firstBaseline` vs `imeBottom`);
        // fall back to Ghostty's centered CoreText cell baseline formula.
        let resolvedBaseline: CGFloat
        if let exact = geometry.baselineFromCellBottom,
           exact >= 0,
           exact < cursorRect.height
        {
            resolvedBaseline = exact
        } else {
            let glyphHeight = ascent + descent
            resolvedBaseline = descent + (cursorRect.height - glyphHeight) * 0.5
        }

        let availableWidth = max(0, overlayBounds.maxX - cursorRect.minX - 2)
        guard availableWidth > 4 else {
            hide()
            return
        }

        let totalColumns = suffix.reduce(0) { $0 + Self.displayCellColumns(for: $1) }
        let neededWidth = ceil(CGFloat(max(1, totalColumns)) * resolvedCellWidth) + 2
        let width = min(neededWidth, availableWidth)
        let height = cursorRect.height

        suffixText = suffix
        resolvedFont = font
        ghostColor = color
        cellWidth = resolvedCellWidth
        baselineY = resolvedBaseline

        frame = NSRect(
            x: cursorRect.minX,
            y: cursorRect.minY,
            width: width,
            height: height
        )
        isHidden = false
        needsDisplay = true
    }

    public func hide() {
        guard !isHidden || !suffixText.isEmpty else { return }
        isHidden = true
        suffixText = ""
        needsDisplay = true
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard !suffixText.isEmpty,
              let ctx = NSGraphicsContext.current?.cgContext
        else { return }

        ctx.saveGState()
        ctx.clip(to: bounds)
        ctx.setShouldAntialias(true)
        ctx.setShouldSmoothFonts(true)
        ctx.textMatrix = .identity

        let attrs: [NSAttributedString.Key: Any] = [
            .font: resolvedFont,
            .foregroundColor: ghostColor,
        ]

        // Draw cell-by-cell on Ghostty's exact column grid and baseline so zero drift occurs
        // even when macOS system monospace advance differs slightly from Ghostty's embedded font.
        var cursorX: CGFloat = 0
        for ch in suffixText {
            let cols = Self.displayCellColumns(for: ch)
            let slotWidth = CGFloat(cols) * cellWidth
            if cursorX >= bounds.width {
                break
            }
            if ch != " " {
                let piece = NSAttributedString(string: String(ch), attributes: attrs)
                let line = CTLineCreateWithAttributedString(piece)
                let glyphWidth = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
                let microCenter = max(0, (slotWidth - glyphWidth) * 0.5)
                ctx.textPosition = CGPoint(x: cursorX + microCenter, y: baselineY)
                CTLineDraw(line, ctx)
            }
            cursorX += slotWidth
        }

        ctx.restoreGState()
    }

    private static func measureSingleCellAdvance(font: NSFont) -> CGFloat {
        let sample = NSAttributedString(string: "M", attributes: [.font: font])
        let line = CTLineCreateWithAttributedString(sample)
        return max(4, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
    }

    private static func displayCellColumns(for ch: Character) -> Int {
        guard let scalar = ch.unicodeScalars.first else { return 1 }
        let v = scalar.value
        // CJK Unified Ideographs, Hiragana, Katakana, Hangul, Fullwidth forms
        if (0x1100 ... 0x115F).contains(v)
            || (0x2E80 ... 0xA4CF).contains(v)
            || (0xAC00 ... 0xD7A3).contains(v)
            || (0xF900 ... 0xFAFF).contains(v)
            || (0xFE10 ... 0xFE6F).contains(v)
            || (0xFF00 ... 0xFF60).contains(v)
            || (0xFFE0 ... 0xFFE6).contains(v)
            || (0x20000 ... 0x3FFFF).contains(v)
        {
            return 2
        }
        return 1
    }

    private static func resolveTerminalFont(settings: MewtySettingsValues) -> NSFont {
        let fontSize = CGFloat(min(max(settings.fontSize, 9), 28))
        let weight: NSFont.Weight = settings.fontThicken ? .medium : .regular
        let family = settings.fontFamily.trimmingCharacters(in: .whitespacesAndNewlines)

        if !family.isEmpty, let custom = NSFont(name: family, size: fontSize) {
            return custom
        }
        if family.isEmpty {
            let preferred = settings.fontThicken
                ? ["JetBrainsMono-Medium", "JetBrains Mono Medium", "JetBrainsMono-Regular", "JetBrains Mono"]
                : ["JetBrainsMono-Regular", "JetBrains Mono"]
            for name in preferred {
                if let jb = NSFont(name: name, size: fontSize) {
                    return jb
                }
            }
        }
        return NSFont.monospacedSystemFont(ofSize: fontSize, weight: weight)
    }
}

// MARK: - Candidate Row View

@MainActor
private final class CandidateRowView: NSView {
    let index: Int
    private let onPick: (Int) -> Void

    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private var isSelectedRow = false
    private var isHovered = false
    private var theme: MewtyTheme
    private var trackingArea: NSTrackingArea?

    init(
        index: Int,
        candidate: AutocompleteCandidate,
        isSelected: Bool,
        theme: MewtyTheme,
        onPick: @escaping (Int) -> Void
    ) {
        self.index = index
        self.isSelectedRow = isSelected
        self.theme = theme
        self.onPick = onPick
        super.init(frame: .zero)
        setup(candidate: candidate)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setup(candidate: AutocompleteCandidate) {
        wantsLayer = true
        layer?.cornerRadius = 6
        translatesAutoresizingMaskIntoConstraints = false

        let symbolName: String = switch candidate.kind {
        case .history: "clock.arrow.circlepath"
        case .command: "terminal"
        case .directory: "folder"
        case .file: "doc.text"
        }
        let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .medium)
        iconView.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: candidate.kind.rawValue)?
            .withSymbolConfiguration(cfg)
        iconView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.stringValue = candidate.title
        titleLabel.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        detailLabel.stringValue = candidate.detail ?? ""
        detailLabel.font = NSFont.systemFont(ofSize: 10.5, weight: .regular)
        detailLabel.alignment = .right
        detailLabel.setContentHuggingPriority(.required, for: .horizontal)
        detailLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        detailLabel.translatesAutoresizingMaskIntoConstraints = false

        addSubview(iconView)
        addSubview(titleLabel)
        addSubview(detailLabel)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 7),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: detailLabel.leadingAnchor, constant: -10),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            detailLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -9),
            detailLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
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
            iconView.contentTintColor = theme.accent.nsColor
            titleLabel.textColor = theme.tabActiveForeground.nsColor
            detailLabel.textColor = theme.tabActiveForeground.withAlpha(0.56).nsColor
        } else if isHovered {
            layer?.backgroundColor = theme.tabHoverBackground.cgColor
            iconView.contentTintColor = theme.secondary.nsColor
            titleLabel.textColor = theme.foreground.nsColor
            detailLabel.textColor = theme.tertiary.nsColor
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            iconView.contentTintColor = theme.tertiary.nsColor
            titleLabel.textColor = theme.foreground.withAlpha(0.84).nsColor
            detailLabel.textColor = theme.tertiary.withAlpha(0.80).nsColor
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
        onPick(index)
    }
}

// MARK: - Non-Activating Floating Candidate Panel

/// Lightweight borderless floating panel anchored right below the terminal cursor,
/// never stealing keyboard focus so typing and arrow navigation stay seamless.
@MainActor
public final class AutocompleteCandidatePanel: NSPanel {
    public var onSelectCandidate: ((AutocompleteCandidate) -> Void)?

    public private(set) var candidates: [AutocompleteCandidate] = []
    public private(set) var selectedIndex: Int = 0

    private let containerView = NSView()
    private let stackView = NSStackView()
    private let footerDivider = NSView()
    private let footerLabel = NSTextField(labelWithString: "↑↓ Navigate  ·  Tab / ↵ Accept  ·  Esc Dismiss")
    private var rowViews: [CandidateRowView] = []
    private weak var attachedParentWindow: NSWindow?

    public init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 350, height: 140),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        isReleasedWhenClosed = false
        hidesOnDeactivate = true

        containerView.wantsLayer = true
        containerView.layer?.cornerRadius = 10
        containerView.layer?.borderWidth = 0.75
        contentView = containerView

        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = 2
        stackView.translatesAutoresizingMaskIntoConstraints = false
        containerView.addSubview(stackView)

        footerDivider.wantsLayer = true
        footerDivider.translatesAutoresizingMaskIntoConstraints = false
        containerView.addSubview(footerDivider)

        footerLabel.font = NSFont.systemFont(ofSize: 10, weight: .medium)
        footerLabel.alignment = .left
        footerLabel.translatesAutoresizingMaskIntoConstraints = false
        containerView.addSubview(footerLabel)

        NSLayoutConstraint.activate([
            stackView.topAnchor.constraint(equalTo: containerView.topAnchor, constant: 6),
            stackView.leadingAnchor.constraint(equalTo: containerView.leadingAnchor, constant: 6),
            stackView.trailingAnchor.constraint(equalTo: containerView.trailingAnchor, constant: -6),

            footerDivider.topAnchor.constraint(equalTo: stackView.bottomAnchor, constant: 6),
            footerDivider.leadingAnchor.constraint(equalTo: containerView.leadingAnchor, constant: 8),
            footerDivider.trailingAnchor.constraint(equalTo: containerView.trailingAnchor, constant: -8),
            footerDivider.heightAnchor.constraint(equalToConstant: 1),

            footerLabel.topAnchor.constraint(equalTo: footerDivider.bottomAnchor, constant: 5),
            footerLabel.leadingAnchor.constraint(equalTo: containerView.leadingAnchor, constant: 10),
            footerLabel.trailingAnchor.constraint(equalTo: containerView.trailingAnchor, constant: -10),
            footerLabel.bottomAnchor.constraint(equalTo: containerView.bottomAnchor, constant: -6),
        ])
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    public var selectedCandidate: AutocompleteCandidate? {
        guard selectedIndex >= 0, selectedIndex < candidates.count else { return nil }
        return candidates[selectedIndex]
    }

    public func show(
        candidates: [AutocompleteCandidate],
        anchoredToScreenRect cursorScreenRect: NSRect,
        parentWindow: NSWindow,
        theme: MewtyTheme
    ) {
        guard !candidates.isEmpty else {
            dismiss()
            return
        }

        self.candidates = candidates
        self.selectedIndex = 0

        let palette = SettingsPalette(theme: theme)
        appearance = NSAppearance(named: theme.isDark ? .darkAqua : .aqua)
        containerView.layer?.backgroundColor = palette.cardSurface.withAlpha(0.97).cgColor
        containerView.layer?.borderColor = palette.cardBorder.cgColor
        footerDivider.layer?.backgroundColor = palette.divider.cgColor
        footerLabel.textColor = palette.tertiaryText.nsColor

        for sub in stackView.arrangedSubviews {
            stackView.removeArrangedSubview(sub)
            sub.removeFromSuperview()
        }
        rowViews.removeAll()

        for (idx, item) in candidates.enumerated() {
            let row = CandidateRowView(
                index: idx,
                candidate: item,
                isSelected: idx == 0,
                theme: theme
            ) { [weak self] pickedIndex in
                guard let self, pickedIndex < self.candidates.count else { return }
                let picked = self.candidates[pickedIndex]
                self.dismiss()
                self.onSelectCandidate?(picked)
            }
            rowViews.append(row)
            stackView.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: stackView.widthAnchor).isActive = true
        }

        let width: CGFloat = 356
        let rowsHeight = CGFloat(candidates.count) * 28 - 2
        let height = rowsHeight + 12 + 24
        let screenFrame = parentWindow.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var originX = cursorScreenRect.minX
        if originX + width > screenFrame.maxX - 8 {
            originX = max(screenFrame.minX + 8, screenFrame.maxX - width - 8)
        }

        var originY = cursorScreenRect.minY - height - 5
        if originY < screenFrame.minY + 8 {
            originY = cursorScreenRect.maxY + 5
        }

        setFrame(NSRect(x: originX, y: originY, width: width, height: height), display: true)

        if attachedParentWindow !== parentWindow {
            if let oldParent = attachedParentWindow {
                oldParent.removeChildWindow(self)
            }
            parentWindow.addChildWindow(self, ordered: .above)
            attachedParentWindow = parentWindow
        }
        orderFront(nil)
    }

    public func moveSelection(by delta: Int) {
        guard !candidates.isEmpty else { return }
        selectedIndex = (selectedIndex + delta + candidates.count) % candidates.count
        for (idx, row) in rowViews.enumerated() {
            row.setSelected(idx == selectedIndex)
        }
    }

    public func dismiss() {
        if let parent = attachedParentWindow {
            parent.removeChildWindow(self)
            attachedParentWindow = nil
        }
        orderOut(nil)
        candidates = []
        selectedIndex = 0
    }
}
