import Foundation

public struct SearchOptions: Sendable {
    /// Include dot-files, UF_HIDDEN items and anything inside a hidden folder.
    public var includeHidden = false
    /// Total wall-clock budget for regex evaluation before the search is aborted.
    public var regexBudget: TimeInterval = 3
    public init(includeHidden: Bool = false) { self.includeHidden = includeHidden }
}

public struct SearchOutcome: Sendable {
    /// Matching ids, sorted by folded name ascending.
    public var ids: [Int32]
    public var elapsed: TimeInterval
    public var scanned: Int
    public var warnings: [String]
}

public enum SearchError: Error, CustomStringConvertible, Equatable {
    case cancelled
    case regexTimeout
    public var description: String {
        switch self {
        case .cancelled: return "Search cancelled"
        case .regexTimeout: return "Regex took too long and was stopped. Try a simpler or more anchored pattern."
        }
    }
}

public enum SortColumn: String, Sendable, CaseIterable { case name, path, kind, size, modified }

public enum SearchEngine {

    public static func search(_ query: String, in index: FileIndex, options: SearchOptions = .init(), cancel: CancelToken? = nil) throws -> SearchOutcome {
        let node = try QueryParser().parse(query)
        return try run(node, in: index, options: options, cancel: cancel)
    }

    public static func run(_ node: QueryNode, in index: FileIndex, options: SearchOptions = .init(), cancel: CancelToken? = nil) throws -> SearchOutcome {
        let start = Date()
        return try index.read {
            var warnings: [String] = []
            // Compile once for warnings; each worker compiles its own copy so matcher
            // nodes are never shared across threads (avoids refcount cache-line contention).
            _ = Program(node: node, index: index, warnings: &warnings)
            let deadline = Date().addingTimeInterval(options.regexBudget)
            let timedOut = AtomicFlag()
            let n = index.parent.count
            let coverage = min(index.sortedCoverage, n)
            let order = index.sortedByName

            func evalRange(_ ids: UnsafeBufferPointer<Int32>?, _ range: Range<Int>, into out: inout [Int32]) -> Bool {
                let ctx = EvalContext(index: index, includeHidden: options.includeHidden, deadline: deadline, timedOut: timedOut)
                var w: [String] = []
                let program = Program(node: node, index: index, warnings: &w)
                var k = 0
                for j in range {
                    k += 1
                    if k & 2047 == 0 && (cancel?.isCancelled == true || timedOut.value) { return false }
                    let id = ids.map { $0[j] } ?? Int32(j)
                    if ctx.isExcluded(id) { continue }
                    if program.matches(id, ctx) { out.append(id) }
                }
                return true
            }

            if QueryNode.usesPath(node) { _ = DirPaths.get(index) }   // build once, not per worker

            // Sorted region, in parallel chunks that preserve order.
            let chunks = max(1, min(64, coverage / 16_384))
            var parts = [[Int32]](repeating: [], count: chunks)
            let aborted = AtomicFlag()
            order.withUnsafeBufferPointer { ob in
                parts.withUnsafeMutableBufferPointer { pb in
                    DispatchQueue.concurrentPerform(iterations: chunks) { c in
                        let lo = coverage * c / chunks, hi = coverage * (c + 1) / chunks
                        var local: [Int32] = []
                        if !evalRange(ob, lo..<hi, into: &local) { aborted.set() }
                        pb[c] = local
                    }
                }
            }
            if timedOut.value { throw SearchError.regexTimeout }
            if aborted.value || cancel?.isCancelled == true { throw SearchError.cancelled }
            var ids = parts.flatMap { $0 }

            // Unsorted tail: entries added since the permutation was built.
            if coverage < n {
                var tail: [Int32] = []
                _ = evalRange(nil, coverage..<n, into: &tail)
                if timedOut.value { throw SearchError.regexTimeout }
                if !tail.isEmpty {
                    tail.sort(by: index.foldLess)
                    ids = merge(ids, tail, index.foldLess)
                }
            }
            return SearchOutcome(ids: ids, elapsed: Date().timeIntervalSince(start), scanned: n, warnings: warnings)
        }
    }

