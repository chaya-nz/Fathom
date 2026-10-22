import Foundation

public enum IndexStoreError: Error, CustomStringConvertible {
    case badMagic, unsupportedVersion(UInt32), truncated, corrupt(String)
    public var description: String {
        switch self {
        case .badMagic: return "Not a Fathom index file"
        case .unsupportedVersion(let v): return "Index format \(v) is not supported; it will be rebuilt"
        case .truncated: return "Index file is truncated"
        case .corrupt(let s): return "Index file is corrupt: \(s)"
        }
    }
}

/// Binary on-disk format (little endian):
///   "FTHM" u32 version, u64 count, u64 lastEventId, u32 uuidCount, (str path, str uuid)*,
///   per entry: i32 parent, i64 size, i64 mtime, u8 flags, u16 nameLen, name bytes,
///   trailer "END!".
/// Deleted entries are dropped and parent ids are remapped on write. The file is
/// written to a temporary path and atomically renamed into place.
public enum IndexStore {
    static let magic: [UInt8] = Array("FTHM".utf8)
    static let trailer: [UInt8] = Array("END!".utf8)

    public static func save(_ index: FileIndex, to url: URL) throws {
        var out = Data()
        index.read {
            let n = index.parent.count
            var remap = [Int32](repeating: -1, count: n)
            var live: [Int] = []
            live.reserveCapacity(index.liveCount)
            for i in 0..<n where index.flags[i] & EntryFlags.deleted.rawValue == 0 {
                remap[i] = Int32(live.count); live.append(i)
            }
            out.reserveCapacity(live.count * 40 + index.nameBytes.count)
            out.append(contentsOf: magic)
            put(&out, FileIndex.formatVersion)
            put(&out, UInt64(live.count))
            put(&out, index.lastEventId)
            put(&out, UInt32(index.eventDBUUIDs.count))
            for (k, v) in index.eventDBUUIDs.sorted(by: { $0.key < $1.key }) { putStr(&out, k); putStr(&out, v) }
            for i in live {
                let p = index.parent[i]
                put(&out, p >= 0 ? remap[Int(p)] : -1)
                put(&out, index.size[i]); put(&out, index.mtime[i]); out.append(index.flags[i])
                let o = Int(index.nameOff[i]), l = Int(index.nameLen[i])
                put(&out, UInt16(l))
                index.nameBytes.withUnsafeBufferPointer { out.append(UnsafeBufferPointer(rebasing: $0[o..<o+l])) }
            }
            out.append(contentsOf: trailer)
        }
        // Owner-only permissions: the index lists filenames, possibly from
        // privacy-protected folders.
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        try out.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    public static func load(from url: URL) throws -> FileIndex {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        var r = Reader(data: data)
        guard try r.bytes(4) == magic else { throw IndexStoreError.badMagic }
        let version: UInt32 = try r.get()
        guard version == FileIndex.formatVersion else { throw IndexStoreError.unsupportedVersion(version) }
        let count: UInt64 = try r.get()
        guard count < 200_000_000 else { throw IndexStoreError.corrupt("count") }
        let index = FileIndex()
        index.write {
            index.lastEventId = (try? r.get()) ?? 0
        }
        let uuidCount: UInt32 = try r.get()
        for _ in 0..<uuidCount { let k = try r.str(); index.eventDBUUIDs[k] = try r.str() }
        try index.write {
            for i in 0..<Int(count) {
                let p: Int32 = try r.get()
                guard p < Int32(i) else { throw IndexStoreError.corrupt("parent order at \(i)") }
                let sz: Int64 = try r.get(), mt: Int64 = try r.get()
                let f = EntryFlags(rawValue: try r.byte())
                let l: UInt16 = try r.get()
                let name = String(decoding: try r.bytes(Int(l)), as: UTF8.self)
                if p < 0 {
                    let id = index.addRoot(path: name)
                    index.update(id, size: sz, mtime: mt, flags: f)
                } else {
                    let id = index.append(name: name, parent: p, size: sz, mtime: mt, flags: f)
                    if f.contains(.directory) { index.dirByPath[index.path(of: id)] = id }
                }
            }
        }
        guard try r.bytes(4) == trailer else { throw IndexStoreError.truncated }
        return index
    }

    // MARK: helpers
    static func put<T: FixedWidthInteger>(_ d: inout Data, _ v: T) {
        withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) }
    }
    static func putStr(_ d: inout Data, _ s: String) {
        let b = Array(s.utf8); put(&d, UInt32(b.count)); d.append(contentsOf: b)
    }
    struct Reader {
        let data: Data; var pos = 0
        init(data: Data) { self.data = data }
        mutating func bytes(_ n: Int) throws -> [UInt8] {
            guard n >= 0, pos + n <= data.count else { throw IndexStoreError.truncated }
            defer { pos += n }
            return [UInt8](data[data.startIndex + pos ..< data.startIndex + pos + n])
        }
        mutating func byte() throws -> UInt8 { try bytes(1)[0] }
        mutating func get<T: FixedWidthInteger>() throws -> T {
            let size = MemoryLayout<T>.size
            guard pos + size <= data.count else { throw IndexStoreError.truncated }
            var v: T = 0
            _ = withUnsafeMutableBytes(of: &v) { data.copyBytes(to: $0, from: data.startIndex + pos ..< data.startIndex + pos + size) }
            pos += size
            return T(littleEndian: v)
        }
        mutating func str() throws -> String {
            let n: UInt32 = try get()
            guard n < 1 << 20 else { throw IndexStoreError.corrupt("string length") }
            return String(decoding: try bytes(Int(n)), as: UTF8.self)
        }
    }
}
