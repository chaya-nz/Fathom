// Draws the original Fathom icon (a sounding line over depth rings) into an .iconset.
import AppKit
let out = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
for s in [16, 32, 64, 128, 256, 512, 1024] {
    let img = NSImage(size: NSSize(width: s, height: s), flipped: false) { r in
        let f = CGFloat(s)
        let bg = NSBezierPath(roundedRect: r.insetBy(dx: f * 0.06, dy: f * 0.06), xRadius: f * 0.2, yRadius: f * 0.2)
        NSGradient(colors: [NSColor(calibratedRed: 0.05, green: 0.22, blue: 0.36, alpha: 1), NSColor(calibratedRed: 0.02, green: 0.09, blue: 0.18, alpha: 1)])!.draw(in: bg, angle: -90)
        for (i, a) in [0.55, 0.35, 0.18].enumerated() {
            let d = f * (0.28 + CGFloat(i) * 0.14)
            let ring = NSBezierPath(ovalIn: NSRect(x: f / 2 - d / 2, y: f * 0.36 - d / 2 * 0.45, width: d, height: d * 0.45))
            NSColor(calibratedRed: 0.45, green: 0.85, blue: 0.95, alpha: a).setStroke(); ring.lineWidth = max(1, f * 0.02); ring.stroke()
        }
        let line = NSBezierPath(); line.move(to: NSPoint(x: f / 2, y: f * 0.82)); line.line(to: NSPoint(x: f / 2, y: f * 0.4))
        NSColor.white.setStroke(); line.lineWidth = max(1, f * 0.035); line.stroke()
        NSColor.white.setFill(); NSBezierPath(ovalIn: NSRect(x: f / 2 - f * 0.06, y: f * 0.32, width: f * 0.12, height: f * 0.12)).fill()
        return true
    }
    let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
    let png = rep.representation(using: .png, properties: [:])!
    if s <= 512 { try! png.write(to: URL(fileURLWithPath: "\(out)/icon_\(s)x\(s).png")) }
    if s >= 32 { try! png.write(to: URL(fileURLWithPath: "\(out)/icon_\(s/2)x\(s/2)@2x.png")) }
}
