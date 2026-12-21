import AppKit
import SwiftUI
import FathomCore

struct RowInfo {
    var path: String
    var name: String
    var parentPath: String
    var isDir: Bool
    var isPackage: Bool
    var size: Int64
    var mtime: Int64
    var exists: Bool
    var url: URL { URL(fileURLWithPath: path) }
    var ext: String { (name as NSString).pathExtension }
}

/// Rows backing the table. Index results are not materialised: rows are read
/// from the index on demand, so a million results costs only the id array.
protocol RowSource: AnyObject {
    var count: Int { get }
    func row(_ i: Int) -> RowInfo
    func position(ofPath path: String) -> Int?
}

final class IndexRows: RowSource {
    let ids: [Int32]; let index: FileIndex
    init(ids: [Int32], index: FileIndex) { self.ids = ids; self.index = index }
    var count: Int { ids.count }
    func row(_ i: Int) -> RowInfo {
        let id = ids[i]
        return index.read {
            let f = index.entryFlags(id)
            let name = index.name(of: id)
            return RowInfo(path: index.path(of: id), name: name, parentPath: index.parentPath(of: id),
                           isDir: f.contains(.directory), isPackage: f.contains(.package),
                           size: index.fileSize(id), mtime: index.modified(id), exists: !f.contains(.deleted))
        }
    }
    func position(ofPath path: String) -> Int? {
        guard let id = index.id(forPath: path) else { return nil }
        return ids.firstIndex(of: id)
    }
}

final class ListRows: RowSource {
    var items: [RowInfo]
    init(_ items: [RowInfo]) { self.items = items }
    var count: Int { items.count }
    func row(_ i: Int) -> RowInfo { items[i] }
    func position(ofPath path: String) -> Int? { items.firstIndex { $0.path == path } }
}

enum PaneMode: Equatable {
    case search
    case browse(URL)
}

struct OperationState {
    var text: String
    var cancel: CancelToken?
}

/// State for one pane (one tab/window has one or two panes).
@MainActor
final class PaneModel: ObservableObject, Identifiable {
    let id = UUID()
    let services = AppServices.shared

    @Published var mode: PaneMode = .search
    /// When searching from a folder (Explorer-style search box), results are limited to it.
    @Published var scope: URL?
    /// False while the pane isn't on screen (hidden dual pane, closed quick panel);
    /// live index updates are then ignored and the pane refreshes when shown.
    var isShown = true
    var isShownCheck: (() -> Bool)?
    private var onScreen: Bool { isShown && (isShownCheck?() ?? true) }
    /// Last directory listing, reused when stats are recomputed without re-listing.
    private var listedItems: [RowInfo] = []
    private var lastStats = Date.distantPast
    private var statsTimerPending = false
    @Published var query = "" { didSet { if query != oldValue { resetScroll = true; runSearch() } } }
    @Published private(set) var rows: RowSource = ListRows([])
    @Published private(set) var reloadToken = 0
    @Published var queryError: String?
    @Published var info = ""
    @Published var warnings: [String] = []
    @Published var browseError: String?
    @Published var sortColumn: SortColumn = .name
    @Published var ascending = true
    @Published var operation: OperationState?
    @Published var selection: [RowInfo] = []
    @Published var viewMode: ViewMode = ViewMode(rawValue: AppEnv.defaults.string(forKey: "viewMode") ?? "") ?? .details {
        didSet { AppEnv.defaults.set(viewMode.rawValue, forKey: "viewMode"); reloadToken += 1 }
    }
    @Published var stats: FolderStats?
    @Published var statsLoading = false
    private var statsGen = 0
    @Published var renameTarget: RowInfo?
    @Published var batchRenameTargets: [URL] = []
    /// Incremented to ask the table to take keyboard focus.
    @Published var focusTableToken = 0
    @Published var focusSearchToken = 0

    private var back: [PaneMode] = []
    private var forward: [PaneMode] = []
    private var generation = 0
    private var cancel: CancelToken?
    private let queue = DispatchQueue(label: "fathom.search", qos: .userInitiated, attributes: .concurrent)
    private var observer: NSObjectProtocol?
    private var unmountObserver: NSObjectProtocol?

