import AppKit

// Renders the Clipback app icon from the shared mark in Sources/Logo.swift.
// Usage (from the project folder):
//   swiftc -parse-as-library scripts/make-icon.swift Sources/Logo.swift -o build/make-icon \
//     && build/make-icon build/AppIcon.iconset \
//     && iconutil -c icns build/AppIcon.iconset -o Resources/AppIcon.icns

@main
struct MakeIcon {
    static func color(_ hex: UInt32) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }

    static func draw(size: Int) -> Data {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let ctx = NSGraphicsContext.current!.cgContext
        let k = CGFloat(size) / 1024
        let space = CGColorSpace(name: CGColorSpace.sRGB)!

        // Body: macOS grid, 824 pt rounded square centered in 1024, with a soft drop shadow.
        let bodyRect = CGRect(x: 100 * k, y: 100 * k, width: 824 * k, height: 824 * k)
        let body = CGPath(roundedRect: bodyRect, cornerWidth: 185 * k, cornerHeight: 185 * k, transform: nil)
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -10 * k), blur: 24 * k,
                      color: CGColor(gray: 0, alpha: 0.35))
        ctx.addPath(body)
        ctx.setFillColor(color(0x15151C))
        ctx.fillPath()
        ctx.restoreGState()

        // Body gradient (dark, slightly lighter at the top)
        ctx.saveGState()
        ctx.addPath(body)
        ctx.clip()
        let bodyGradient = CGGradient(colorsSpace: space,
                                      colors: [color(0x2A2A36), color(0x121218)] as CFArray,
                                      locations: [0, 1])!
        ctx.drawLinearGradient(bodyGradient, start: CGPoint(x: 0, y: 924 * k), end: CGPoint(x: 0, y: 100 * k),
                               options: [])
        ctx.restoreGState()

        // Mark: glow, then the mark filled with a coral → orange gradient.
        let markRect = CGRect(x: 232 * k, y: 232 * k, width: 560 * k, height: 560 * k)
        if size >= 64 {
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: 60 * k, color: CGColor(srgbRed: 1, green: 0.35, blue: 0.3, alpha: 0.55))
            Logo.draw(in: ctx, rect: markRect, color: color(0xFF5A4E))
            ctx.restoreGState()
        }
        ctx.saveGState()
        ctx.beginTransparencyLayer(auxiliaryInfo: nil)
        Logo.draw(in: ctx, rect: markRect, color: CGColor(gray: 1, alpha: 1))
        ctx.setBlendMode(.sourceIn)
        let markGradient = CGGradient(colorsSpace: space,
                                      colors: [color(0xFFB347), color(0xFF5A4E), color(0xF2366B)] as CFArray,
                                      locations: [0, 0.55, 1])!
        ctx.drawLinearGradient(markGradient, start: CGPoint(x: markRect.minX, y: markRect.maxY),
                               end: CGPoint(x: markRect.maxX, y: markRect.minY), options: [])
        ctx.endTransparencyLayer()
        ctx.restoreGState()

        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    static func main() {
        let out = CommandLine.arguments[1]
        try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
        for base in [16, 32, 128, 256, 512] {
            try! draw(size: base).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base).png"))
            try! draw(size: base * 2).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base)@2x.png"))
        }
        print("Wrote iconset to \(out)")
    }
}
