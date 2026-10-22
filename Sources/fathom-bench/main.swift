import Foundation
import FathomCore

// Usage: fathom-bench [entries=1000000] [iterations=30] [--fs <scratch-dir> <files>]
func residentMB() -> Double {
    var info = mach_task_basic_info()
    var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) } }
    return kr == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : -1
}
func pct(_ xs: [Double], _ p: Double) -> Double { let s = xs.sorted(); return s[min(s.count - 1, Int(Double(s.count) * p))] }

let args = CommandLine.arguments
if args.count >= 4, args[1] == "--fs" {
    // Real filesystem scan of a synthetic tree created under a disposable directory.
    let dir = URL(fileURLWithPath: args[2]).appendingPathComponent("fathom-bench-tree")
    let files = Int(args[3]) ?? 100_000
    try? FileManager.default.removeItem(at: dir)
    var made = 0, d = 0
    while made < files {
        let sub = dir.appendingPathComponent("d\(d / 50)/e\(d)"); d += 1
        try! FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        for k in 0..<100 where made < files { FileManager.default.createFile(atPath: sub.appendingPathComponent("file_\(k)_\(made).txt").path, contents: nil); made += 1 }
    }
    let idx = FileIndex()
    let t0 = Date(); Indexer(index: idx).addRootAndScan(dir.path); let scan = Date().timeIntervalSince(t0)
    let t1 = Date(); idx.rebuildSortedOrder(); let sort = Date().timeIntervalSince(t1)
    print(String(format: "FS scan: %d entries in %.2fs (%.0f entries/s), sort %.2fs, RSS %.0f MB", idx.liveCount, scan, Double(idx.liveCount) / scan, sort, residentMB()))
    try? FileManager.default.removeItem(at: dir)
    exit(0)
}

let n = args.count > 1 ? Int(args[1]) ?? 1_000_000 : 1_000_000
let iters = args.count > 2 ? Int(args[2]) ?? 30 : 30
let m0 = residentMB()
let tb = Date(); let idx = Synthetic.build(count: n); let build = Date().timeIntervalSince(tb)
print(String(format: "Built %d synthetic entries in %.2fs; RSS %.0f MB (+%.0f MB)", idx.liveCount, build, residentMB(), residentMB() - m0))

let store = FileManager.default.temporaryDirectory.appendingPathComponent("fathom-bench.idx")
let ts = Date(); try! IndexStore.save(idx, to: store); let save = Date().timeIntervalSince(ts)
let size = (try! FileManager.default.attributesOfItem(atPath: store.path)[.size] as! NSNumber).intValue
let tl = Date(); let loaded = try! IndexStore.load(from: store); let load = Date().timeIntervalSince(tl)
loaded.rebuildSortedOrder()
print(String(format: "Index file %.1f MB; save %.2fs; load %.2fs", Double(size) / 1_048_576, save, load))
try? FileManager.default.removeItem(at: store)

let queries = ["r", "report", "invoice 12", "café", "*.pdf", "ext:jpg;png size:>10mb", "dm:thisyear photo",
               "report | invoice !draft", "src/test", "wfn:readme_notes_5.md", "regex:^img_.*\\d{4}\\.heic$", "zzzz-nomatch"]
print("query\tresults\tp50 ms\tp95 ms\tmax ms")
for q in queries {
    var times: [Double] = []; var count = 0
    for _ in 0..<iters {
        let t = Date(); let r = try! SearchEngine.search(q, in: idx, options: SearchOptions(includeHidden: true))
        times.append(Date().timeIntervalSince(t) * 1000); count = r.ids.count
    }
    print(String(format: "%@\t%d\t%.1f\t%.1f\t%.1f", q, count, pct(times, 0.5), pct(times, 0.95), times.max()!))
}
// Sorting cost on a large result set.
let all = try! SearchEngine.search("", in: idx).ids
for c in [SortColumn.size, .modified] {
    let t = Date(); _ = SearchEngine.sort(all, by: c, ascending: false, in: idx)
    print(String(format: "sort %d results by %@: %.0f ms", all.count, c.rawValue, Date().timeIntervalSince(t) * 1000))
}
print(String(format: "Final RSS %.0f MB", residentMB()))
