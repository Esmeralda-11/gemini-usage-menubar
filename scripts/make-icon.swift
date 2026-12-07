import AppKit
import Foundation

// Generates a crisp macOS .iconset with a dark rounded tile and luminous Gemini sparkle
let args = CommandLine.arguments
guard args.count >= 2 else {
    fputs("Usage: swift make-icon.swift <output.iconset>\n", stderr)
    exit(1)
}

let outDir = URL(fileURLWithPath: args[1], isDirectory: true)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let specs: [(name: String, px: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

func drawSparkle(cx: CGFloat, cy: CGFloat, r: CGFloat, ctrl: CGFloat) -> NSBezierPath {
    let p = NSBezierPath()
    p.move(to: NSPoint(x: cx, y: cy + r))
    p.curve(to: NSPoint(x: cx + r, y: cy), controlPoint1: NSPoint(x: cx + ctrl, y: cy + ctrl), controlPoint2: NSPoint(x: cx + ctrl, y: cy + ctrl))
    p.curve(to: NSPoint(x: cx, y: cy - r), controlPoint1: NSPoint(x: cx + ctrl, y: cy - ctrl), controlPoint2: NSPoint(x: cx + ctrl, y: cy - ctrl))
    p.curve(to: NSPoint(x: cx - r, y: cy), controlPoint1: NSPoint(x: cx - ctrl, y: cy - ctrl), controlPoint2: NSPoint(x: cx - ctrl, y: cy - ctrl))
    p.curve(to: NSPoint(x: cx, y: cy + r), controlPoint1: NSPoint(x: cx - ctrl, y: cy + ctrl), controlPoint2: NSPoint(x: cx - ctrl, y: cy + ctrl))
    p.close()
    return p
}

for spec in specs {
    let px = spec.px
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        fatalError("Failed to allocate bitmap")
    }
    rep.size = NSSize(width: px, height: px)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    let s = CGFloat(px)
    let inset = s * 0.08
    let cardRect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let radius = cardRect.width * 0.225
    let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: radius, yRadius: radius)

    // Subtle deep slate-obsidian gradient
    let bgGrad = NSGradient(
        starting: NSColor(calibratedRed: 0.14, green: 0.16, blue: 0.20, alpha: 1.0),
        ending: NSColor(calibratedRed: 0.07, green: 0.08, blue: 0.11, alpha: 1.0)
    )!
    bgGrad.draw(in: cardPath, angle: -90)

    // Crisp hairline inner highlight
    NSColor(calibratedWhite: 1.0, alpha: 0.14).setStroke()
    cardPath.lineWidth = max(1.0, s * 0.012)
    cardPath.stroke()

    // Luminous blue-cyan Gemini sparkle
    let mainSparkle = drawSparkle(cx: s * 0.46, cy: s * 0.47, r: s * 0.29, ctrl: s * 0.068)
    let sparkleGrad = NSGradient(
        starting: NSColor(calibratedRed: 0.56, green: 0.84, blue: 1.0, alpha: 1.0),
        ending: NSColor(calibratedRed: 0.34, green: 0.54, blue: 0.99, alpha: 1.0)
    )!
    sparkleGrad.draw(in: mainSparkle, angle: -45)

    // Companion accent sparkle
    let smallSparkle = drawSparkle(cx: s * 0.72, cy: s * 0.71, r: s * 0.105, ctrl: s * 0.025)
    NSColor(calibratedRed: 0.80, green: 0.92, blue: 1.0, alpha: 0.95).setFill()
    smallSparkle.fill()

    NSGraphicsContext.restoreGraphicsState()

    guard let png = rep.representation(using: .png, properties: [:]) else {
        fatalError("PNG encoding failed")
    }
    try png.write(to: outDir.appendingPathComponent(spec.name))
}
