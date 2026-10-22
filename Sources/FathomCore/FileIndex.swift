import Foundation

/// Per-entry flags stored in one byte.
public struct EntryFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let directory = EntryFlags(rawValue: 1 << 0)
    public static let deleted   = EntryFlags(rawValue: 1 << 1)
    public static let symlink   = EntryFlags(rawValue: 1 << 2)
    public static let hidden    = EntryFlags(rawValue: 1 << 3)
    public static let package   = EntryFlags(rawValue: 1 << 4)
    /// Directory whose contents could not be listed (permission, dataless, I/O error).
    public static let unreadable = EntryFlags(rawValue: 1 << 5)
}

/// A filename index stored as struct-of-arrays so a search can stream over
/// contiguous memory. Entry ids are stable for the lifetime of the process;
/// deletions are tombstoned and compacted only when the index is written to disk.
///
/// Thread-safety: all reads go through `read {}` and all mutation through
/// `write {}`; these take a pthread read/write lock.
public final class FileIndex: @unchecked Sendable {
    public static let formatVersion: UInt32 = 2

    private var lock = pthread_rwlock_t()

    // Name storage. `nameBytes` holds the on-disk UTF-8 name; `foldBytes` holds the
    // case-folded, NFC-normalised form used for case-insensitive matching.
    var nameBytes: [UInt8] = []
    var foldBytes: [UInt8] = []
    var nameOff: [UInt32] = []
    var nameLen: [UInt16] = []
    var foldOff: [UInt32] = []
    var foldLen: [UInt16] = []
    var parent: [Int32] = []
    var size: [Int64] = []
    var mtime: [Int64] = []
    var flags: [UInt8] = []

    /// Directory id -> child ids. Rebuilt on load.
    var children: [Int32: [Int32]] = [:]
    /// Absolute directory path -> id. Rebuilt on load.
    var dirByPath: [String: Int32] = [:]

    public private(set) var roots: [Int32] = []
    /// Last FSEvents event id applied, persisted so missed changes replay at launch.
    public var lastEventId: UInt64 = 0
    /// FSEvents database UUID per root path; a mismatch means history is unusable.
    public var eventDBUUIDs: [String: String] = [:]

    public private(set) var liveCount = 0
    /// Bumped on every mutation; lets the UI know results may be stale.
    public private(set) var generation: UInt64 = 0

    // Name-sorted permutation of ids `0..<sortedCoverage`. Ids appended later are
    // searched separately and merged, until the permutation is rebuilt.
    var sortedByName: [Int32] = []
    var sortedCoverage: Int = 0

    public init() { pthread_rwlock_init(&lock, nil) }
    deinit { pthread_rwlock_destroy(&lock) }

    @inline(__always) public func read<T>(_ body: () throws -> T) rethrows -> T {
        pthread_rwlock_rdlock(&lock); defer { pthread_rwlock_unlock(&lock) }
        return try body()
    }
    @inline(__always) public func write<T>(_ body: () throws -> T) rethrows -> T {
        pthread_rwlock_wrlock(&lock); defer { pthread_rwlock_unlock(&lock) }
        return try body()
    }

    public var count: Int { parent.count }

    // MARK: - Folding

    /// Case-insensitive comparison form: NFC + lowercase. Used for both the index
    /// and query terms so composed/decomposed spellings compare equal.
    public static func fold(_ s: String) -> String {
        s.precomposedStringWithCanonicalMapping.lowercased()
    }

    // MARK: - Mutation (call inside `write {}`)

    @discardableResult
    func append(name: String, parent p: Int32, size sz: Int64, mtime mt: Int64, flags f: EntryFlags) -> Int32 {
        let id = Int32(parent.count)
        var n = Array(name.utf8)
        if n.count > Int(UInt16.max) { n = Array(n.prefix(Int(UInt16.max))) }
        nameOff.append(UInt32(nameBytes.count)); nameLen.append(UInt16(n.count)); nameBytes.append(contentsOf: n)
        var fo = Array(FileIndex.fold(name).utf8)
        if fo.count > Int(UInt16.max) { fo = Array(fo.prefix(Int(UInt16.max))) }
        foldOff.append(UInt32(foldBytes.count)); foldLen.append(UInt16(fo.count)); foldBytes.append(contentsOf: fo)
        parent.append(p); size.append(sz); mtime.append(mt); flags.append(f.rawValue)
        if p >= 0 { children[p, default: []].append(id) }
        liveCount += 1
        generation &+= 1
        return id
    }

    func addRoot(path: String) -> Int32 {
        if let existing = dirByPath[path] { return existing }
        var st = stat()
        let mt = lstat(path, &st) == 0 ? Int64(st.st_mtimespec.tv_sec) : 0
        let id = append(name: path, parent: -1, size: 0, mtime: mt, flags: .directory)
        roots.append(id)
        dirByPath[path] = id
        return id
    }

    func update(_ id: Int32, size sz: Int64, mtime mt: Int64, flags f: EntryFlags) {
        let i = Int(id)
        if size[i] != sz || mtime[i] != mt || flags[i] != f.rawValue {
            size[i] = sz; mtime[i] = mt; flags[i] = f.rawValue
            generation &+= 1
        }
    }

