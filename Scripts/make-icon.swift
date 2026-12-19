// Renders the app icon into an .iconset folder. Usage: swift make-icon.swift <out.iconset>
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    // Apple's grid: 824/1024 body, 100px margin, ~185px corner radius.
    let inset = s * 100 / 1024, body = CGRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let path = CGPath(roundedRect: body, cornerWidth: s * 185 / 1024, cornerHeight: s * 185 / 1024, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.03, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    ctx.addPath(path); ctx.setFillColor(NSColor.black.cgColor); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(path); ctx.clip()
    let bg = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [
        NSColor(red: 0.99, green: 0.55, blue: 0.27, alpha: 1).cgColor,
        NSColor(red: 0.86, green: 0.22, blue: 0.30, alpha: 1).cgColor] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: body.minX, y: body.maxY), end: CGPoint(x: body.maxX, y: body.minY), options: [])
    // Shelf plank
    let plank = CGRect(x: body.minX + body.width * 0.14, y: body.minY + body.height * 0.2, width: body.width * 0.72, height: body.height * 0.045)
    ctx.setFillColor(NSColor.white.withAlphaComponent(0.95).cgColor)
    ctx.addPath(CGPath(roundedRect: plank, cornerWidth: plank.height / 2, cornerHeight: plank.height / 2, transform: nil)); ctx.fillPath()
    // Books: (x offset, width, height, alpha, tilt)
    let books: [(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)] = [
        (0.20, 0.10, 0.50, 0.95, 0), (0.315, 0.12, 0.56, 0.80, 0), (0.45, 0.09, 0.46, 0.95, 0), (0.625, 0.11, 0.52, 0.85, 0.2)]
    for (x, w, h, a, tilt) in books {
        ctx.saveGState()
        let r = CGRect(x: body.minX + body.width * x, y: plank.maxY + body.height * 0.01, width: body.width * w, height: body.height * h)
        if tilt != 0 { ctx.translateBy(x: r.maxX, y: r.minY); ctx.rotate(by: tilt); ctx.translateBy(x: -r.maxX, y: -r.minY) }
        ctx.setFillColor(NSColor.white.withAlphaComponent(a).cgColor)
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: s * 0.012, cornerHeight: s * 0.012, transform: nil)); ctx.fillPath()
        // spine bands
        ctx.setFillColor(NSColor(red: 0.9, green: 0.35, blue: 0.3, alpha: 0.35).cgColor)
        ctx.fill(CGRect(x: r.minX + r.width * 0.18, y: r.maxY - r.height * 0.18, width: r.width * 0.64, height: r.height * 0.035))
        ctx.fill(CGRect(x: r.minX + r.width * 0.18, y: r.minY + r.height * 0.14, width: r.width * 0.64, height: r.height * 0.035))
        ctx.restoreGState()
    }
    // top sheen
    let sheen = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [NSColor.white.withAlphaComponent(0.18).cgColor, NSColor.white.withAlphaComponent(0).cgColor] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(sheen, start: CGPoint(x: 0, y: body.maxY), end: CGPoint(x: 0, y: body.midY), options: [])
    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for (name, px) in [("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64), ("128x128", 128), ("128x128@2x", 256),
                   ("256x256", 256), ("256x256@2x", 512), ("512x512", 512), ("512x512@2x", 1024)] {
    try! render(px).write(to: out.appendingPathComponent("icon_\(name).png"))
}