    static func merge(_ a: [Int32], _ b: [Int32], _ less: (Int32, Int32) -> Bool) -> [Int32] {
        var out: [Int32] = []; out.reserveCapacity(a.count + b.count)
        var i = 0, j = 0
        while i < a.count && j < b.count { if less(b[j], a[i]) { out.append(b[j]); j += 1 } else { out.append(a[i]); i += 1 } }
        out.append(contentsOf: a[i...]); out.append(contentsOf: b[j...])
        return out
    }

    /// Sorts `ids` by a column. Name order is the natural search order, so `.name`
    /// only reverses when descending.
    public static func sort(_ ids: [Int32], by column: SortColumn, ascending: Bool, in index: FileIndex, kind: (String, Bool) -> String = { ext, dir in dir ? "folder" : ext }) -> [Int32] {
        index.read {
            var out = ids
            switch column {
            case .name:
                break
            case .size:
                out.sort { let a = index.size[Int($0)], b = index.size[Int($1)]; return a != b ? a < b : index.foldLess($0, $1) }
            case .modified:
                out.sort { let a = index.mtime[Int($0)], b = index.mtime[Int($1)]; return a != b ? a < b : index.foldLess($0, $1) }
            case .path:
                let paths = Dictionary(uniqueKeysWithValues: out.map { ($0, FileIndex.fold(index.parentPath(of: $0))) })
                out.sort { let a = paths[$0]!, b = paths[$1]!; return a != b ? a < b : index.foldLess($0, $1) }
            case .kind:
                let kinds = Dictionary(uniqueKeysWithValues: out.map { id -> (Int32, String) in
                    (id, kind((index.name(of: id) as NSString).pathExtension.lowercased(), index.isDirectory(id)))
                })
                out.sort { let a = kinds[$0]!, b = kinds[$1]!; return a != b ? a < b : index.foldLess($0, $1) }
            }
            return ascending ? out : out.reversed()
        }
    }
}

// MARK: - Evaluation

/// Folded absolute paths of every directory, packed into one buffer and indexed
/// by entry id. Built on demand for path queries and reused until the index changes.
final class DirPaths: @unchecked Sendable {
    let bytes: [UInt8]
    let off: [Int32]
    let len: [Int32]
    let generation: UInt64
    init(bytes: [UInt8], off: [Int32], len: [Int32], generation: UInt64) { self.bytes = bytes; self.off = off; self.len = len; self.generation = generation }

    private static let lock = NSLock()
    private static var cache: [ObjectIdentifier: DirPaths] = [:]

    /// Call with the index read lock held.
    static func get(_ index: FileIndex) -> DirPaths {
        let key = ObjectIdentifier(index)
        lock.lock()
        if let c = cache[key], c.generation == index.generation { lock.unlock(); return c }
        lock.unlock()
        let n = index.parent.count
        var off = [Int32](repeating: -1, count: n), len = [Int32](repeating: 0, count: n)
        var bytes: [UInt8] = []
        let slash = UInt8(ascii: "/")
        for i in 0..<n {
            let f = index.flags[i]
            guard f & EntryFlags.directory.rawValue != 0, f & EntryFlags.deleted.rawValue == 0 else { continue }
            let p = Int(index.parent[i])
            let start = bytes.count
            if p >= 0 {
                guard off[p] >= 0 else { continue }
                // Copy via a temporary: appending a slice of `bytes` to itself would
                // force a full copy-on-write of the buffer every time.
                let parentPath = Array(bytes[Int(off[p]) ..< Int(off[p]) + Int(len[p])])
                bytes.append(contentsOf: parentPath)
                if bytes.last != slash { bytes.append(slash) }
            }
            let o = Int(index.foldOff[i]), l = Int(index.foldLen[i])
            bytes.append(contentsOf: index.foldBytes[o ..< o + l])
            off[i] = Int32(start); len[i] = Int32(bytes.count - start)
        }
        let d = DirPaths(bytes: bytes, off: off, len: len, generation: index.generation)
        lock.lock(); cache[key] = d; lock.unlock()
        return d
    }
}

