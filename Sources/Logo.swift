import AppKit
import CoreGraphics

/// The Clipback mark: a "rewind" arrow running counterclockwise around a play
/// triangle ("play it back"). One definition, used for the app icon
/// (scripts/make-icon.swift) and the menu bar icon, so both always match.
enum Logo {
    /// Draws the mark in a single color, filling `rect` (a square works best).
    static func draw(in ctx: CGContext, rect: CGRect, color: CGColor) {
        let s = min(rect.width, rect.height)
        let origin = CGPoint(x: rect.midX - s / 2, y: rect.midY - s / 2)
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: origin.x + x * s, y: origin.y + y * s) }

        let center = p(0.5, 0.5)
        let radius = 0.34 * s
        let startAngle = 160.0 * CGFloat.pi / 180   // the gap sits top-left
        let endAngle = 460.0 * CGFloat.pi / 180     // = 100°, near the top

        // Draw opaque into a layer and apply the color's alpha once at the end,
        // so overlapping parts don't show through when the mark is dimmed.
        ctx.saveGState()
        ctx.setAlpha(color.alpha)
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        let solid = color.copy(alpha: 1) ?? color
        ctx.setFillColor(solid)
        ctx.setStrokeColor(solid)

        // Arc
        ctx.setLineWidth(0.115 * s)
        ctx.setLineCap(.round)
        ctx.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: false)
        ctx.strokePath()

        // Arrowhead at the end of the arc, pointing counterclockwise
        let end = CGPoint(x: center.x + radius * cos(endAngle), y: center.y + radius * sin(endAngle))
        let direction = CGPoint(x: -sin(endAngle), y: cos(endAngle))
        let normal = CGPoint(x: cos(endAngle), y: sin(endAngle))
        let tipLength = 0.17 * s
        let halfWidth = 0.14 * s
        let back = 0.02 * s
        ctx.move(to: CGPoint(x: end.x + direction.x * tipLength, y: end.y + direction.y * tipLength))
        ctx.addLine(to: CGPoint(x: end.x + normal.x * halfWidth - direction.x * back,
                                y: end.y + normal.y * halfWidth - direction.y * back))
        ctx.addLine(to: CGPoint(x: end.x - normal.x * halfWidth - direction.x * back,
                                y: end.y - normal.y * halfWidth - direction.y * back))
        ctx.closePath()
        ctx.setLineJoin(.round)
        ctx.setLineWidth(0.03 * s)
        ctx.drawPath(using: .fillStroke)

        // Play triangle, optically centered
        ctx.move(to: p(0.415, 0.355))
        ctx.addLine(to: p(0.415, 0.645))
        ctx.addLine(to: p(0.665, 0.5))
        ctx.closePath()
        ctx.setLineWidth(0.04 * s)
        ctx.drawPath(using: .fillStroke)

        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }

    /// Template image for the menu bar (macOS tints it for light/dark menu bars).
    static func menuBarImage(dimmed: Bool = false) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let color = NSColor.black.withAlphaComponent(dimmed ? 0.4 : 1).cgColor
            draw(in: ctx, rect: rect.insetBy(dx: 0.5, dy: 0.5), color: color)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Clipback"
        return image
    }
}
