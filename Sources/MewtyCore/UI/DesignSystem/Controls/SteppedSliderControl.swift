import AppKit
import Foundation
import QuartzCore

/// Precision stepped slider with tabular monospaced readout pill, in-place
/// `SurfacePalette` support, drag scrubbing, keyboard arrow stepping, and VoiceOver `.slider` support.
@MainActor
public final class SteppedSliderControl: NSView, PaletteUpdatable {
    private let values: [Double]
    public private(set) var selectedIndex: Int
    private let formatValue: (Double) -> String
    private var palette: SurfacePalette
    private let onChange: (Double) -> Void

    private let trackView: SliderTrackCanvas
    private let readoutPill = NSView()
    private let readoutLabel = NSTextField(labelWithString: "")

    @MainActor
    private final class SliderTrackCanvas: HoverTrackingView {
        var stepCount: Int
        var currentIndex: Int { didSet { needsDisplay = true } }
        var palette: SurfacePalette { didSet { needsDisplay = true } }
        var valueDescriptionProvider: (() -> String)?
        var onStepSelected: ((Int) -> Void)?

        private var isDragging = false

        init(stepCount: Int, currentIndex: Int, palette: SurfacePalette) {
            self.stepCount = max(1, stepCount)
            self.currentIndex = min(max(0, currentIndex), max(0, stepCount - 1))
            self.palette = palette
            super.init(frame: .zero)
            translatesAutoresizingMaskIntoConstraints = false
        }

        override var acceptsFirstResponder: Bool { true }

        private func fractionForCurrentIndex() -> CGFloat {
            guard stepCount > 1 else { return 0 }
            return CGFloat(currentIndex) / CGFloat(stepCount - 1)
        }

        override func updateAppearance() {
            needsDisplay = true
        }

        override func performAction() {
            // Slider value changes happen live during mouseDown/mouseDragged.
        }

        override func didEndPressTracking() {
            if isDragging {
                isDragging = false
                needsDisplay = true
            }
        }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard let ctx = NSGraphicsContext.current?.cgContext else { return }

            let inset: CGFloat = 8
            let trackWidth = max(1, bounds.width - inset * 2)
            let trackHeight: CGFloat = 4
            let trackY = bounds.midY - trackHeight / 2
            let trackRect = CGRect(x: inset, y: trackY, width: trackWidth, height: trackHeight)

            // Unfilled track
            let trackPath = CGPath(roundedRect: trackRect, cornerWidth: 2, cornerHeight: 2, transform: nil)
            ctx.setFillColor(palette.controlHoverFill.cgColor)
            ctx.addPath(trackPath)
            ctx.fillPath()

            // Filled active track
            let frac = fractionForCurrentIndex()
            let filledWidth = max(4, trackWidth * frac)
            let filledRect = CGRect(x: inset, y: trackY, width: filledWidth, height: trackHeight)
            let filledPath = CGPath(roundedRect: filledRect, cornerWidth: 2, cornerHeight: 2, transform: nil)
            ctx.setFillColor(palette.accent.cgColor)
            ctx.addPath(filledPath)
            ctx.fillPath()

            // Circular thumb knob with soft elevation shadow
            let knobSize: CGFloat = isDragging ? 15.5 : (isHovered ? 14.5 : 13.5)
            let knobCenterX = inset + trackWidth * frac
            let knobRect = CGRect(
                x: knobCenterX - knobSize / 2,
                y: bounds.midY - knobSize / 2,
                width: knobSize,
                height: knobSize
            )

            ctx.saveGState()
            ctx.setShadow(
                offset: CGSize(width: 0, height: -1),
                blur: 3,
                color: NSColor.black.withAlphaComponent(palette.isDark ? 0.45 : 0.22).cgColor
            )
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fillEllipse(in: knobRect)
            ctx.restoreGState()

            ctx.setStrokeColor(MewtyColor.black.withAlpha(palette.isDark ? 0.15 : 0.14).cgColor)
            ctx.setLineWidth(0.5)
            ctx.strokeEllipse(in: knobRect)
        }

        private func updateFromEvent(_ event: NSEvent) {
            guard stepCount > 1 else { return }
            let point = convert(event.locationInWindow, from: nil)
            let inset: CGFloat = 8
            let trackWidth = max(1, bounds.width - inset * 2)
            let ratio = max(0, min(1, (point.x - inset) / trackWidth))
            let newIdx = Int(round(ratio * CGFloat(stepCount - 1)))
            if newIdx != currentIndex {
                currentIndex = newIdx
                onStepSelected?(newIdx)
            }
        }

        override func mouseDown(with event: NSEvent) {
            window?.commitActiveTextEditor()
            window?.makeFirstResponder(self)
            isDragging = true
            super.mouseDown(with: event)
            updateFromEvent(event)
            needsDisplay = true
        }

        override func mouseDragged(with event: NSEvent) {
            super.mouseDragged(with: event)
            guard isDragging else { return }
            updateFromEvent(event)
        }

