import Foundation

public enum ConflictPolicy: Sendable { case keepBoth, skip, stop }
public enum TransferMode: Sendable { case copy, move }

public struct OpItemResult: Sendable {
    public enum Status: Sendable, Equatable { case done, skipped, failed(String), notAttempted }
    public var source: URL
    public var destination: URL?
    public var status: Status
}

public struct OpReport: Sendable {
    public var items: [OpItemResult] = []
    public var cancelled = false
    public var succeeded: Int { items.filter { $0.status == .done }.count }
    public var failed: [OpItemResult] { items.filter { if case .failed = $0.status { return true }; return false } }
    public var isCompleteSuccess: Bool { !cancelled && items.allSatisfy { $0.status == .done } }
    public var summary: String {
        let skipped = items.filter { $0.status == .skipped }.count
        let notDone = items.filter { $0.status == .notAttempted }.count
        var parts = ["\(succeeded) done"]
        if skipped > 0 { parts.append("\(skipped) skipped") }
        if !failed.isEmpty { parts.append("\(failed.count) failed") }
        if notDone > 0 { parts.append("\(notDone) not attempted") }
        if cancelled { parts.append("cancelled") }
        return parts.joined(separator: ", ")
    }
}

public enum FileOpError: Error, LocalizedError, Equatable {
    case invalidName(String), exists(String), intoItself(String), sameLocation(String)
    public var errorDescription: String? {
        switch self {
        case .invalidName(let n): return "“\(n)” is not a valid name. Names can't be empty, contain “/” or start with a dot unexpectedly."
        case .exists(let n): return "An item named “\(n)” already exists in this location."
        case .intoItself(let n): return "Can't move or copy “\(n)” into itself."
        case .sameLocation(let n): return "“\(n)” is already in this folder."
        }
    }
}

/// File operations that never overwrite, default to Trash and report every item.
public enum FileOps {
    static let fm = FileManager.default

    public static func validateName(_ name: String) throws {
        if name.isEmpty || name == "." || name == ".." || name.contains("/") || name.utf8.count > 255 || name.contains("\0") {
            throw FileOpError.invalidName(name)
        }
    }

    /// First free "name", "name 2", "name 3"… in `dir`. `suffix` like " copy" is inserted before numbering.
    public static func uniqueURL(in dir: URL, name: String, suffix: String = "") -> URL {
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        func make(_ n: Int) -> URL {
            var b = base + suffix
            if n > 1 { b += " \(n)" }
            return dir.appendingPathComponent(ext.isEmpty ? b : b + "." + ext)
        }
        var n = suffix.isEmpty ? 1 : 1
        var u = make(n)
        while exists(u) { n += 1; u = make(n) }
        return u
    }

    /// lstat-based existence (a dangling symlink counts as existing).
    public static func exists(_ url: URL) -> Bool {
        var st = stat(); return lstat(url.path, &st) == 0
    }

    // MARK: Single-item operations