    init(shown: Bool = true) {
        isShown = shown
        observer = NotificationCenter.default.addObserver(forName: AppServices.indexChanged, object: nil, queue: .main) { [weak self] note in
            let paths = note.userInfo?["paths"] as? [String]
            MainActor.assumeIsolated { self?.indexChanged(paths) }
        }
        unmountObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                // The open folder went away with its drive: go home instead of listing files that are gone.
                guard let self, let u = self.currentFolder, u.path.hasPrefix("/Volumes/"), !FileManager.default.fileExists(atPath: u.path) else { return }
                self.setMode(.browse(AppEnv.home), record: false)
            }
        }
        if shown { runSearch() }
    }

    /// Live update. Search results can change anywhere, so they re-run; a browsed folder
    /// is re-listed only when its own contents changed, and its recursive stats are
    /// recomputed at most every 30 s when something inside it changed.
    private func indexChanged(_ paths: [String]?) {
        guard onScreen else { return }
        switch mode {
        case .search:
            runSearch()
        case .browse(let u):
            let base = Indexer.normalize(u.path)
            let prefix = base == "/" ? "/" : base + "/"
            let direct = paths?.contains { $0 == base } ?? true
            let inside = paths?.contains { $0 == base || $0.hasPrefix(prefix) } ?? true
            if direct { list(u, stats: false) }
            if inside { scheduleStats(u) }
        }
    }

    private func scheduleStats(_ url: URL) {
        let wait = 30 - Date().timeIntervalSince(lastStats)
        if wait <= 0 { computeStats(url, listedItems); return }
        guard !statsTimerPending else { return }
        statsTimerPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.statsTimerPending = false
            if self.onScreen, self.currentFolder == url { self.computeStats(url, self.listedItems) }
        }
    }

    var canGoBack: Bool { !back.isEmpty }
    var canGoForward: Bool { !forward.isEmpty }
    var currentFolder: URL? { if case .browse(let u) = mode { return u }; return nil }

    // MARK: Navigation

    func setMode(_ m: PaneMode, record: Bool = true) {
        guard m != mode else { return }
        if record { back.append(mode); forward.removeAll() }
        resetScroll = true
        mode = m
        refresh()
        focusTableToken += 1
    }
    func goBack() { guard let m = back.popLast() else { return }; forward.append(mode); resetScroll = true; mode = m; refresh() }
    func goForward() { guard let m = forward.popLast() else { return }; back.append(mode); resetScroll = true; mode = m; refresh() }
    func goUp() {
        guard let u = currentFolder, u.path != "/" else { return }
        pendingSelect = [u.path]
        setMode(.browse(u.deletingLastPathComponent()))
    }
    func browse(_ url: URL) { setMode(.browse(url.standardizedFileURL)) }
    func showSearch(_ q: String? = nil, scope: URL? = nil) {
        self.scope = scope
        setMode(.search)
        if let q { query = q } else { runSearch() }
        focusSearchToken += 1
    }

    /// Paths the table should select after the next reload.
    var pendingSelect: [String] = []
    /// Set when the list changes by user action (new folder, query or sort), so the
    /// next reload returns to the top. Live refreshes leave it false.
    var resetScroll = true

    func refresh() {
        switch mode {
        case .search: runSearch()
        case .browse(let u): list(u)
        }
    }

    // MARK: Search

    func runSearch() {
        guard mode == .search else { return }
        cancel?.cancel()
        let token = CancelToken(); cancel = token
        generation += 1
        let gen = generation
        let q: String = {
            guard let sc = scope else { return query }
            let inner = query.trimmingCharacters(in: .whitespaces)
            return "infolder:\"\(sc.path)\"" + (inner.isEmpty ? "" : " <\(inner)>")
        }()
        let opts = SearchOptions(includeHidden: services.showHidden)
        let (col, asc) = (sortColumn, ascending)
        let index = services.service.index
        queue.async {
            do {
                let out = try SearchEngine.search(q, in: index, options: opts, cancel: token)
                let t0 = Date()
                let ids = (col == .name && asc) ? out.ids : SearchEngine.sort(out.ids, by: col, ascending: asc, in: index) {
                    TypeInfo.shared.kind(ext: $0, isDir: $1)
                }
                let sortMs = Date().timeIntervalSince(t0) * 1000
                DispatchQueue.main.async {
                    guard gen == self.generation else { return }
                    self.rows = IndexRows(ids: ids, index: index)
                    self.queryError = nil
                    self.warnings = out.warnings
                    let n = ids.count.formatted()
                    self.info = String(format: "%@ result%@ · %.1f ms", n, ids.count == 1 ? "" : "s", out.elapsed * 1000 + sortMs)
                    self.reloadToken += 1
                }
            } catch SearchError.cancelled {
            } catch {
                DispatchQueue.main.async {
                    guard gen == self.generation else { return }
                    self.queryError = "\(error)"
                }
            }
        }
    }

    // MARK: Browse

    func list(_ url: URL, stats: Bool = true) {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey, .isHiddenKey, .isSymbolicLinkKey]
        let opts: FileManager.DirectoryEnumerationOptions = services.showHidden ? [] : [.skipsHiddenFiles]
        let (col, asc) = (sortColumn, ascending)
        let gen = (generation &+ 1); generation = gen
        queue.async {
            var err: String?
            var items: [RowInfo] = []
            do {
                let urls = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: opts)
                for u in urls {
                    let v = try? u.resourceValues(forKeys: Set(keys))
                    let isDir = v?.isDirectory ?? false
                    items.append(RowInfo(path: u.path, name: u.lastPathComponent, parentPath: url.path, isDir: isDir,
                                         isPackage: v?.isPackage ?? false, size: Int64(v?.fileSize ?? 0),
                                         mtime: Int64(v?.contentModificationDate?.timeIntervalSince1970 ?? 0), exists: true))
                }
                items = PaneModel.sortList(items, col, asc)
            } catch let e as NSError {
                if !FileManager.default.fileExists(atPath: url.path) {
                    err = "This folder is no longer available. It may have been moved, deleted, or its volume disconnected."
                } else if e.code == NSFileReadNoPermissionError || (e.underlyingErrors.first as NSError?)?.code == Int(EPERM) || (e.underlyingErrors.first as NSError?)?.code == Int(EACCES) {
                    err = "Fathom doesn't have permission to see the contents of “\(url.lastPathComponent)”. If it's a protected location (Mail, Messages, Safari, other apps' containers), you can grant Full Disk Access in System Settings › Privacy & Security. Folders restricted by their owner's permissions stay unreadable."
                } else {
                    err = e.localizedDescription
                }
            }
            DispatchQueue.main.async {
                guard gen == self.generation else { return }
                self.browseError = err
                self.rows = ListRows(items)
                self.queryError = nil
                self.warnings = []
                self.info = err == nil ? "\(items.count.formatted()) item\(items.count == 1 ? "" : "s")" : ""
                self.reloadToken += 1
                self.listedItems = items
                if err != nil { self.stats = nil } else if stats { self.computeStats(url, items) }
            }
        }
    }

    func computeStats(_ url: URL, _ items: [RowInfo]) {
        lastStats = Date()
        statsGen += 1
        let gen = statsGen
        statsLoading = true
        let index = services.service.index
        let hidden = services.showHidden
        DispatchQueue.global(qos: .utility).async {
            let s = FolderStats.compute(url: url, items: items, index: index, includeHidden: hidden)
            DispatchQueue.main.async {
                guard gen == self.statsGen else { return }
                self.stats = s
                self.statsLoading = false
            }
        }
    }

    nonisolated static func sortList(_ items: [RowInfo], _ col: SortColumn, _ asc: Bool) -> [RowInfo] {
        let s: [RowInfo]
        switch col {
        case .name: s = items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .path: s = items.sorted { $0.parentPath.localizedStandardCompare($1.parentPath) == .orderedAscending }
        case .size: s = items.sorted { $0.size < $1.size }
        case .modified: s = items.sorted { $0.mtime < $1.mtime }
        case .kind: s = items.sorted { TypeInfo.shared.kind(ext: $0.ext, isDir: $0.isDir, isPackage: $0.isPackage) < TypeInfo.shared.kind(ext: $1.ext, isDir: $1.isDir, isPackage: $1.isPackage) }
        }
        return asc ? s : s.reversed()
    }

    func setSort(_ c: SortColumn, ascending a: Bool) {
        sortColumn = c; ascending = a
        resetScroll = true
        refresh()
    }

    // MARK: Actions

    var selectedURLs: [URL] { selection.filter(\.exists).map(\.url) }

    func open(_ rows: [RowInfo]) {
        if mode == .search { services.recordHistory(query) }
        if rows.count == 1, let r = rows.first, r.isDir && !r.isPackage {
            browse(r.url); return
        }
        for r in rows where r.exists { NSWorkspace.shared.open(r.url) }
    }

    func reveal(_ rows: [RowInfo]) {
        NSWorkspace.shared.activateFileViewerSelecting(rows.map(\.url))
    }

    func copyPaths(_ rows: [RowInfo]) {
        let pb = NSPasteboard.general; pb.clearContents()
        pb.setString(rows.map(\.path).joined(separator: "\n"), forType: .string)
    }

    func cutFiles(_ rows: [RowInfo]) {
        copyFiles(rows)
        services.cut = (rows.map(\.url), NSPasteboard.general.changeCount)
    }

    func copyFiles(_ rows: [RowInfo]) {
        services.cut = nil
        let pb = NSPasteboard.general; pb.clearContents()
        pb.writeObjects(rows.map { $0.url as NSURL })
    }

    func paste(undo: UndoManager?) {
        guard let dir = currentFolder else { NSSound.beep(); return }
        let urls = NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return }
        let pb = NSPasteboard.general
        let isCut = services.cut.map { $0.changeCount == pb.changeCount && Set($0.urls) == Set(urls) } ?? false
        if isCut { services.cut = nil }
        transfer(urls, to: dir, mode: isCut ? .move : .copy, undo: undo)
    }

    func trash(_ rows: [RowInfo], undo: UndoManager?) {
        let urls = rows.filter(\.exists).map(\.url)
        guard !urls.isEmpty else { return }
        let rep = FileOps.trash(urls)
        report(rep, verb: "Moved to Trash")
        let done = rep.items.filter { $0.status == .done }
        if !done.isEmpty {
            undo?.registerUndo(withTarget: self) { m in
                let back = FileOps.restoreFromTrash(done)
                m.report(back, verb: "Put back")
                m.refresh()
            }
            undo?.setActionName("Move to Trash")
        }
        refresh()
    }

    func duplicate(_ rows: [RowInfo], undo: UndoManager?) {
        let rep = FileOps.duplicate(rows.filter(\.exists).map(\.url))
        report(rep, verb: "Duplicated")
        let made = rep.items.compactMap { $0.status == .done ? $0.destination : nil }
        if !made.isEmpty {
            // Undo moves the copies to the Trash (recoverable), never deletes them.
            undo?.registerUndo(withTarget: self) { m in m.report(FileOps.trash(made), verb: "Moved copies to Trash"); m.refresh() }
            undo?.setActionName("Duplicate")
        }
        pendingSelect = made.map(\.path)
        refresh()
    }

    func newFile(_ kind: NewFileKind) {
        guard let dir = currentFolder else { NSSound.beep(); return }
        do {
            let u = try FileOps.newFile(in: dir, name: kind.fileName, contents: Data(kind.template.utf8))
            pendingSelect = [u.path]
            refresh()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                self.renameTarget = RowInfo(path: u.path, name: u.lastPathComponent, parentPath: dir.path, isDir: false, isPackage: false, size: 0, mtime: 0, exists: true)
            }
        } catch { presentError(error) }
    }

    func newFolder(undo: UndoManager?) {
        guard let dir = currentFolder else { NSSound.beep(); return }
        do {
            let u = try FileOps.newFolder(in: dir)
            pendingSelect = [u.path]
            refresh()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                self.renameTarget = RowInfo(path: u.path, name: u.lastPathComponent, parentPath: dir.path, isDir: true, isPackage: false, size: 0, mtime: 0, exists: true)
            }
        } catch { presentError(error) }
    }

    func rename(_ row: RowInfo, to newName: String, undo: UndoManager?) {
        do {
            let dest = try FileOps.rename(row.url, to: newName)
            let oldName = row.name
            undo?.registerUndo(withTarget: self) { m in
                var r = row; r.path = dest.path; r.name = dest.lastPathComponent
                m.rename(r, to: oldName, undo: undo)
            }
            undo?.setActionName("Rename")
            pendingSelect = [dest.path]
            refresh()
        } catch { presentError(error) }
    }

    /// Copy or move with conflict prompt, background execution, progress and cancel.
    func transfer(_ urls: [URL], to dir: URL, mode: TransferMode, undo: UndoManager?) {
        guard !(urls + [dir]).contains(where: services.isEjecting) else { NSSound.beep(); return }
        let conflicts = urls.filter { FileOps.exists(dir.appendingPathComponent($0.lastPathComponent)) && $0.deletingLastPathComponent().path != dir.path }
        var policy: ConflictPolicy = .keepBoth
        if !conflicts.isEmpty {
            let a = NSAlert()
            a.messageText = conflicts.count == 1 ? "“\(conflicts[0].lastPathComponent)” already exists in “\(dir.lastPathComponent)”."
                                                  : "\(conflicts.count) items already exist in “\(dir.lastPathComponent)”."
            a.informativeText = "Nothing will be replaced. Keep both renames the incoming items; Skip leaves the existing items untouched."
            a.addButton(withTitle: "Keep Both"); a.addButton(withTitle: "Skip"); a.addButton(withTitle: "Cancel")
            switch a.runModal() {
            case .alertFirstButtonReturn: policy = .keepBoth
            case .alertSecondButtonReturn: policy = .skip
            default: return
            }
        }
        let token = CancelToken()
        let transferId = UUID()
        services.transfers[transferId] = Set((urls.map { $0.deletingLastPathComponent() } + [dir]).compactMap(VolumeEjector.volume))
        let verb = mode == .copy ? "Copying" : "Moving"
        operation = OperationState(text: "\(verb) \(urls.count) item\(urls.count == 1 ? "" : "s")…", cancel: token)
        DispatchQueue.global(qos: .userInitiated).async {
            let rep = FileOps.transfer(urls, to: dir, mode: mode, conflict: policy, cancel: token) { i, n in
                DispatchQueue.main.async { self.operation?.text = "\(verb) \(min(i + 1, n)) of \(n)…" }
            }
            DispatchQueue.main.async {
                self.operation = nil
                self.services.transfers[transferId] = nil
                self.report(rep, verb: mode == .copy ? "Copied" : "Moved")
                if mode == .move {
                    let moved = rep.items.filter { $0.status == .done }
                    if !moved.isEmpty {
                        undo?.registerUndo(withTarget: self) { m in
                            let pairs = moved.compactMap { it in it.destination.map { ($0, it.source.deletingLastPathComponent()) } }
                            for (from, toDir) in pairs { m.report(FileOps.transfer([from], to: toDir, mode: .move, conflict: .stop), verb: "Moved back") }
                            m.refresh()
                        }
                        undo?.setActionName("Move")
                    }
                }
                self.pendingSelect = rep.items.compactMap { $0.status == .done ? $0.destination?.path : nil }
                self.refresh()
            }
        }
    }

    /// Shows an alert unless everything succeeded.
    func report(_ rep: OpReport, verb: String) {
        guard !rep.isCompleteSuccess else { return }
        let a = NSAlert()
        a.alertStyle = rep.failed.isEmpty ? .informational : .warning
        a.messageText = rep.cancelled ? "\(verb): stopped before finishing" : (rep.failed.isEmpty ? "\(verb) with some items skipped" : "Some items couldn't be processed")
        var lines = ["Result: \(rep.summary)."]
        for f in rep.failed.prefix(8) { if case .failed(let why) = f.status { lines.append("• \(f.source.lastPathComponent): \(why)") } }
        if rep.failed.count > 8 { lines.append("…and \(rep.failed.count - 8) more.") }
        a.informativeText = lines.joined(separator: "\n")
        a.runModal()
    }

    func presentError(_ e: Error) {
        let a = NSAlert(error: e); a.runModal()
    }
}
