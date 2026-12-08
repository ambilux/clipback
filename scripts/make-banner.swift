import AppKit

// Renders the README banner (docs/banner.png) from the app icon.
// Usage (from the project folder, after making the icon):
//   swiftc -parse-as-library scripts/make-banner.swift -o build/make-banner \
//     && build/make-banner build/AppIcon.iconset/icon_512x512@2x.png docs/banner.png

@main
struct MakeBanner {
    static func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    static func main() {
        let iconPath = CommandLine.arguments[1]
        let outPath = CommandLine.arguments[2]
        guard let icon = NSImage(contentsOfFile: iconPath) else { fatalError("icon not found") }

        let size = NSSize(width: 1280, height: 640)
        let scale: CGFloat = 2
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale),
                                   pixelsHigh: Int(size.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let ctx = NSGraphicsContext.current!.cgContext

        // Background: dark gradient with a warm glow behind the icon.
        NSGradient(starting: color(0x1D1D27), ending: color(0x0F0F14))!
            .draw(in: NSRect(origin: .zero, size: size), angle: -90)
        let glowCenter = CGPoint(x: 330, y: 320)
        let glow = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                              colors: [color(0xFF5A4E, 0.30).cgColor, color(0xFF5A4E, 0).cgColor] as CFArray,
                              locations: [0, 1])!
        ctx.drawRadialGradient(glow, startCenter: glowCenter, startRadius: 0,
                               endCenter: glowCenter, endRadius: 340, options: [])

        // Icon
        icon.draw(in: NSRect(x: 150, y: 140, width: 360, height: 360))

        // Title
        let left: CGFloat = 560
        let title = NSAttributedString(string: "Clipback", attributes: [
            .font: NSFont.systemFont(ofSize: 104, weight: .bold),
            .foregroundColor: NSColor.white,
            .kern: -2,
        ])
        title.draw(at: CGPoint(x: left - 4, y: 375))

        // Tagline
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 6
        let tagline = NSAttributedString(
            string: "Save the last seconds of your Mac screen,\nwith sound, in one keystroke.",
            attributes: [
                .font: NSFont.systemFont(ofSize: 34, weight: .medium),
                .foregroundColor: color(0xC9C9D6),
                .paragraphStyle: paragraph,
            ])
        tagline.draw(in: NSRect(x: left, y: 258, width: 680, height: 100))

        // Key caps "⌃ ⇧ C" and a short feature line
        var x = left
        for key in ["⌃", "⇧", "C"] {
            let rect = NSRect(x: x, y: 168, width: 64, height: 64)
            let cap = NSBezierPath(roundedRect: rect, xRadius: 14, yRadius: 14)
            color(0x2C2C3A).setFill()
            cap.fill()
            color(0xFFFFFF, 0.12).setStroke()
            cap.lineWidth = 1.5
            cap.stroke()
            let label = NSAttributedString(string: key, attributes: [
                .font: NSFont.systemFont(ofSize: 30, weight: .semibold),
                .foregroundColor: NSColor.white,
            ])
            let labelSize = label.size()
            label.draw(at: CGPoint(x: rect.midX - labelSize.width / 2, y: rect.midY - labelSize.height / 2))
            x += 76
        }
        let features = NSAttributedString(string: "Menu bar app  ·  Hardware encoding  ·  100% local", attributes: [
            .font: NSFont.systemFont(ofSize: 24, weight: .regular),
            .foregroundColor: color(0x8E8EA0),
        ])
        features.draw(at: CGPoint(x: left, y: 112))

        NSGraphicsContext.restoreGraphicsState()
        try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: outPath))
        print("Wrote \(outPath)")
    }
}
