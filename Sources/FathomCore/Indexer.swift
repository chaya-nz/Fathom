import Foundation
import Darwin

struct Errno: Error { var code: Int32 }

/// One raw directory entry read from disk.
struct RawEntry {
    var name: String
    var isDir: Bool
    var isSymlink: Bool
    var size: Int64
    var mtime: Int64
    var hidden: Bool
    var dev: Int32
}

public struct IndexerOptions: Sendable {
    /// Package directories (.app, .photoslibrary, …) are indexed as single items by default.
    public var descendIntoPackages = false
    public init(descendIntoPackages: Bool = false) { self.descendIntoPackages = descendIntoPackages }
}

public struct IndexerProgress: Sendable {
    public var directoriesListed = 0
    public var unreadableDirectories = 0
    public var pendingDirectories = 0
}

/// Walks directories and reconciles them against the index. The same code
/// path handles the initial scan (every child is new), FSEvents updates and
/// recovery rescans (diff against what is already indexed), so all three are
/// consistent by construction.
///
/// Rules: never follows symlinks, never crosses onto another device from a root,
/// never materialises dataless (cloud placeholder) files or directories.
public final class Indexer: @unchecked Sendable {
    public let index: FileIndex
    public var options: IndexerOptions
    private let stateLock = NSLock()
    private var _progress = IndexerProgress()
    /// Folders not to read for now: a scan skips them, so it can't keep a drive busy during eject.
    private var _paused: Set<String> = []
    public func setPaused(_ paths: Set<String>, _ on: Bool) {
        stateLock.lock(); defer { stateLock.unlock() }
        if on { _paused.formUnion(paths) } else { _paused.subtract(paths) }
    }
    private func isPaused(_ path: String) -> Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return _paused.contains { path == $0 || path.hasPrefix($0 + "/") }
    }
    public var progress: IndexerProgress { stateLock.lock(); defer { stateLock.unlock() }; return _progress }

    static let packageExtensions: Set<String> = [
        "app", "bundle", "framework", "plugin", "kext", "photoslibrary", "musiclibrary", "tvlibrary",
        "xcodeproj", "xcworkspace", "xcarchive", "rtfd", "pages", "numbers", "key", "playground",
        "lproj", "pkg", "mpkg", "imovielibrary", "fcpbundle", "logicx", "band", "sparsebundle", "xpc", "appex",
    ]

    public init(index: FileIndex, options: IndexerOptions = .init()) {
        self.index = index
        self.options = options
    }

    /// Adds a root (if new) and reconciles it recursively.
    public func addRootAndScan(_ path: String, cancel: CancelToken? = nil) {
        let p = Indexer.normalize(path)
        _ = index.write { index.addRoot(path: p) }
        reconcile(path: p, recursive: true, cancel: cancel)
    }

    public static func normalize(_ path: String) -> String {
        var p = (path as NSString).standardizingPath
        if p.count > 1 && p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// Reconciles the directory at `path` with disk. If it is not indexed, the
    /// nearest indexed ancestor is reconciled instead. If it no longer exists on
    /// disk, it is removed and its parent is reconciled.
    public func reconcile(path rawPath: String, recursive: Bool, cancel: CancelToken? = nil) {
        var path = Indexer.normalize(rawPath)
        // Find the nearest indexed directory at or above `path`, inside a root.
        var target: Int32? = index.directoryId(forPath: path)
        let forceRecursive = recursive
        while target == nil {
            let up = (path as NSString).deletingLastPathComponent
            if up == path || up.isEmpty { return }      // outside every root
            path = up
            // New children of the ancestor are always visited, so no forced recursion.
            target = index.directoryId(forPath: path)
        }
        var queue: [(Int32, String)] = [(target!, path)]
        while let (dir, dirPath) = queue.popLast() {
            if cancel?.isCancelled == true { return }
            if isPaused(dirPath) { continue }
            stateLock.lock(); _progress.pendingDirectories = queue.count; stateLock.unlock()
            let newDirs = reconcileOne(dir: dir, path: dirPath, recurseAll: forceRecursive)
            queue.append(contentsOf: newDirs)
        }
        stateLock.lock(); _progress.pendingDirectories = 0; stateLock.unlock()
    }

    /// Lists one directory and applies the diff. Returns child directories to visit:
    /// all of them when `recurseAll`, otherwise only newly discovered ones.
    private func reconcileOne(dir: Int32, path: String, recurseAll: Bool) -> [(Int32, String)] {
        let listing = Indexer.list(path)
        stateLock.lock(); _progress.directoriesListed += 1; stateLock.unlock()

        return index.write { () -> [(Int32, String)] in
            if index.isDeleted(dir) { return [] }
            let isRoot = index.parentId(dir) < 0
            switch listing {
            case .failure(let err):
                if err.code == ENOENT || err.code == ENOTDIR {
                    if isRoot {
                        // Root missing (e.g. volume unplugged): keep entries, the
                        // UI reports the root as offline.
                        return []
                    }
                    let parent = index.parentId(dir)
                    let parentPath = index.path(of: parent)
                    index.remove(dir)
                    return [(parent, parentPath)]
                }
                var f = index.entryFlags(dir); f.insert(.unreadable)
                index.update(dir, size: 0, mtime: index.modified(dir), flags: f)
                stateLock.lock(); _progress.unreadableDirectories += 1; stateLock.unlock()
                return []
            case .success(let (entries, dirDev)):
                var df = index.entryFlags(dir); df.remove(.unreadable)
                index.update(dir, size: 0, mtime: index.modified(dir), flags: df)

                var existing: [String: Int32] = [:]
                for c in index.children[dir] ?? [] { existing[index.name(of: c)] = c }
                var visit: [(Int32, String)] = []
                let sep = path.hasSuffix("/") ? "" : "/"
                for e in entries {
                    // Do not cross onto another volume (mount points, /Volumes under /).
                    if e.isDir && e.dev != dirDev { continue }
                    var f: EntryFlags = []
                    if e.isDir { f.insert(.directory) }
                    if e.isSymlink { f.insert(.symlink) }
                    if e.hidden { f.insert(.hidden) }
                    let isPackage = e.isDir && Indexer.packageExtensions.contains((e.name as NSString).pathExtension.lowercased())
                    if isPackage { f.insert(.package) }
                    let childPath = path + sep + e.name
                    if let id = existing.removeValue(forKey: e.name) {
                        if index.isDirectory(id) != e.isDir {
                            index.remove(id)
                        } else {
                            // Preserve the unreadable bit until the directory is listed again.
                            if index.entryFlags(id).contains(.unreadable) { f.insert(.unreadable) }
                            index.update(id, size: e.size, mtime: e.mtime, flags: f)
                            // Package contents indexed earlier go away when that option is off.
                            if isPackage && !options.descendIntoPackages, let kids = index.children[id], !kids.isEmpty {
                                for k in kids { index.remove(k) }
                            }
                            if e.isDir && recurseAll && (!isPackage || options.descendIntoPackages) { visit.append((id, childPath)) }
                            continue
                        }
                    }
                    let id = index.append(name: e.name, parent: dir, size: e.isDir ? 0 : e.size, mtime: e.mtime, flags: f)
                    if e.isDir {
                        index.dirByPath[childPath] = id
                        if !isPackage || options.descendIntoPackages { visit.append((id, childPath)) }
                    }
                }
                for (_, gone) in existing { index.remove(gone) }
                return visit
            }
        }
    }

    /// Lists a directory without following symlinks and without materialising
    /// dataless cloud files. Returns entries and the directory's device id.
    static func list(_ path: String) -> Result<([RawEntry], Int32), Errno> {
        Indexer.preventMaterialization()
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if fd < 0 { return .failure(Errno(code: errno)) }
        var dst = stat()
        if fstat(fd, &dst) != 0 { let e = errno; close(fd); return .failure(Errno(code: e)) }
        guard let dirp = fdopendir(fd) else { let e = errno; close(fd); return .failure(Errno(code: e)) }
        defer { closedir(dirp) }
        var out: [RawEntry] = []
        while let ent = readdir(dirp) {
            let name: String = withUnsafePointer(to: &ent.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(ent.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name == "." || name == ".." { continue }
            var st = stat()
            if fstatat(dirfd(dirp), name, &st, AT_SYMLINK_NOFOLLOW) != 0 { continue }
            let mode = st.st_mode & S_IFMT
            out.append(RawEntry(
                name: name,
                isDir: mode == S_IFDIR,
                isSymlink: mode == S_IFLNK,
                size: Int64(st.st_size),
                mtime: Int64(st.st_mtimespec.tv_sec),
                hidden: name.hasPrefix(".") || (st.st_flags & UInt32(UF_HIDDEN)) != 0,
                dev: st.st_dev))
        }
        return .success((out, dst.st_dev))
    }

    /// Ask the kernel not to download dataless (iCloud/File Provider) items on
    /// this thread; stat and readdir then operate on the placeholder metadata.
    static func preventMaterialization() {
        _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
    }
}

/// Cooperative cancellation flag shared between a caller and background work.
public final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    public init() {}
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    public func cancel() { lock.lock(); cancelled = true; lock.unlock() }
}