    /// Tombstones `id` and its whole subtree.
    func remove(_ id: Int32) {
        let p = parent[Int(id)]
        if p >= 0, var c = children[p], let k = c.firstIndex(of: id) {
            c.remove(at: k); children[p] = c
        }
        var stack = [id]
        while let cur = stack.popLast() {
            let i = Int(cur)
            if flags[i] & EntryFlags.deleted.rawValue != 0 { continue }
            if flags[i] & EntryFlags.directory.rawValue != 0 {
                dirByPath.removeValue(forKey: path(of: cur))
                if let c = children.removeValue(forKey: cur) { stack.append(contentsOf: c) }
            }
            flags[i] |= EntryFlags.deleted.rawValue
            liveCount -= 1
        }
        roots.removeAll { $0 == id }
        generation &+= 1
    }

    public func removeRoot(path: String) {
        write { if let id = dirByPath[path], roots.contains(id) { remove(id) } }
    }

    // MARK: - Accessors (call inside `read {}` or `write {}`)

    public func name(of id: Int32) -> String {
        let i = Int(id)
        let o = Int(nameOff[i]), l = Int(nameLen[i])
        return nameBytes.withUnsafeBufferPointer { String(decoding: UnsafeBufferPointer(rebasing: $0[o..<o+l]), as: UTF8.self) }
    }
    public func entryFlags(_ id: Int32) -> EntryFlags { EntryFlags(rawValue: flags[Int(id)]) }
    public func isDirectory(_ id: Int32) -> Bool { flags[Int(id)] & EntryFlags.directory.rawValue != 0 }
    public func isDeleted(_ id: Int32) -> Bool { flags[Int(id)] & EntryFlags.deleted.rawValue != 0 }
    public func fileSize(_ id: Int32) -> Int64 { size[Int(id)] }
    public func modified(_ id: Int32) -> Int64 { mtime[Int(id)] }
    public func parentId(_ id: Int32) -> Int32 { parent[Int(id)] }

    /// Absolute path. Roots store their absolute path as their name.
    public func path(of id: Int32) -> String {
        var parts: [String] = []
        var cur = id
        while cur >= 0 {
            parts.append(name(of: cur))
            cur = parent[Int(cur)]
        }
        guard let root = parts.popLast() else { return "" }
        if parts.isEmpty { return root }
        let sep = root.hasSuffix("/") ? "" : "/"
        return root + sep + parts.reversed().joined(separator: "/")
    }

    public func parentPath(of id: Int32) -> String {
        let p = parent[Int(id)]
        return p >= 0 ? path(of: p) : (path(of: id) as NSString).deletingLastPathComponent
    }

    public func rootPaths() -> [String] { read { roots.map { name(of: $0) } } }

    public func directoryId(forPath path: String) -> Int32? { read { dirByPath[path] } }

    public func childIds(of dir: Int32) -> [Int32] { read { children[dir] ?? [] } }

    /// All live ids. Mostly for tests.
    public func allLiveIds() -> [Int32] {
        read { (0..<Int32(parent.count)).filter { flags[Int($0)] & EntryFlags.deleted.rawValue == 0 } }
    }

    /// Ids whose path equals `path`, if indexed.
    public func id(forPath path: String) -> Int32? {
        read {
            if let d = dirByPath[path] { return d }
            let parentPath = (path as NSString).deletingLastPathComponent
            let leaf = (path as NSString).lastPathComponent
            guard let p = dirByPath[parentPath] else { return nil }
            return children[p]?.first { name(of: $0) == leaf }
        }
    }

    // MARK: - Name-sorted permutation

    /// Rebuilds the name-sorted permutation. Copies the fold store under the read
    /// lock, sorts outside any lock, then installs under the write lock.
    public func rebuildSortedOrder() {
        let (fb, fo, fl, n): ([UInt8], [UInt32], [UInt16], Int) = read { (foldBytes, foldOff, foldLen, parent.count) }
        var ids = Array(0..<Int32(n))
        fb.withUnsafeBufferPointer { b in
            let base = b.baseAddress!
            ids.sort { a, c in
                let ia = Int(a), ic = Int(c)
                let la = Int(fl[ia]), lc = Int(fl[ic])
                let r = memcmp(base + Int(fo[ia]), base + Int(fo[ic]), min(la, lc))
                if r != 0 { return r < 0 }
                if la != lc { return la < lc }
                return a < c
            }
        }
        write {
            // Ids appended after the snapshot remain in the unsorted tail.
            sortedByName = ids
            sortedCoverage = n
        }
    }

    public var needsSortRebuild: Bool { read { sortedCoverage < parent.count } }

    /// Byte-wise comparison of folded names; used to merge the unsorted tail.
    func foldLess(_ a: Int32, _ b: Int32) -> Bool {
        let ia = Int(a), ib = Int(b)
        let la = Int(foldLen[ia]), lb = Int(foldLen[ib])
        let r = foldBytes.withUnsafeBufferPointer { p in
            memcmp(p.baseAddress! + Int(foldOff[ia]), p.baseAddress! + Int(foldOff[ib]), min(la, lb))
        }
        if r != 0 { return r < 0 }
        if la != lb { return la < lb }
        return a < b
    }
}