final class AtomicFlag: @unchecked Sendable {
    private let lock = NSLock(); private var v = false
    var value: Bool { lock.lock(); defer { lock.unlock() }; return v }
    func set() { lock.lock(); v = true; lock.unlock() }
}

/// Per-thread evaluation state. Holds raw pointers into the index (valid while
/// the caller holds the read lock) and caches the current parent's folded path.
final class EvalContext {
    let index: FileIndex
    let includeHidden: Bool
    let deadline: Date
    let timedOut: AtomicFlag
    private var hiddenCache: [Int32: Bool] = [:]
    private var pathCacheId: Int32 = -2
    private var pathLen = 0
    private var buf: UnsafeMutablePointer<UInt8>
    private var bufCap = 4096
    private var regexChecks = 0
    private var dirPaths: DirPaths?
    // Raw views of `dirPaths`; touching the shared arrays per entry would hit
    // atomic reference counting from every worker thread.
    private var dpBytes: UnsafePointer<UInt8>?, dpOff: UnsafePointer<Int32>?, dpLen: UnsafePointer<Int32>?

    let fold: UnsafePointer<UInt8>
    let foldOff: UnsafePointer<UInt32>, foldLen: UnsafePointer<UInt16>
    let parent: UnsafePointer<Int32>, size: UnsafePointer<Int64>, mtime: UnsafePointer<Int64>, flagsP: UnsafePointer<UInt8>

    init(index: FileIndex, includeHidden: Bool, deadline: Date, timedOut: AtomicFlag) {
        self.index = index; self.includeHidden = includeHidden; self.deadline = deadline; self.timedOut = timedOut
        buf = .allocate(capacity: bufCap)
        // Arrays are not mutated while the read lock is held, so their storage is stable.
        fold = index.foldBytes.withUnsafeBufferPointer { $0.baseAddress ?? UnsafePointer(bitPattern: 1)! }
        foldOff = index.foldOff.withUnsafeBufferPointer { $0.baseAddress ?? UnsafePointer(bitPattern: 4)! }
        foldLen = index.foldLen.withUnsafeBufferPointer { $0.baseAddress ?? UnsafePointer(bitPattern: 2)! }
        parent = index.parent.withUnsafeBufferPointer { $0.baseAddress ?? UnsafePointer(bitPattern: 4)! }
        size = index.size.withUnsafeBufferPointer { $0.baseAddress ?? UnsafePointer(bitPattern: 8)! }
        mtime = index.mtime.withUnsafeBufferPointer { $0.baseAddress ?? UnsafePointer(bitPattern: 8)! }
        flagsP = index.flags.withUnsafeBufferPointer { $0.baseAddress ?? UnsafePointer(bitPattern: 1)! }
    }
    deinit { buf.deallocate() }

    @inline(__always) func flags(_ id: Int32) -> UInt8 { flagsP[Int(id)] }
    @inline(__always) func parentOf(_ id: Int32) -> Int32 { parent[Int(id)] }
    @inline(__always) func sizeOf(_ id: Int32) -> Int64 { size[Int(id)] }
    @inline(__always) func mtimeOf(_ id: Int32) -> Int64 { mtime[Int(id)] }

    func pastDeadline() -> Bool {
        regexChecks &+= 1
        return regexChecks & 63 == 0 && Date() > deadline
    }

    func isExcluded(_ id: Int32) -> Bool {
        let f = flags(id)
        if f & EntryFlags.deleted.rawValue != 0 { return true }
        if includeHidden { return false }
        if f & EntryFlags.hidden.rawValue != 0 { return true }
        return ancestorHidden(parent[Int(id)])
    }

    private func ancestorHidden(_ dir: Int32) -> Bool {
        if dir < 0 { return false }
        if let v = hiddenCache[dir] { return v }
        let v = (flags(dir) & EntryFlags.hidden.rawValue != 0 && parent[Int(dir)] >= 0) || ancestorHidden(parent[Int(dir)])
        hiddenCache[dir] = v
        return v
    }

