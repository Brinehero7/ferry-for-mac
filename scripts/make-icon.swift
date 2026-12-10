// Draws Ferry's icon: harbour-teal tile, a white route line with three stops (the app's signature), a wave below.
// usage: swift scripts/make-icon.swift <outdir>   → <outdir>/AppIcon.icns
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
let set = out.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: set)
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)

func draw(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    // macOS icon grid: 824/1024 tile, corner radius ~185/1024
    let inset = s * 100 / 1024, tile = CGRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let path = CGPath(roundedRect: tile, cornerWidth: s * 185 / 1024, cornerHeight: s * 185 / 1024, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.012), blur: s * 0.03, color: NSColor.black.withAlphaComponent(0.3).cgColor)
    ctx.addPath(path); ctx.setFillColor(NSColor.black.cgColor); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState(); ctx.addPath(path); ctx.clip()
    let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                          colors: [NSColor(red: 0.07, green: 0.62, blue: 0.64, alpha: 1).cgColor,
                                   NSColor(red: 0.02, green: 0.30, blue: 0.36, alpha: 1).cgColor] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: tile.maxY), end: CGPoint(x: 0, y: tile.minY), options: [])
    // waves
    for (i, alpha) in [(0, 0.22), (1, 0.12)] {
        let y = tile.minY + tile.height * (0.24 - CGFloat(i) * 0.09)
        let w = CGMutablePath(); w.move(to: CGPoint(x: tile.minX, y: y))
        let n = 4
        for k in 0..<n {
            let x0 = tile.minX + tile.width * CGFloat(k) / CGFloat(n), x1 = tile.minX + tile.width * CGFloat(k + 1) / CGFloat(n)
            w.addCurve(to: CGPoint(x: x1, y: y), control1: CGPoint(x: x0 + (x1 - x0) * 0.33, y: y + s * 0.035),
                       control2: CGPoint(x: x0 + (x1 - x0) * 0.66, y: y - s * 0.035))
        }
        w.addLine(to: CGPoint(x: tile.maxX, y: tile.minY)); w.addLine(to: CGPoint(x: tile.minX, y: tile.minY)); w.closeSubpath()
        ctx.addPath(w); ctx.setFillColor(NSColor.white.withAlphaComponent(alpha).cgColor); ctx.fillPath()
    }
    // route: three stops joined by a line, the last one filled (arrived)
    let y = tile.minY + tile.height * 0.56
    let xs = [0.27, 0.5, 0.73].map { tile.minX + tile.width * CGFloat($0) }
    let r = s * 0.062, lw = s * 0.03
    ctx.setStrokeColor(NSColor.white.cgColor); ctx.setLineWidth(lw); ctx.setLineCap(.round)
    ctx.move(to: CGPoint(x: xs[0] + r, y: y)); ctx.addLine(to: CGPoint(x: xs[2] - r, y: y)); ctx.strokePath()
    for (i, x) in xs.enumerated() {
        let rect = CGRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)
        if i == 2 { ctx.setFillColor(NSColor.white.cgColor); ctx.fillEllipse(in: rect) }
        else { ctx.setFillColor(NSColor(red: 0.04, green: 0.46, blue: 0.50, alpha: 1).cgColor); ctx.fillEllipse(in: rect); ctx.strokeEllipse(in: rect.insetBy(dx: lw / 2, dy: lw / 2)) }
    }
    ctx.restoreGState()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    try draw(base).write(to: set.appendingPathComponent("icon_\(base)x\(base).png"))
    try draw(base * 2).write(to: set.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", out.appendingPathComponent("AppIcon.icns").path]
try p.run(); p.waitUntilExit()
try draw(1024).write(to: out.appendingPathComponent("AppIcon-1024.png"))
print("icon: \(out.appendingPathComponent("AppIcon.icns").path) (\(p.terminationStatus == 0 ? "ok" : "iconutil failed"))")
