import AppKit
import Foundation

guard CommandLine.arguments.count == 2 else {
    fputs("usage: swift make-assets.swift <dmg-bg.png>\n", stderr)
    exit(1)
}
let bgPath = CommandLine.arguments[1]

func renderPNG(to path: String, width: Int, height: Int, draw: (Double, Double) -> Void) {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: width,
        pixelsHigh: height,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    rep.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = ctx
    draw(Double(width), Double(height))
    ctx.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()
    let data = rep.representation(using: .png, properties: [:])!
    try! data.write(to: URL(fileURLWithPath: path))
}

// 1. Render 540x380 DMG background (dark slate with amber arrow + wordmark).
renderPNG(to: bgPath, width: 540, height: 380) { w, h in
    let grad = NSGradient(
        starting: NSColor(calibratedRed: 0.06, green: 0.07, blue: 0.10, alpha: 1.0),
        ending: NSColor(calibratedRed: 0.10, green: 0.12, blue: 0.17, alpha: 1.0)
    )!
    grad.draw(in: NSRect(x: 0, y: 0, width: w, height: h), angle: -90)

    let titleAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 22, weight: .semibold),
        .foregroundColor: NSColor(calibratedWhite: 0.94, alpha: 1.0),
    ]
    let title = "Aether Flash" as NSString
    let tSize = title.size(withAttributes: titleAttrs)
    title.draw(at: NSPoint(x: (w - tSize.width) / 2, y: h - 64), withAttributes: titleAttrs)

    // Arrow centered at y = 180 (Finder y=200 from top -> 380-200 = 180 from bottom)
    let arrowY = 180.0
    let arrowColor = NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.04, alpha: 0.95)
    arrowColor.setStroke()
    arrowColor.setFill()
    let shaft = NSBezierPath()
    shaft.lineWidth = 3.0
    shaft.lineCapStyle = .round
    shaft.move(to: NSPoint(x: 235, y: arrowY))
    shaft.line(to: NSPoint(x: 298, y: arrowY))
    shaft.stroke()

    let head = NSBezierPath()
    head.move(to: NSPoint(x: 306, y: arrowY))
    head.line(to: NSPoint(x: 292, y: arrowY + 8))
    head.line(to: NSPoint(x: 292, y: arrowY - 8))
    head.close()
    head.fill()

    let hintAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 13, weight: .regular),
        .foregroundColor: NSColor(calibratedWhite: 0.62, alpha: 1.0),
    ]
    let hint = "Drag Aether Flash into your Applications folder" as NSString
    let hSize = hint.size(withAttributes: hintAttrs)
    hint.draw(at: NSPoint(x: (w - hSize.width) / 2, y: 36), withAttributes: hintAttrs)
}