    @inline(__always) func foldName(_ id: Int32) -> UnsafeBufferPointer<UInt8> {
        let i = Int(id)
        return UnsafeBufferPointer(start: fold + Int(foldOff[i]), count: Int(foldLen[i]))
    }

    private func ensure(_ n: Int) {
        if n <= bufCap { return }
        let nb = UnsafeMutablePointer<UInt8>.allocate(capacity: n * 2)
        nb.update(from: buf, count: pathLen)
        buf.deallocate(); buf = nb; bufCap = n * 2
    }

    /// Folded absolute path of `id`, valid until the next call.
    func foldedPath(_ id: Int32) -> UnsafeBufferPointer<UInt8> {
        let p = parent[Int(id)]
        if p < 0 { return foldName(id) }
        if p != pathCacheId {
            if dirPaths == nil {
                let dp = DirPaths.get(index)
                dirPaths = dp
                dpBytes = dp.bytes.withUnsafeBufferPointer { $0.baseAddress }
                dpOff = dp.off.withUnsafeBufferPointer { $0.baseAddress }
                dpLen = dp.len.withUnsafeBufferPointer { $0.baseAddress }
            }
            guard let dpOff, let dpLen, let dpBytes else { return foldName(id) }
            let o = Int(dpOff[Int(p)]), l = Int(dpLen[Int(p)])
            guard o >= 0, l > 0 else { return foldName(id) }
            ensure(l + 2)
            buf.update(from: dpBytes + o, count: l)
            pathLen = l
            if buf[pathLen - 1] != UInt8(ascii: "/") { buf[pathLen] = UInt8(ascii: "/"); pathLen += 1 }
            pathCacheId = p
        }
        let name = foldName(id)
        ensure(pathLen + name.count)
        (buf + pathLen).update(from: name.baseAddress!, count: name.count)
        return UnsafeBufferPointer(start: buf, count: pathLen + name.count)
    }
}

/// Compiled query: a tree of matcher nodes (classes avoid enum payload copies
/// and reference counting in the per-entry hot loop).
class Node {
    func matches(_ id: Int32, _ ctx: EvalContext) -> Bool { true }
}

final class Program {
    let root: Node
    init(node: QueryNode, index: FileIndex, warnings: inout [String]) {
        root = Program.compile(node, index, &warnings)
    }
    @inline(__always) func matches(_ id: Int32, _ ctx: EvalContext) -> Bool { root.matches(id, ctx) }

    static func compile(_ n: QueryNode, _ index: FileIndex, _ w: inout [String]) -> Node {
        switch n {
        case .all: return Node()
        case .and(let xs): return AndNode(xs.map { compile($0, index, &w) })
        case .or(let xs): return OrNode(xs.map { compile($0, index, &w) })
        case .not(let x): return NotNode(compile(x, index, &w))
        case .ext(let s): return ExtNode(s)
        case .size(let c, let a, let b): return NumNode(c, a, b, size: true)
        case .modified(let c, let a, let b): return NumNode(c, a, b, size: false)
        case .kind(let f): return KindNode(folder: f, nil)
        case .parent(let p):
            if let id = index.dirByPath[p] { return ParentNode(id) }
            w.append("Folder \(p) is not in the index")
            return NotNode(Node())
        case .inFolder(let p):
            if let id = index.dirByPath[p] { return InFolderNode(id) }
            w.append("Folder \(p) is not in the index")
            return NotNode(Node())
        case .text(let t):
            var node: Node
            if t.regex {
                let re = try! NSRegularExpression(pattern: t.pattern, options: t.caseSensitive ? [] : [.caseInsensitive])
                node = RegexNode(re, path: t.matchPath)
            } else {
                let mode: TextNode.Mode = t.hasWildcards ? .glob : t.wholeName ? .equals : .substring
                node = TextNode(Array(FileIndex.fold(t.pattern).utf8), mode: mode, path: t.matchPath,
                                cs: t.caseSensitive ? t.pattern.precomposedStringWithCanonicalMapping : nil)
            }
            if t.onlyFiles { node = KindNode(folder: false, node) }
            if t.onlyFolders { node = KindNode(folder: true, node) }
            return node
        }
    }

