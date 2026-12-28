import AppKit
import Foundation

/// High-craft CoreGraphics miniature terminal & chrome preview drawn inside each
/// `ThemeSwatchCardView`. Shares its frosted-glass desktop backdrop palette with
/// `TypographyPreviewView` via `FrostedBackdropPainter`.
@MainActor
final class ThemeMiniPreviewView: NSView {
    private let previewTheme: MewtyTheme
    private var badgeText: String?
    private var showCheckmark: Bool = false
    private var accentColor: MewtyColor

    init(previewTheme: MewtyTheme, accentColor: MewtyColor) {
        self.previewTheme = previewTheme
        self.accentColor = accentColor
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = UIRadius.md
        layer?.masksToBounds = true
        translatesAutoresizingMaskIntoConstraints = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateOverlay(showCheckmark: Bool, badgeText: String?, accentColor: MewtyColor) {
        guard self.showCheckmark != showCheckmark
            || self.badgeText != badgeText
            || self.accentColor != accentColor
        else { return }
        self.showCheckmark = showCheckmark
        self.badgeText = badgeText
        self.accentColor = accentColor
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        let rect = bounds
        let t = previewTheme

        // 1. Window background (or shared frosted desktop mesh for Glass/Acrylic themes)
        if t.windowMaterial.isTranslucent || t.terminalBackgroundIsTransparent {
            FrostedBackdropPainter.draw(
                in: ctx,
                rect: rect,
                isDark: t.isDark,
                accent: t.accent,
                includeLuminousOrb: true,
                angle: -32
            )
        } else {
            ctx.setFillColor(t.windowBackground.cgColor)
            ctx.fill(rect)
        }

        // 2. Left Sidebar
        let sidebarWidth: CGFloat = 46
        let sidebarRect = CGRect(x: 0, y: 0, width: sidebarWidth, height: rect.height)
        if t.sidebarBackground.alpha > 0.04 {
            ctx.setFillColor(t.sidebarBackground.cgColor)
            ctx.fill(sidebarRect)
        } else if t.sidebarMaterial.isTranslucent {
            let tint = (t.isDark ? MewtyColor.white : MewtyColor.black).withAlpha(t.isDark ? 0.09 : 0.045)
            ctx.setFillColor(tint.cgColor)
            ctx.fill(sidebarRect)
        }

        // Traffic lights
        let dotY = rect.height - 10.5
        let trafficColors: [MewtyColor] = [
            MewtyColor(r8: 0xFF, g8: 0x5F, b8: 0x57),
            MewtyColor(r8: 0xFE, g8: 0xBC, b8: 0x2E),
            MewtyColor(r8: 0x28, g8: 0xC8, b8: 0x40),
        ]
        for (idx, color) in trafficColors.enumerated() {
            ctx.setFillColor(color.cgColor)
            ctx.fillEllipse(in: CGRect(x: 6.5 + CGFloat(idx) * 6.2, y: dotY, width: 3.8, height: 3.8))
        }

        // Active tab pill
        let activeRowRect = CGRect(x: 5, y: rect.height - 27, width: sidebarWidth - 10, height: 11.5)
        let tabRadius = min(4.0, max(2.5, t.tabCornerRadius * 0.45))
        let activePath = CGPath(roundedRect: activeRowRect, cornerWidth: tabRadius, cornerHeight: tabRadius, transform: nil)
        ctx.setFillColor(t.tabActiveBackground.cgColor)
        ctx.addPath(activePath)
        ctx.fillPath()
        if let activeBorder = t.tabActiveBorder {
            ctx.setStrokeColor(activeBorder.cgColor)
            ctx.setLineWidth(0.75)
            ctx.addPath(activePath)
            ctx.strokePath()
        }
        if t.tabIndicator == .bar {
            ctx.setFillColor(t.tabIndicatorColor.cgColor)
            ctx.fill(CGRect(x: activeRowRect.minX + 1.5, y: activeRowRect.minY + 2.5, width: 1.8, height: 6.5))
        }
        ctx.setFillColor(t.warning.cgColor)
        ctx.fillEllipse(in: CGRect(x: activeRowRect.minX + 5.5, y: activeRowRect.midY - 1.6, width: 3.2, height: 3.2))
        ctx.setFillColor(t.tabActiveForeground.withAlpha(0.88).cgColor)
        ctx.fill(CGRect(x: activeRowRect.minX + 11.5, y: activeRowRect.midY - 1.2, width: 18, height: 2.4))

        // Inactive tab rows (red = needs intervention, green = completed)
        let row2Y = rect.height - 42
        ctx.setFillColor(t.danger.cgColor)
        ctx.fillEllipse(in: CGRect(x: 10.5, y: row2Y + 4, width: 3.2, height: 3.2))
        ctx.setFillColor(t.tabForeground.withAlpha(0.60).cgColor)
        ctx.fill(CGRect(x: 16.5, y: row2Y + 4.4, width: 15, height: 2.2))

        let row3Y = rect.height - 55
        ctx.setFillColor(t.success.withAlpha(0.90).cgColor)
        ctx.fillEllipse(in: CGRect(x: 10.5, y: row3Y + 4, width: 3.2, height: 3.2))
        ctx.setFillColor(t.tabForeground.withAlpha(0.55).cgColor)
        ctx.fill(CGRect(x: 16.5, y: row3Y + 4.4, width: 19, height: 2.2))

        // Sidebar divider
        if let divider = t.sidebarDividerColor {
            ctx.setFillColor(divider.cgColor)
            ctx.fill(CGRect(x: sidebarWidth, y: 0, width: 0.75, height: rect.height))
        }

        // 3. Terminal Stage (Flush or Floating Card)
        let stageRect = CGRect(x: sidebarWidth + 0.75, y: 0, width: rect.width - sidebarWidth - 0.75, height: rect.height)
        let termRect: CGRect
        if t.container.isCard {
            termRect = stageRect.insetBy(dx: 7, dy: 6.5)
            let cardRadius = min(7.5, max(4, t.container.cornerRadius * 0.45))
            let cardPath = CGPath(roundedRect: termRect, cornerWidth: cardRadius, cornerHeight: cardRadius, transform: nil)
            ctx.saveGState()
            if t.container.hasShadow {
                ctx.setShadow(
                    offset: CGSize(width: 0, height: -1.5),
                    blur: 4,
                    color: NSColor.black.withAlphaComponent(t.isDark ? 0.35 : 0.16).cgColor
                )
            }
            ctx.setFillColor((t.container.background ?? t.terminalBackground).cgColor)
            ctx.addPath(cardPath)
            ctx.fillPath()
            ctx.restoreGState()

            if let border = t.container.borderColor {
                ctx.setStrokeColor(border.cgColor)
                ctx.setLineWidth(0.75)
                ctx.addPath(cardPath)
                ctx.strokePath()
            }
        } else {
            termRect = stageRect
            if !t.terminalBackgroundIsTransparent {
                ctx.setFillColor(t.terminalBackground.cgColor)
                ctx.fill(termRect)
            }
        }

        // 4. Stylized syntax-highlighted terminal lines
        let p = t.terminalPalette
        let cRed = p.count > 1 ? p[1] : t.danger
        let cGreen = p.count > 2 ? p[2] : t.success
        let cYellow = p.count > 3 ? p[3] : t.warning
        let cBlue = p.count > 4 ? p[4] : t.accent
        let cMagenta = p.count > 5 ? p[5] : t.accent
        let cCyan = p.count > 6 ? p[6] : t.accent

        let x0 = termRect.minX + 9
        let lineH: CGFloat = 3.2

        func drawBar(x: CGFloat, y: CGFloat, w: CGFloat, color: MewtyColor) {
            let maxW = max(0, termRect.maxX - 9 - x)
            let clampedW = min(w, maxW)
            guard clampedW > 1 else { return }
            let barRect = CGRect(x: x, y: y, width: clampedW, height: lineH)
            let path = CGPath(roundedRect: barRect, cornerWidth: 1.6, cornerHeight: 1.6, transform: nil)
            ctx.setFillColor(color.cgColor)
            ctx.addPath(path)
            ctx.fillPath()
        }

        let y1 = termRect.maxY - 15
        drawBar(x: x0, y: y1, w: 9, color: t.accent)
        drawBar(x: x0 + 13, y: y1, w: 36, color: t.terminalForeground)
        drawBar(x: x0 + 53, y: y1, w: 22, color: cCyan)

        let y2 = y1 - 11
        drawBar(x: x0, y: y2, w: 18, color: cGreen)
        drawBar(x: x0 + 22, y: y2, w: 48, color: t.terminalForeground.withAlpha(0.72))

        let y3 = y2 - 11
        drawBar(x: x0, y: y3, w: 14, color: cBlue)
        drawBar(x: x0 + 18, y: y3, w: 28, color: cMagenta)
        drawBar(x: x0 + 50, y: y3, w: 24, color: cYellow)

        let y4 = y3 - 11
        drawBar(x: x0, y: y4, w: 16, color: cRed)
        drawBar(x: x0 + 20, y: y4, w: 22, color: t.secondary)
        let cursorColor = t.cursorColor ?? t.terminalForeground
        ctx.setFillColor(cursorColor.cgColor)
        let cursorRect = CGRect(x: x0 + 46, y: y4 - 1.0, width: 4.5, height: 5.5)
        let cursorPath = CGPath(roundedRect: cursorRect, cornerWidth: 1, cornerHeight: 1, transform: nil)
        ctx.addPath(cursorPath)
        ctx.fillPath()

        // 5. Optional subtle material micro-pill (bottom-right) for Card / Glass styles
        let specialTag: String? = {
            if t.container.isCard { return "Card" }
            if t.terminalBackgroundIsTransparent || t.windowMaterial.isTranslucent || t.sidebarMaterial.isTranslucent {
                return "Glass"
            }
            return nil
        }()
        if let specialTag {
            let attr = NSAttributedString(
                string: specialTag,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 8.5, weight: .semibold),
                    .foregroundColor: (t.isDark ? MewtyColor.white : MewtyColor.black).withAlpha(0.78).nsColor,
                ]
            )
            let size = attr.size()
            let pillRect = CGRect(
                x: rect.maxX - size.width - 14,
                y: 6,
                width: size.width + 9,
                height: 14
            )
            let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 7, cornerHeight: 7, transform: nil)
            let pillBg = (t.isDark ? MewtyColor.black : MewtyColor.white).withAlpha(t.isDark ? 0.52 : 0.78)
            ctx.setFillColor(pillBg.cgColor)
            ctx.addPath(pillPath)
            ctx.fillPath()
            attr.draw(at: NSPoint(x: pillRect.minX + 4.5, y: pillRect.minY + (pillRect.height - size.height) / 2))
        }

        // 6. Top-right active selection badge (checkmark circle OR Light/Dark dual-slot pill)
        if let badgeText, !badgeText.isEmpty {
            let attr = NSAttributedString(
                string: badgeText,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 9, weight: .semibold),
                    .foregroundColor: NSColor.white,
                ]
            )
            let size = attr.size()
            let pillRect = CGRect(
                x: rect.maxX - size.width - 16,
                y: rect.maxY - 22,
                width: size.width + 11,
                height: 16
            )
            let pillPath = CGPath(roundedRect: pillRect, cornerWidth: 8, cornerHeight: 8, transform: nil)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 3, color: NSColor.black.withAlphaComponent(0.32).cgColor)
            ctx.setFillColor(accentColor.cgColor)
            ctx.addPath(pillPath)
            ctx.fillPath()
            ctx.restoreGState()
            attr.draw(at: NSPoint(x: pillRect.minX + 5.5, y: pillRect.minY + (pillRect.height - size.height) / 2))
        } else if showCheckmark {
            let circleRect = CGRect(x: rect.maxX - 24, y: rect.maxY - 24, width: 18, height: 18)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -1), blur: 3, color: NSColor.black.withAlphaComponent(0.35).cgColor)
            ctx.setFillColor(accentColor.cgColor)
            ctx.fillEllipse(in: circleRect)
            ctx.restoreGState()

            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(1.8)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.move(to: CGPoint(x: circleRect.minX + 5.0, y: circleRect.midY - 0.3))
            ctx.addLine(to: CGPoint(x: circleRect.minX + 7.8, y: circleRect.minY + 5.8))
            ctx.addLine(to: CGPoint(x: circleRect.maxX - 4.8, y: circleRect.maxY - 5.8))
            ctx.strokePath()
        }

        // Subtle crisp inner edge frame
        ctx.setStrokeColor((t.isDark ? MewtyColor.white : MewtyColor.black).withAlpha(0.11).cgColor)
        ctx.setLineWidth(0.75)
        let outerPath = CGPath(
            roundedRect: rect.insetBy(dx: 0.375, dy: 0.375),
            cornerWidth: UIRadius.md,
            cornerHeight: UIRadius.md,
            transform: nil
        )
        ctx.addPath(outerPath)
        ctx.strokePath()
    }
}