    @discardableResult
    public static func rename(_ url: URL, to newName: String) throws -> URL {
        try validateName(newName)
        let dest = url.deletingLastPathComponent().appendingPathComponent(newName)
        if dest.path == url.path { return url }
        // Allow case-only renames on case-insensitive volumes.
        // Case-only rename on a case-insensitive volume: both paths resolve to the
        // same inode. On case-sensitive volumes they are different files, so
        // no-replace must still apply.
        var a = stat(), b = stat()
        let caseOnly = lstat(url.path, &a) == 0 && lstat(dest.path, &b) == 0 && a.st_dev == b.st_dev && a.st_ino == b.st_ino
        if !caseOnly && exists(dest) { throw FileOpError.exists(newName) }
        let code = caseOnly ? (Darwin.rename(url.path, dest.path) == 0 ? 0 : errno) : renameNoReplace(url.path, dest.path)
        if code != 0 {
            if code == EEXIST { throw FileOpError.exists(newName) }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSLocalizedDescriptionKey: "Couldn't rename “\(url.lastPathComponent)”: \(String(cString: strerror(code)))"])
        }
        return dest
    }

    /// Renames without replacing an existing item; returns 0 or an errno.
    /// RENAME_EXCL makes this atomic on APFS and Mac OS Extended. Some file systems (exFAT,
    /// FAT, some SMB/NFS shares) reject that flag with ENOTSUP. There the destination name is
    /// claimed atomically first, with an exclusive create of an empty placeholder of the
    /// same kind (O_EXCL file or mkdir), and the item is then renamed over that placeholder.
    /// Anything that appears at the name after the claim either fails to be created
    /// (EEXIST) or, for a folder, makes the final rename fail (ENOTEMPTY) and is left alone.
    /// Residual risk on those file systems: a program that opens our empty placeholder
    /// *file* without O_EXCL in that short window, and writes into it, loses what it wrote.
    /// On network shares, exclusive create is only as reliable as the server makes it.
    static func renameNoReplace(_ from: String, _ to: String) -> Int32 {
        if renamex_np(from, to, UInt32(RENAME_EXCL)) == 0 { return 0 }
        let code = errno
        guard code == ENOTSUP || code == EINVAL else { return code }
        var st = stat()
        guard lstat(from, &st) == 0 else { return errno }
        let isDir = st.st_mode & S_IFMT == S_IFDIR
        if isDir {
            guard mkdir(to, 0o700) == 0 else { return errno }
        } else {
            let fd = open(to, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
            guard fd >= 0 else { return errno }
            close(fd)
        }
        var claimed = stat()
        lstat(to, &claimed)
        renameFallbackHook?(to)
        if Darwin.rename(from, to) == 0 { return 0 }
        let err = errno
        // Remove the placeholder only if it's still ours and still empty.
        var now = stat()
        if lstat(to, &now) == 0, now.st_dev == claimed.st_dev, now.st_ino == claimed.st_ino {
            if isDir { rmdir(to) } else if now.st_size == 0 { unlink(to) }
        }
        return err
    }

    /// Tests only: runs between claiming the name and the rename in the non-APFS fallback.
    static var renameFallbackHook: ((String) -> Void)?

    public static func newFolder(in dir: URL, name: String = "untitled folder") throws -> URL {
        let u = uniqueURL(in: dir, name: name)
        try fm.createDirectory(at: u, withIntermediateDirectories: false)
        return u
    }

    /// Creates a new file with a unique name ("New Text Document.txt", "… 2.txt").
    /// Uses O_EXCL so an existing file is never truncated.
    public static func newFile(in dir: URL, name: String, contents: Data = Data()) throws -> URL {
        try validateName(name)
        for _ in 0..<5 {
            let u = uniqueURL(in: dir, name: name)
            let fd = open(u.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644)
            if fd < 0 {
                if errno == EEXIST { continue }   // lost a race; pick the next name
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "Couldn't create “\(u.lastPathComponent)”: \(String(cString: strerror(errno)))"])
            }
            let ok = contents.withUnsafeBytes { b in b.count == 0 || write(fd, b.baseAddress!, b.count) == b.count }
            close(fd)
            if !ok { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO), userInfo: [NSLocalizedDescriptionKey: "Couldn't write “\(u.lastPathComponent)”"]) }
            return u
        }
        throw FileOpError.exists(name)
    }

    /// Moves items to the Trash. Returns per-item results with the URL in the Trash
    /// (needed for undo); never deletes permanently.
    public static func trash(_ urls: [URL]) -> OpReport {
        var rep = OpReport()
        for u in urls {
            var resulting: NSURL?
            do {
                try fm.trashItem(at: u, resultingItemURL: &resulting)
                rep.items.append(.init(source: u, destination: resulting as URL?, status: .done))
            } catch {
                rep.items.append(.init(source: u, destination: nil, status: .failed(error.localizedDescription)))
            }
        }
        return rep
    }

    /// Puts trashed items back to where they were, if that location is free.
    public static func restoreFromTrash(_ items: [OpItemResult]) -> OpReport {
        var rep = OpReport()
        for it in items {
            guard let t = it.destination else { continue }
            if exists(it.source) {
                rep.items.append(.init(source: t, destination: it.source, status: .failed(FileOpError.exists(it.source.lastPathComponent).localizedDescription)))
                continue
            }
            do { try fm.moveItem(at: t, to: it.source); rep.items.append(.init(source: t, destination: it.source, status: .done)) }
            catch { rep.items.append(.init(source: t, destination: it.source, status: .failed(error.localizedDescription))) }
        }
        return rep
    }

    public static func duplicate(_ urls: [URL]) -> OpReport {
        var rep = OpReport()
        for u in urls {
            let dest = uniqueURL(in: u.deletingLastPathComponent(), name: u.lastPathComponent, suffix: " copy")
            do { try fm.copyItem(at: u, to: dest); rep.items.append(.init(source: u, destination: dest, status: .done)) }
            catch { rep.items.append(.init(source: u, destination: dest, status: .failed(error.localizedDescription))) }
        }
        return rep
    }

    static func volumeId(_ url: URL) -> AnyHashable? {
        (try? url.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? AnyHashable
    }

    /// Copies or moves `sources` into `destDir`.
    /// - Never overwrites: conflicts follow `conflict` (keep both / skip / stop).
    /// - Cross-volume moves copy first and delete the source only after the copy succeeded.
    /// - `FileManager.copyItem` preserves metadata it supports (xattrs, ACLs, dates) and clones on APFS.
    public static func transfer(_ sources: [URL], to destDir: URL, mode: TransferMode, conflict: ConflictPolicy,
                                cancel: CancelToken? = nil, progress: ((Int, Int) -> Void)? = nil) -> OpReport {
        var rep = OpReport()
        let destVol = volumeId(destDir)
        let destPath = destDir.standardizedFileURL.resolvingSymlinksInPath().path
        for (i, src) in sources.enumerated() {
            if cancel?.isCancelled == true {
                rep.cancelled = true
                for s in sources[i...] { rep.items.append(.init(source: s, destination: nil, status: .notAttempted)) }
                break
            }
            progress?(i, sources.count)
            let srcPath = src.standardizedFileURL.resolvingSymlinksInPath().path
            if destPath == srcPath || destPath.hasPrefix(srcPath + "/") {
                rep.items.append(.init(source: src, destination: nil, status: .failed(FileOpError.intoItself(src.lastPathComponent).localizedDescription))); continue
            }
            if mode == .move && src.deletingLastPathComponent().standardizedFileURL.path == destDir.standardizedFileURL.path {
                // Already where it was asked to go: nothing to do, and nothing to warn about.
                rep.items.append(.init(source: src, destination: src, status: .done)); continue
            }
            var dest = destDir.appendingPathComponent(src.lastPathComponent)
            if exists(dest) {
                switch conflict {
                case .skip: rep.items.append(.init(source: src, destination: dest, status: .skipped)); continue
                case .stop:
                    rep.cancelled = true
                    rep.items.append(.init(source: src, destination: dest, status: .failed(FileOpError.exists(dest.lastPathComponent).localizedDescription)))
                    for s in sources[(i + 1)...] { rep.items.append(.init(source: s, destination: nil, status: .notAttempted)) }
                    return rep
                case .keepBoth: dest = uniqueURL(in: destDir, name: src.lastPathComponent)
                }
            }
            do {
                if mode == .copy {
                    try copyExclusive(src, to: dest)
                } else if volumeId(src) == destVol && destVol != nil {
                    // Same volume: atomic rename that refuses to overwrite.
                    let code = renameNoReplace(src.path, dest.path)
                    if code != 0 {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(code))])
                    }
                } else {
                    try copyExclusive(src, to: dest)
                    do { try fm.removeItem(at: src) }
                    catch {
                        rep.items.append(.init(source: src, destination: dest, status: .failed("Copied, but the original couldn't be removed: \(error.localizedDescription)")))
                        continue
                    }
                }
                rep.items.append(.init(source: src, destination: dest, status: .done))
            } catch {
                // copyExclusive cleans up its own temporary copy; `dest` is never removed here
                // because it may belong to someone else.
                rep.items.append(.init(source: src, destination: dest, status: .failed(error.localizedDescription)))
            }
        }
        progress?(sources.count, sources.count)
        return rep
    }

    /// Copies to a private temporary name in the destination folder, then renames it
    /// into place refusing to overwrite. On any failure only the temporary is removed,
    /// so an item that appears at `dest` meanwhile is never touched.
    static func copyExclusive(_ src: URL, to dest: URL) throws {
        let tmp = dest.deletingLastPathComponent().appendingPathComponent(".fathom-copy-\(UUID().uuidString)")
        do {
            try fm.copyItem(at: src, to: tmp)
        } catch {
            if exists(tmp) { try? fm.removeItem(at: tmp) }
            throw error
        }
        let code = renameNoReplace(tmp.path, dest.path)
        if code != 0 {
            try? fm.removeItem(at: tmp)
            if code == EEXIST { throw FileOpError.exists(dest.lastPathComponent) }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSLocalizedDescriptionKey: String(cString: strerror(code))])
        }
    }

    // MARK: Batch rename

    public struct RenameRule: Sendable, Equatable {
        public var find = ""
        public var replace = ""
        public var caseSensitive = false
        public var prefix = ""
        public var suffix = ""           // before the extension
        public var numbering = false
        public var startNumber = 1
        public var digits = 2
        public init() {}
    }

    public struct RenamePlanItem: Sendable, Equatable {
        public var source: URL
        public var newName: String
        public var problem: String?
        public var changes: Bool { newName != source.lastPathComponent }
    }

    public static func planRename(_ urls: [URL], rule: RenameRule) -> [RenamePlanItem] {
        var plan: [RenamePlanItem] = []
        for (k, u) in urls.enumerated() {
            let name = u.lastPathComponent
            let ext = (name as NSString).pathExtension
            var base = ext.isEmpty ? name : (name as NSString).deletingPathExtension
            if !rule.find.isEmpty {
                base = base.replacingOccurrences(of: rule.find, with: rule.replace, options: rule.caseSensitive ? [] : [.caseInsensitive])
            }
            base = rule.prefix + base + rule.suffix
            if rule.numbering {
                let n = String(rule.startNumber + k)
                base += " " + String(repeating: "0", count: max(0, rule.digits - n.count)) + n
            }
            plan.append(.init(source: u, newName: ext.isEmpty ? base : base + "." + ext, problem: nil))
        }
        // Validate: names, duplicates within the batch, collisions with existing items.
        // Keys are lowercased so the check is safe on case-insensitive volumes, but the
        // existence check uses the real path so it also works on case-sensitive ones.
        var sourceIndex: [String: Int] = [:]
        for (k, p) in plan.enumerated() { sourceIndex[p.source.path.lowercased()] = k }
        var seen: [String: Int] = [:]
        for i in plan.indices {
            let p = plan[i]
            if (try? validateName(p.newName)) == nil { plan[i].problem = "Invalid name"; continue }
            let destURL = p.source.deletingLastPathComponent().appendingPathComponent(p.newName)
            let key = destURL.path.lowercased()
            if let j = seen[key] { plan[i].problem = "Duplicate of row \(j + 1)"; continue }
            seen[key] = i
            guard p.changes, key != p.source.path.lowercased(), exists(destURL) else { continue }
            // The name is free only if the item holding it is in this batch and is itself being renamed away.
            if let j = sourceIndex[key], plan[j].changes { continue }
            plan[i].problem = "An item with this name already exists"
        }
        return plan
    }

    /// Applies a plan with no problems. Uses temporary names first so swaps (a→b, b→a) work.
    public static func applyRename(_ plan: [RenamePlanItem]) -> OpReport {
        var rep = OpReport()
        guard plan.allSatisfy({ $0.problem == nil }) else {
            rep.items = plan.map { .init(source: $0.source, destination: nil, status: .notAttempted) }
            rep.cancelled = true
            return rep
        }
        let todo = plan.filter { $0.changes }
        var temps: [(RenamePlanItem, URL)] = []
        for p in todo {
            let tmp = p.source.deletingLastPathComponent().appendingPathComponent(".fathom-rename-\(UUID().uuidString)")
            let code = renameNoReplace(p.source.path, tmp.path)
            if code == 0 { temps.append((p, tmp)) }
            else { rep.items.append(.init(source: p.source, destination: nil, status: .failed(String(cString: strerror(code))))) }
        }
        for (p, tmp) in temps {
            let dest = p.source.deletingLastPathComponent().appendingPathComponent(p.newName)
            let code = renameNoReplace(tmp.path, dest.path)
            if code == 0 {
                rep.items.append(.init(source: p.source, destination: dest, status: .done))
            } else {
                let err = String(cString: strerror(code))
                _ = renameNoReplace(tmp.path, p.source.path)   // put it back
                rep.items.append(.init(source: p.source, destination: dest, status: .failed(err)))
            }
        }
        return rep
    }
}
