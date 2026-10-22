import Foundation

/// Deterministic synthetic filename datasets for benchmarks (no filesystem access).
public enum Synthetic {
    static let words = ["report", "invoice", "photo", "IMG", "draft", "final", "notes", "backup", "project", "budget",
                        "résumé", "Café", "meeting", "summary", "design", "mockup", "export", "data", "archive", "readme",
                        "src", "test", "build", "assets", "music", "video", "holiday", "scan", "contract", "plan"]
    static let exts = ["pdf", "txt", "jpg", "png", "mp3", "mov", "swift", "md", "docx", "xlsx", "zip", "json", "heic", "m4a", ""]

    struct RNG { var s: UInt64; mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s } }

    /// Builds an index of `count` entries (~1 directory per 12 files, depth ≤ 8).
    public static func build(count: Int, seed: UInt64 = 42) -> FileIndex {
        let idx = FileIndex()
        var r = RNG(s: seed)
        idx.write {
            let root = idx.addRoot(path: "/Synthetic")
            var dirs: [Int32] = [root]
            var depth: [Int32: Int] = [root: 0]
            let now = Int64(Date().timeIntervalSince1970)
            for i in 1..<count {
                let parent = dirs[Int(r.next() % UInt64(dirs.count))]
                let w1 = words[Int(r.next() % UInt64(words.count))], w2 = words[Int(r.next() % UInt64(words.count))]
                let mt = now - Int64(r.next() % (86400 * 365 * 5))
                if i % 12 == 0 && (depth[parent] ?? 0) < 8 {
                    let id = idx.append(name: "\(w1) \(w2) \(i)", parent: parent, size: 0, mtime: mt, flags: .directory)
                    dirs.append(id); depth[id] = (depth[parent] ?? 0) + 1
                } else {
                    let e = exts[Int(r.next() % UInt64(exts.count))]
                    let name = "\(w1)_\(w2)_\(i)" + (e.isEmpty ? "" : ".\(e)")
                    idx.append(name: name, parent: parent, size: Int64(r.next() % (64 << 20)), mtime: mt, flags: [])
                }
            }
        }
        idx.rebuildSortedOrder()
        return idx
    }
}