    static func compare(_ v: Int64, _ c: Comparison, _ a: Int64, _ b: Int64, inclusiveUpper: Bool) -> Bool {
        switch c {
        case .eq: return v == a
        case .lt: return v < a
        case .le: return v <= a
        case .gt: return v > a
        case .ge: return v >= a
        case .range: return v >= a && (inclusiveUpper ? v <= b : v < b)
        }
    }

    @inline(__always) static func contains(_ hay: UnsafeBufferPointer<UInt8>, _ needle: UnsafeBufferPointer<UInt8>) -> Bool {
        if needle.isEmpty { return true }
        if needle.count > hay.count { return false }
        return memmem(hay.baseAddress!, hay.count, needle.baseAddress!, needle.count) != nil
    }

    /// Whole-string glob with '*' and '?' ('?' consumes one UTF-8 scalar).
    /// Iterative with a single backtrack point: O(n*m) worst case, never exponential.
    static func glob(_ s: UnsafeBufferPointer<UInt8>, _ p: UnsafeBufferPointer<UInt8>) -> Bool {
        let star = UInt8(ascii: "*"), q = UInt8(ascii: "?")
        var si = 0, pi = 0, starP = -1, starS = 0
        @inline(__always) func scalarLen(_ i: Int) -> Int {
            var j = i + 1
            while j < s.count && s[j] & 0xC0 == 0x80 { j += 1 }
            return j - i
        }
        while si < s.count {
            if pi < p.count && p[pi] == q { si += scalarLen(si); pi += 1 }
            else if pi < p.count && p[pi] == star { starP = pi; starS = si; pi += 1 }
            else if pi < p.count && p[pi] == s[si] { si += 1; pi += 1 }
            else if starP >= 0 { pi = starP + 1; starS += scalarLen(starS); si = starS }
            else { return false }
        }
        while pi < p.count && p[pi] == star { pi += 1 }
        return pi == p.count
    }

    static func subject(_ id: Int32, _ path: Bool, _ ctx: EvalContext) -> String {
        (path ? ctx.index.path(of: id) : ctx.index.name(of: id)).precomposedStringWithCanonicalMapping
    }
}

