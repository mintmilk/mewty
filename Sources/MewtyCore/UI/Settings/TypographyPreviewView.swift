import AppKit
import Foundation
import QuartzCore

/// Live terminal typography, cursor, padding, and opacity preview banner displayed
/// inside Settings -> Appearance. Uses the unified `MewtySettingsValues.resolveTerminalFont`
/// resolver, `MewtySettingsValues.opacityRange`, and the shared `FrostedBackdropPainter`.
@MainActor
public final class TypographyPreviewView: NSView {
    private var theme: MewtyTheme
    private var settingsValues: MewtySettingsValues
    private var palette: SurfacePalette

    public init(theme: MewtyTheme, settings: MewtySettingsValues, palette: SurfacePalette) {
        self.theme = theme
        self.settingsValues = settings
        self.palette = palette
        super.init(frame: .zero)

        wantsLayer = true
        layer?.cornerRadius = UIRadius.lg + 1
        layer?.masksToBounds = true
        layer?.borderWidth = 0.75
        layer?.borderColor = palette.cardBorder.cgColor
        translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 116),
        ])
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func update(theme: MewtyTheme, settings: MewtySettingsValues, palette: SurfacePalette) {
        self.theme = theme
        self.settingsValues = settings
        self.palette = palette
        CATransaction.withoutActions {
            layer?.borderColor = palette.cardBorder.cgColor
        }
        needsDisplay = true
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let clampedOpacity = settingsValues.clampedBackgroundOpacityPercent
        let opacity: Double = theme.terminalBackgroundIsTransparent
            ? 0.72
            : Double(clampedOpacity) / 100.0

        // Shared frosted wallpaper gradient when opacity < 100% or transparent/glass theme
        if opacity < 0.99 || theme.windowMaterial.isTranslucent || theme.terminalBackgroundIsTransparent {
            FrostedBackdropPainter.draw(
                in: ctx,
                rect: bounds,
                isDark: theme.isDark,
                accent: theme.accent,
                includeLuminousOrb: false,
                angle: -25
            )
        }

        let termBg = theme.terminalBackground.withAlpha(opacity)
        ctx.setFillColor(termBg.cgColor)
        ctx.fill(bounds)

        // Padding reflects Horizontal/Vertical padding settings immediately
        let padX = CGFloat(min(max(settingsValues.windowPaddingX, 0), 28)) + UISpacing.md
        let padY = CGFloat(min(max(settingsValues.windowPaddingY, 0), 22)) + 8

        let font = settingsValues.resolveTerminalFont(
            clampedTo: 10 ... 20,
            fallbackFontFamily: GhosttyRuntime.cachedUserConfigFontFamily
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
        let y1 = bounds.height - padY - lineHeight
        let y2 = y1 - lineHeight - 2

        line1.draw(at: NSPoint(x: padX, y: y1))
        line2.draw(at: NSPoint(x: padX, y: y2))

        // Draw cursor accurately matching Block / Bar / Underline
        let line2Width = line2.size().width
        let cursorX = padX + line2Width + 1.5
        let cursorColor = (theme.cursorColor ?? theme.terminalForeground).nsColor
        ctx.setFillColor(cursorColor.cgColor)

        switch settingsValues.cursorStyle {
        case .block:
            let charW = max(7, ceil(fontSize * 0.6))
            let rect = CGRect(x: cursorX, y: y2 + 2, width: charW, height: lineHeight - 3)
            let path = CGPath(roundedRect: rect, cornerWidth: 1.5, cornerHeight: 1.5, transform: nil)
            ctx.addPath(path)
            ctx.fillPath()
        case .bar:
            let rect = CGRect(x: cursorX, y: y2 + 2, width: 2.0, height: lineHeight - 3)
            ctx.fill(rect)
        case .underline:
            let charW = max(7, ceil(fontSize * 0.6))
            let rect = CGRect(x: cursorX, y: y2 + 2, width: charW, height: 2.2)
            ctx.fill(rect)
        }

        // Subtle bottom-right summary metadata
        let customName = settingsValues.fontFamily.trimmingCharacters(in: .whitespacesAndNewlines)
        let fontLabel = customName.isEmpty ? (font.familyName ?? "System Mono") : customName
        let metaText = "\(fontLabel) · \(Int(settingsValues.fontSize))pt · \(settingsValues.cursorStyle.displayTitle) · \(clampedOpacity)%"
        let metaAttr = NSAttributedString(
            string: metaText,
            attributes: [
                .font: UITypography.microLabel,
                .foregroundColor: (theme.isDark ? MewtyColor.white : MewtyColor.black).withAlpha(0.42).nsColor,
            ]
        )
        let metaSize = metaAttr.size()
        metaAttr.draw(at: NSPoint(x: bounds.width - metaSize.width - 12, y: 8))
    }
}
