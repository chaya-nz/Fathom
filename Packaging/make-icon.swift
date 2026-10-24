// Draws the Fathom icon (a file folder with a magnifying glass) into an .iconset.
// Original artwork; drawn in code so it scales cleanly to every size.
import AppKit

func c(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> NSColor { NSColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a) }

func draw(_ f: CGFloat) {
    // Tile: macOS-style rounded square with a soft blue gradient.
    let tile = NSRect(x: f * 0.1, y: f * 0.1, width: f * 0.8, height: f * 0.8)
    let tilePath = NSBezierPath(roundedRect: tile, xRadius: f * 0.18, yRadius: f * 0.18)
    NSGraphicsContext.saveGraphicsState()
    let sh = NSShadow(); sh.shadowColor = c(0, 0, 0, 0.28); sh.shadowBlurRadius = f * 0.03; sh.shadowOffset = NSSize(width: 0, height: -f * 0.012)
    sh.set()
    c(255, 255, 255).setFill(); tilePath.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(colors: [c(232, 243, 255), c(196, 222, 250)])!.draw(in: tilePath, angle: -90)

    // Folder back with tab.
    let fx = f * 0.2, fw = f * 0.6, fy = f * 0.27, fh = f * 0.42
    let back = NSBezierPath()
    back.move(to: NSPoint(x: fx, y: fy + f * 0.04))
    back.line(to: NSPoint(x: fx, y: fy + fh))
    back.appendArc(withCenter: NSPoint(x: fx + f * 0.03, y: fy + fh), radius: f * 0.03, startAngle: 180, endAngle: 90, clockwise: true)
    back.line(to: NSPoint(x: fx + fw * 0.34, y: fy + fh + f * 0.03))
    back.line(to: NSPoint(x: fx + fw * 0.42, y: fy + fh - f * 0.01))
    back.line(to: NSPoint(x: fx + fw - f * 0.03, y: fy + fh - f * 0.01))
    back.appendArc(withCenter: NSPoint(x: fx + fw - f * 0.03, y: fy + fh - f * 0.04), radius: f * 0.03, startAngle: 90, endAngle: 0, clockwise: true)
    back.line(to: NSPoint(x: fx + fw, y: fy + f * 0.04))
    back.close()
    NSGradient(colors: [c(230, 165, 30), c(245, 190, 60)])!.draw(in: back, angle: 90)

    // Paper peeking out.
    c(255, 255, 255).setFill()
    NSBezierPath(roundedRect: NSRect(x: fx + f * 0.05, y: fy + f * 0.1, width: fw - f * 0.1, height: fh - f * 0.13), xRadius: f * 0.015, yRadius: f * 0.015).fill()

    // Folder front.
    let front = NSBezierPath(roundedRect: NSRect(x: fx, y: fy, width: fw, height: fh * 0.72), xRadius: f * 0.035, yRadius: f * 0.035)
    NSGradient(colors: [c(250, 196, 66), c(255, 221, 112)])!.draw(in: front, angle: 90)
    c(255, 236, 170, 0.9).setStroke(); let hl = NSBezierPath(); hl.move(to: NSPoint(x: fx + f * 0.03, y: fy + fh * 0.72 - f * 0.012)); hl.line(to: NSPoint(x: fx + fw - f * 0.03, y: fy + fh * 0.72 - f * 0.012)); hl.lineWidth = max(1, f * 0.008); hl.stroke()

    // Magnifying glass over the lower right.
    let cx = f * 0.6, cy = f * 0.42, r = f * 0.13
    NSGraphicsContext.saveGraphicsState()
    let s2 = NSShadow(); s2.shadowColor = c(0, 40, 90, 0.35); s2.shadowBlurRadius = f * 0.02; s2.shadowOffset = NSSize(width: 0, height: -f * 0.01); s2.set()
    let handle = NSBezierPath()
    handle.move(to: NSPoint(x: cx + r * 0.72, y: cy - r * 0.72))
    handle.line(to: NSPoint(x: cx + r * 1.75, y: cy - r * 1.75))
    handle.lineWidth = f * 0.055; handle.lineCapStyle = .round
    c(20, 70, 140).setStroke(); handle.stroke()
    let ring = NSBezierPath(ovalIn: NSRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
    c(0, 103, 192).setFill(); ring.fill()
    NSGraphicsContext.restoreGraphicsState()
    let lens = NSBezierPath(ovalIn: NSRect(x: cx - r * 0.74, y: cy - r * 0.74, width: r * 1.48, height: r * 1.48))
    NSGradient(colors: [c(225, 242, 255), c(160, 205, 245)])!.draw(in: lens, angle: -60)
    c(255, 255, 255, 0.85).setStroke()
    let glint = NSBezierPath(); glint.appendArc(withCenter: NSPoint(x: cx, y: cy), radius: r * 0.5, startAngle: 105, endAngle: 165)
    glint.lineWidth = max(1, f * 0.014); glint.lineCapStyle = .round; glint.stroke()
}

let out = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
for s in [16, 32, 64, 128, 256, 512, 1024] {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: s, pixelsHigh: s, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    draw(CGFloat(s))
    NSGraphicsContext.restoreGraphicsState()
    let png = rep.representation(using: .png, properties: [:])!
    if s <= 512 { try! png.write(to: URL(fileURLWithPath: "\(out)/icon_\(s)x\(s).png")) }
    if s >= 32 { try! png.write(to: URL(fileURLWithPath: "\(out)/icon_\(s / 2)x\(s / 2)@2x.png")) }
}