final class AndNode: Node {
    let xs: ContiguousArray<Node>
    init(_ xs: [Node]) { self.xs = ContiguousArray(xs) }
    override func matches(_ id: Int32, _ ctx: EvalContext) -> Bool {
        for i in 0..<xs.count where !xs[i].matches(id, ctx) { return false }
        return true
    }
}
final class OrNode: Node {
    let xs: ContiguousArray<Node>
    init(_ xs: [Node]) { self.xs = ContiguousArray(xs) }
    override func matches(_ id: Int32, _ ctx: EvalContext) -> Bool {
        for i in 0..<xs.count where xs[i].matches(id, ctx) { return true }
        return false
    }
}
final class NotNode: Node {
    let x: Node
    init(_ x: Node) { self.x = x }
    override func matches(_ id: Int32, _ ctx: EvalContext) -> Bool { !x.matches(id, ctx) }
}
final class KindNode: Node {
    let folder: Bool; let inner: Node?
    init(folder: Bool, _ inner: Node?) { self.folder = folder; self.inner = inner }
    override func matches(_ id: Int32, _ ctx: EvalContext) -> Bool {
        guard (ctx.flags(id) & EntryFlags.directory.rawValue != 0) == folder else { return false }
        return inner?.matches(id, ctx) ?? true
    }
}
final class ParentNode: Node {
    let p: Int32
    init(_ p: Int32) { self.p = p }
    override func matches(_ id: Int32, _ ctx: EvalContext) -> Bool { ctx.parentOf(id) == p }
}
final class InFolderNode: Node {
    let dir: Int32
    init(_ dir: Int32) { self.dir = dir }
    override func matches(_ id: Int32, _ ctx: EvalContext) -> Bool {
        var p = ctx.parentOf(id)
        while p >= 0 { if p == dir { return true }; p = ctx.parentOf(p) }
        return false
    }
}
final class NumNode: Node {
    let c: Comparison, a: Int64, b: Int64, isSize: Bool
    init(_ c: Comparison, _ a: Int64, _ b: Int64, size: Bool) { self.c = c; self.a = a; self.b = b; self.isSize = size }
    override func matches(_ id: Int32, _ ctx: EvalContext) -> Bool {
        if isSize {
            if ctx.flags(id) & EntryFlags.directory.rawValue != 0 { return false }
            return Program.compare(ctx.sizeOf(id), c, a, b, inclusiveUpper: true)
        }
        return Program.compare(ctx.mtimeOf(id), c, a, b, inclusiveUpper: false)
    }
}
final class ExtNode: Node {
    let exts: [[UInt8]]; let allowNone: Bool
    init(_ s: Set<String>) { exts = s.filter { !$0.isEmpty }.map { Array($0.utf8) }; allowNone = s.contains("") }
    override func matches(_ id: Int32, _ ctx: EvalContext) -> Bool {
        if ctx.flags(id) & EntryFlags.directory.rawValue != 0 { return false }
        let name = ctx.foldName(id)
        var dot = name.count - 1
        while dot > 0 && name[dot] != UInt8(ascii: ".") { dot -= 1 }
        if dot <= 0 { return allowNone }
        let n = name.count - dot - 1
        for e in exts where e.count == n {
            if e.withUnsafeBufferPointer({ memcmp($0.baseAddress!, name.baseAddress! + dot + 1, n) == 0 }) { return true }
        }
        return false
    }
}
final class TextNode: Node {
    enum Mode { case substring, equals, glob }
    let pat: [UInt8]; let mode: Mode; let path: Bool; let cs: String?
    init(_ pat: [UInt8], mode: Mode, path: Bool, cs: String?) { self.pat = pat; self.mode = mode; self.path = path; self.cs = cs }
    override func matches(_ id: Int32, _ ctx: EvalContext) -> Bool {
        let ok: Bool = pat.withUnsafeBufferPointer { p in
            let hay = path ? ctx.foldedPath(id) : ctx.foldName(id)
            switch mode {
            case .substring: return Program.contains(hay, p)
            case .equals: return hay.count == p.count && memcmp(hay.baseAddress!, p.baseAddress!, p.count) == 0
            case .glob: return Program.glob(hay, p)
            }
        }
        guard ok, let cs else { return ok }
        let subj = Program.subject(id, path, ctx)
        switch mode {
        case .substring: return subj.contains(cs)
        case .equals: return subj == cs
        case .glob: return Array(subj.utf8).withUnsafeBufferPointer { s in Array(cs.utf8).withUnsafeBufferPointer { Program.glob(s, $0) } }
        }
    }
}
final class RegexNode: Node {
    let re: NSRegularExpression; let path: Bool
    init(_ re: NSRegularExpression, path: Bool) { self.re = re; self.path = path }
    override func matches(_ id: Int32, _ ctx: EvalContext) -> Bool {
        if ctx.pastDeadline() { ctx.timedOut.set(); return false }
        let s = Program.subject(id, path, ctx)
        var found = false
        re.enumerateMatches(in: s, options: [.reportProgress], range: NSRange(location: 0, length: (s as NSString).length)) { m, _, stop in
            if m != nil { found = true; stop.pointee = true }
            else if ctx.pastDeadline() { ctx.timedOut.set(); stop.pointee = true }
        }
        return found
    }
}

extension QueryNode {
    static func usesPath(_ n: QueryNode) -> Bool {
        switch n {
        case .and(let xs), .or(let xs): return xs.contains(where: usesPath)
        case .not(let x): return usesPath(x)
        case .text(let t): return t.matchPath
        default: return false
        }
    }
}