        override func mouseUp(with event: NSEvent) {
            isDragging = false
            super.mouseUp(with: event)
            needsDisplay = true
        }

        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case KeyCode.leftArrow, KeyCode.downArrow:
                _ = accessibilityPerformDecrement()
            case KeyCode.rightArrow, KeyCode.upArrow:
                _ = accessibilityPerformIncrement()
            default:
                super.keyDown(with: event)
            }
        }

        override func accessibilityRole() -> NSAccessibility.Role? {
            .slider
        }

        override func accessibilityValue() -> Any? {
            valueDescriptionProvider?() ?? "\(currentIndex)"
        }

        override func accessibilityPerformIncrement() -> Bool {
            guard currentIndex + 1 < stepCount else { return false }
            currentIndex += 1
            onStepSelected?(currentIndex)
            return true
        }

        override func accessibilityPerformDecrement() -> Bool {
            guard currentIndex > 0 else { return false }
            currentIndex -= 1
            onStepSelected?(currentIndex)
            return true
        }
    }

    public init(
        values: [Double],
        selectedValue: Double,
        formatValue: @escaping (Double) -> String,
        palette: SurfacePalette,
        trackWidth: CGFloat = 116,
        onChange: @escaping (Double) -> Void
    ) {
        self.values = values
        self.formatValue = formatValue
        self.palette = palette
        self.onChange = onChange

        let bestIdx = Self.nearestIndex(for: selectedValue, in: values)
        self.selectedIndex = bestIdx
        self.trackView = SliderTrackCanvas(stepCount: values.count, currentIndex: bestIdx, palette: palette)

        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        trackView.valueDescriptionProvider = { [weak self] in
            self?.readoutLabel.stringValue ?? ""
        }
        trackView.onStepSelected = { [weak self] newIdx in
            guard let self, self.values.indices.contains(newIdx) else { return }
            self.selectedIndex = newIdx
            let val = self.values[newIdx]
            self.readoutLabel.stringValue = self.formatValue(val)
            self.onChange(val)
        }

        readoutPill.wantsLayer = true
        readoutPill.layer?.cornerRadius = UIRadius.xl
        readoutPill.layer?.borderWidth = 0.5
        readoutPill.translatesAutoresizingMaskIntoConstraints = false

        readoutLabel.stringValue = values.indices.contains(bestIdx) ? formatValue(values[bestIdx]) : ""
        readoutLabel.font = UITypography.monoDigitBadge
        readoutLabel.alignment = .center
        readoutLabel.translatesAutoresizingMaskIntoConstraints = false
        readoutPill.addSubview(readoutLabel)

        addSubview(trackView)
        addSubview(readoutPill)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 30),

            trackView.leadingAnchor.constraint(equalTo: leadingAnchor),
            trackView.centerYAnchor.constraint(equalTo: centerYAnchor),
            trackView.widthAnchor.constraint(equalToConstant: trackWidth),
            trackView.heightAnchor.constraint(equalToConstant: 24),

            readoutPill.leadingAnchor.constraint(equalTo: trackView.trailingAnchor, constant: UISpacing.md),
            readoutPill.trailingAnchor.constraint(equalTo: trailingAnchor),
            readoutPill.centerYAnchor.constraint(equalTo: centerYAnchor),
            readoutPill.heightAnchor.constraint(equalToConstant: 24),
            readoutPill.widthAnchor.constraint(greaterThanOrEqualToConstant: 52),

            readoutLabel.leadingAnchor.constraint(equalTo: readoutPill.leadingAnchor, constant: 8),
            readoutLabel.trailingAnchor.constraint(equalTo: readoutPill.trailingAnchor, constant: -8),
            readoutLabel.centerYAnchor.constraint(equalTo: readoutPill.centerYAnchor),
        ])

        applyPalette(palette)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func setSelectedValue(_ value: Double) {
        let idx = Self.nearestIndex(for: value, in: values)
        selectedIndex = idx
        trackView.currentIndex = idx
        readoutLabel.stringValue = values.indices.contains(idx) ? formatValue(values[idx]) : ""
    }

    public override func setAccessibilityLabel(_ accessibilityLabel: String?) {
        super.setAccessibilityLabel(accessibilityLabel)
        trackView.setAccessibilityLabel(accessibilityLabel)
    }

    public func applyPalette(_ palette: SurfacePalette) {
        self.palette = palette
        trackView.palette = palette
        CATransaction.withoutActions {
            readoutPill.layer?.backgroundColor = palette.controlFill.cgColor
            readoutPill.layer?.borderColor = palette.controlBorder.cgColor
            readoutLabel.textColor = palette.primaryText.nsColor
        }
    }

    private static func nearestIndex(for value: Double, in values: [Double]) -> Int {
        var bestIdx = 0
        var bestDiff = Double.greatestFiniteMagnitude
        for (i, candidate) in values.enumerated() {
            let diff = abs(candidate - value)
            if diff < bestDiff {
                bestDiff = diff
                bestIdx = i
            }
        }
        return bestIdx
    }
}
