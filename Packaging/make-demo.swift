// Builds a made-up home folder for screenshots and manual testing:
//   swift Packaging/make-demo.swift "/Users/Shared/Alex"
//   FATHOM_DEMO_HOME="/Users/Shared/Alex" dist/Fathom.app/Contents/MacOS/Fathom
// Photos are generated landscapes; other files are sparse (they report a realistic
// size without using disk space). Everything here is fictional.
import AppKit

let root = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/Users/Shared/Alex")
let fm = FileManager.default
var rng = SystemRandomNumberGenerator()
let now = Date()

func file(_ rel: String, size: Int64 = 0, daysAgo: Double = 0, data: Data? = nil) {
    let u = root.appendingPathComponent(rel)
    try? fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
    if let data { try! data.write(to: u) } else {
        fm.createFile(atPath: u.path, contents: nil)
        if size > 0, let h = try? FileHandle(forWritingTo: u) { try? h.truncate(atOffset: UInt64(size)); try? h.close() }
    }
    let d = now.addingTimeInterval(-daysAgo * 86400 - Double.random(in: 0..<86400, using: &rng))
    try? fm.setAttributes([.modificationDate: d], ofItemAtPath: u.path)
}
func kb(_ n: Double) -> Int64 { Int64(n * 1024) }
func mb(_ n: Double) -> Int64 { Int64(n * 1024 * 1024) }

// A generated landscape: sky gradient, sun and layered hills.
func landscape(_ seed: Int) -> Data {
    let palettes: [[NSColor]] = [
        [.init(srgbRed: 0.98, green: 0.62, blue: 0.36, alpha: 1), .init(srgbRed: 0.42, green: 0.25, blue: 0.55, alpha: 1), .init(srgbRed: 0.16, green: 0.12, blue: 0.28, alpha: 1)],
        [.init(srgbRed: 0.55, green: 0.80, blue: 0.95, alpha: 1), .init(srgbRed: 0.30, green: 0.55, blue: 0.45, alpha: 1), .init(srgbRed: 0.12, green: 0.30, blue: 0.24, alpha: 1)],
        [.init(srgbRed: 0.98, green: 0.85, blue: 0.60, alpha: 1), .init(srgbRed: 0.85, green: 0.45, blue: 0.30, alpha: 1), .init(srgbRed: 0.35, green: 0.18, blue: 0.15, alpha: 1)],
        [.init(srgbRed: 0.70, green: 0.85, blue: 0.98, alpha: 1), .init(srgbRed: 0.45, green: 0.55, blue: 0.75, alpha: 1), .init(srgbRed: 0.20, green: 0.25, blue: 0.40, alpha: 1)],
        [.init(srgbRed: 0.95, green: 0.75, blue: 0.80, alpha: 1), .init(srgbRed: 0.55, green: 0.40, blue: 0.60, alpha: 1), .init(srgbRed: 0.22, green: 0.20, blue: 0.32, alpha: 1)],
    ]
    let p = palettes[seed % palettes.count]
    let w = 1600, h = 1067
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let r = NSRect(x: 0, y: 0, width: w, height: h)
    NSGradient(colors: [p[0], p[1]])!.draw(in: r, angle: -90)
    var g = SeededRNG(seed: UInt64(seed + 1))
    let sun = NSRect(x: Double.random(in: 200...1300, using: &g), y: Double.random(in: 500...800, using: &g), width: 180, height: 180)
    NSColor(white: 1, alpha: 0.75).setFill(); NSBezierPath(ovalIn: sun).fill()
    for layer in 0..<4 {
        let path = NSBezierPath(); path.move(to: .init(x: 0, y: 0))
        let base = 520.0 - Double(layer) * 120
        var x = 0.0
        while x <= Double(w) + 100 {
            path.line(to: .init(x: x, y: base + Double.random(in: -60...90, using: &g)))
            x += Double.random(in: 120...260, using: &g)
        }
        path.line(to: .init(x: Double(w), y: 0)); path.close()
        p[2].blended(withFraction: 0.55 - Double(layer) * 0.17, of: p[1])!.setFill(); path.fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.82])!
}
struct SeededRNG: RandomNumberGenerator {
    var s: UInt64
    init(seed: UInt64) { s = seed &* 0x9E3779B97F4A7C15 | 1 }
    mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s }
}

try? fm.removeItem(at: root)

