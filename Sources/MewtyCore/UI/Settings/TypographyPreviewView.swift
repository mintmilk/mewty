import AppKit
import Foundation
import QuartzCore

/// Live solid terminal typography & cursor preview banner displayed inside Settings -> Appearance.
@MainActor
public final class TypographyPreviewView: NSView {
    private var theme: MewtyTheme
    private var settingsValues: MewtySettingsValues

    private let runtime: GhosttyRuntime

    public init(theme: MewtyTheme, settings: MewtySettingsValues, runtime: GhosttyRuntime = .shared) {
        self.runtime = runtime
        self.theme = theme
        self.settingsValues = settings
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.masksToBounds = true
        layer?.borderWidth = 0.75
        translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 114),
        ])
        updateBorderColor()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func update(theme: MewtyTheme, settings: MewtySettingsValues) {
        self.theme = theme
        self.settingsValues = settings
        updateBorderColor()
        needsDisplay = true
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateBorderColor()
    }

    private func updateBorderColor() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            CATransaction.withoutActions {
                layer?.borderColor = NSColor.separatorColor.cgColor
            }
        }
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        ctx.setFillColor(theme.terminalBackground.withAlpha(1.0).cgColor)
        ctx.fill(bounds)

        let padX: CGFloat = 16
        let padY: CGFloat = 14

        let inheritedSize = runtime.userConfigFontSize ?? runtime.defaultGhosttyFontSize
        let font = settingsValues.resolveTerminalFont(
            clampedTo: 10 ... 20,
            fallbackFontFamily: runtime.userConfigFontFamily,
            fallbackFontSize: CGFloat(inheritedSize)
        )
        let fontSize = font.pointSize

        let paletteColors = theme.terminalPalette
        let cGreen = (paletteColors.count > 2 ? paletteColors[2] : theme.success).nsColor
        let cBlue = (paletteColors.count > 4 ? paletteColors[4] : theme.accent).nsColor
        let cCyan = (paletteColors.count > 6 ? paletteColors[6] : theme.accent).nsColor
        let cFg = theme.terminalForeground.nsColor
        let cMuted = theme.secondary.nsColor

        let line1 = NSMutableAttributedString()
        line1.append(NSAttributedString(string: "~/mewty ", attributes: [.font: font, .foregroundColor: cCyan]))
        line1.append(NSAttributedString(string: "main ", attributes: [.font: font, .foregroundColor: cBlue]))
        line1.append(NSAttributedString(string: "❯ ", attributes: [.font: font, .foregroundColor: cGreen]))
        line1.append(NSAttributedString(string: "claude \"refactor settings ui\"", attributes: [.font: font, .foregroundColor: cFg]))

        let line2 = NSMutableAttributedString()
        line2.append(NSAttributedString(string: "● ", attributes: [.font: font, .foregroundColor: cGreen]))
        line2.append(NSAttributedString(string: "Ready · ", attributes: [.font: font, .foregroundColor: cMuted]))
        line2.append(NSAttributedString(string: "swift test", attributes: [.font: font, .foregroundColor: cFg]))

        let lineHeight = ceil(font.ascender - font.descender + font.leading) + 4
        let metaClearance: CGFloat = 22
        let y1 = min(bounds.height - padY - lineHeight, bounds.height - lineHeight - 6)
        let y2 = max(metaClearance, y1 - lineHeight - 2)

        line1.draw(at: NSPoint(x: padX, y: y1))
        line2.draw(at: NSPoint(x: padX, y: y2))

        let line2Width = line2.size().width
        let cursorX = padX + line2Width + 1.5
        let cursorColor = (theme.cursorColor ?? theme.terminalForeground).nsColor
        ctx.setFillColor(cursorColor.cgColor)

        let charW = max(7, ceil(fontSize * 0.6))
        let rect = CGRect(x: cursorX, y: y2 + 2, width: charW, height: lineHeight - 3)
        let path = CGPath(roundedRect: rect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
        ctx.addPath(path)
        ctx.fillPath()

        let customName = settingsValues.fontFamily.trimmingCharacters(in: .whitespacesAndNewlines)
        let fontLabel = customName.isEmpty
            ? (runtime.userConfigFontFamily ?? font.familyName ?? "System Mono")
            : customName
        let effectiveSize = settingsValues.clampedFontSize ?? inheritedSize
        let sizeSource = settingsValues.clampedFontSize != nil
            ? "Mewty"
            : (runtime.userConfigFontSize != nil ? "Ghostty" : "Default")
        let metaText = "\(fontLabel) · \(Int(effectiveSize.rounded()))pt (\(sizeSource))"
        let metaAttr = NSAttributedString(
            string: metaText,
            attributes: [
                .font: UITypography.microLabel,
                .foregroundColor: MewtyColor.white.withAlpha(0.45).nsColor,
            ]
        )
        let metaSize = metaAttr.size()
        metaAttr.draw(at: NSPoint(x: bounds.width - metaSize.width - 12, y: 8))
    }
}