// Documents
for (i, q) in ["Q1", "Q2", "Q3", "Q4"].enumerated() { file("Documents/Reports/Quarterly Report \(q) 2026.pdf", size: kb(Double(800 + i * 210)), daysAgo: Double(300 - i * 80)) }
file("Documents/Reports/Annual Summary 2025.pdf", size: mb(2.4), daysAgo: 340)
file("Documents/Reports/Market Research.key", size: mb(18.5), daysAgo: 120)
for n in 1001...1014 { file("Documents/Finance/Invoices/Invoice-\(n).pdf", size: kb(Double.random(in: 60...180, using: &rng)), daysAgo: Double(1014 - n) * 21 + 3) }
file("Documents/Finance/Budget 2026.numbers", size: kb(412), daysAgo: 6)
file("Documents/Finance/Tax Return 2025.pdf", size: mb(1.1), daysAgo: 160)
file("Documents/Finance/Receipts.xlsx", size: kb(96), daysAgo: 12)
file("Documents/Writing/Notes.md", size: kb(14), daysAgo: 1)
file("Documents/Writing/Novel Draft.docx", size: kb(860), daysAgo: 3)
file("Documents/Writing/Blog Ideas.txt", size: kb(4), daysAgo: 20)
file("Documents/Writing/Speech - Wedding.pages", size: kb(310), daysAgo: 45)
file("Documents/Recipes/Sourdough.pdf", size: kb(240), daysAgo: 90)
file("Documents/Recipes/Thai Green Curry.md", size: kb(3), daysAgo: 30)
file("Documents/Recipes/Pancakes.md", size: kb(2), daysAgo: 8)
file("Documents/Travel/Itinerary - Japan.pdf", size: kb(520), daysAgo: 70)
file("Documents/Travel/Boarding Pass.pdf", size: kb(130), daysAgo: 66)
file("Documents/Travel/Packing List.txt", size: kb(2), daysAgo: 72)
file("Documents/CV - Alex Taylor.pdf", size: kb(188), daysAgo: 25)
file("Documents/Meeting Notes.md", size: kb(9), daysAgo: 0.2)
file("Documents/Garden Plan.pdf", size: mb(3.2), daysAgo: 40)

// Projects (code)
for f in ["App.swift", "ContentView.swift", "WeatherService.swift", "Forecast.swift", "Settings.swift"] { file("Projects/weather-app/Sources/\(f)", size: kb(Double.random(in: 2...14, using: &rng)), daysAgo: Double.random(in: 0...10, using: &rng)) }
file("Projects/weather-app/README.md", size: kb(5), daysAgo: 4)
file("Projects/weather-app/Package.swift", size: kb(1), daysAgo: 30)
for f in ["index.html", "styles.css", "app.js", "about.html"] { file("Projects/portfolio-site/\(f)", size: kb(Double.random(in: 3...40, using: &rng)), daysAgo: Double.random(in: 5...60, using: &rng)) }
file("Projects/portfolio-site/images/hero.jpg", data: landscape(7))
file("Projects/scripts/backup.sh", size: kb(2), daysAgo: 100)
file("Projects/scripts/resize-photos.py", size: kb(3), daysAgo: 50)

// Pictures (real generated images, so thumbnails and previews work)
for i in 0..<16 { file("Pictures/Holiday 2026/IMG_\(4210 + i).jpg", daysAgo: Double(60 - i), data: landscape(i)) }
for i in 0..<5 { file("Pictures/Wallpapers/Wallpaper \(i + 1).jpg", daysAgo: Double(200 + i * 10), data: landscape(20 + i)) }
file("Pictures/Profile Photo.png", size: kb(820), daysAgo: 150)

// Music and Movies
let albums = ["Night Drive": ["Neon Lights", "Coastline", "Afterglow", "Midnight Run", "Slow Motion"],
              "Acoustic Mornings": ["Sunrise", "Paper Boats", "Golden Hour", "Home Again"]]
for (album, tracks) in albums { for (i, t) in tracks.enumerated() { file("Music/\(album)/\(String(format: "%02d", i + 1)) \(t).m4a", size: mb(Double.random(in: 6...11, using: &rng)), daysAgo: 400) } }
file("Music/Podcasts/Episode 42 - Building Apps.mp3", size: mb(54), daysAgo: 9)
file("Movies/Holiday Highlights.mov", size: mb(1840), daysAgo: 55)
file("Movies/Birthday Party.mp4", size: mb(620), daysAgo: 130)
file("Movies/Screen Recording.mov", size: mb(88), daysAgo: 2)

// Downloads and Desktop
file("Downloads/Fathom-0.1.0.dmg", size: mb(2.6), daysAgo: 0.5)
file("Downloads/Photos Export.zip", size: mb(312), daysAgo: 14)
file("Downloads/Manual - Coffee Machine.pdf", size: mb(4.8), daysAgo: 33)
file("Downloads/Bank Statement Nov.pdf", size: kb(210), daysAgo: 10)
file("Downloads/font-pack.zip", size: mb(22), daysAgo: 60)
file("Downloads/setup-assistant.pkg", size: mb(48), daysAgo: 75)
file("Desktop/To-do.txt", size: kb(1), daysAgo: 0.1)
file("Desktop/Mood Board.png", size: mb(3.4), daysAgo: 4)
file("Desktop/Contract - Signed.pdf", size: kb(640), daysAgo: 18)

print("Demo home created at \(root.path)")
