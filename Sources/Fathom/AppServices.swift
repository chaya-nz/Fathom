import AppKit
import SwiftUI
import UniformTypeIdentifiers
import FathomCore

struct SavedSearch: Codable, Hashable, Identifiable {
    var id = UUID()
    var name: String
    var query: String
}

/// App-wide state: the index service, preferences, history and saved searches.
/// Everything is stored locally (Application Support + UserDefaults); nothing leaves the Mac.
@MainActor
final class AppServices: ObservableObject {
    static let shared = AppServices()
    static let indexChanged = Notification.Name("FathomIndexChanged")

    let service: IndexService
    @Published var status = IndexStatus()
    @Published var roots: [String]
    @Published var history: [String]
    @Published var saved: [SavedSearch]
    @Published var showHidden: Bool { didSet { defaults.set(showHidden, forKey: "showHidden"); NotificationCenter.default.post(name: Self.indexChanged, object: nil) } }
    @Published var descendIntoPackages: Bool {
        didSet {
            defaults.set(descendIntoPackages, forKey: "descendIntoPackages")
            service.setDescendIntoPackages(descendIntoPackages)
        }
    }
    /// Items cut with ⌘X, shared by every pane, tab and the quick panel. Tied to the
    /// pasteboard's change count so a later copy anywhere else cancels the cut.
    var cut: (urls: [URL], changeCount: Int)?
    /// The drive being ejected, or just ejected (shown for a few seconds).
    @Published var ejection: Ejection?
    /// Volumes used by copies and moves in progress.
    var transfers: [UUID: Set<String>] = [:]
    /// Quick access pins (folder paths), in display order.
    @Published var pins: [String] { didSet { defaults.set(pins, forKey: "pins") } }
    @Published var appearance: AppearanceChoice { didSet { defaults.set(appearance.rawValue, forKey: "appearance"); appearance.apply() } }
    @Published var hotKey: HotKeyChoice { didSet { defaults.set(hotKey.rawValue, forKey: "hotKey"); HotKeyCenter.shared.register(hotKey) } }

    private let defaults = AppEnv.defaults
    private var notifyScheduled = false
    /// Directories changed since the last notification; nil means "anything may have changed".
    private var pendingPaths: Set<String>? = []
    private var timer: Timer?

    private init() {
        let d = AppEnv.defaults
        roots = d.stringArray(forKey: "roots") ?? [AppEnv.home.path]
        history = d.stringArray(forKey: "history") ?? []
        saved = (d.data(forKey: "saved")).flatMap { try? JSONDecoder().decode([SavedSearch].self, from: $0) } ?? []
        showHidden = d.bool(forKey: "showHidden")
        descendIntoPackages = d.bool(forKey: "descendIntoPackages")
        hotKey = HotKeyChoice(rawValue: d.string(forKey: "hotKey") ?? "") ?? .ctrlOptSpace
        let h = AppEnv.home.path
        pins = d.stringArray(forKey: "pins") ?? (["Desktop", "Downloads", "Documents", "Pictures", "Music", "Movies"].map { h + "/" + $0 } + ["/Applications"])
            .filter { FileManager.default.fileExists(atPath: $0) }
        appearance = AppearanceChoice(rawValue: d.string(forKey: "appearance") ?? "") ?? .system
        service = IndexService(storeURL: AppEnv.storeURL, options: IndexerOptions(descendIntoPackages: d.bool(forKey: "descendIntoPackages")))
        service.onChange = { [weak self] in DispatchQueue.main.async { self?.status = self?.service.status ?? IndexStatus() } }
        service.onPathsChanged = { [weak self] paths in DispatchQueue.main.async { self?.indexDidChange(paths) } }
        service.start(roots: roots)
        status = service.status
        appearance.apply()

        timer = Timer.scheduledTimer(withTimeInterval: 0.75, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { guard let self else { return }; let s = self.service.status; if s != self.status { self.status = s } }
        }
        let nc = NSWorkspace.shared.notificationCenter
        for n in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            nc.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.service.volumesChanged() }
            }
        }
    }

    /// Coalesces change notifications so result lists refresh at most ~3×/s. The
    /// notification's "paths" lists the changed directories (absent = unknown).
    private func indexDidChange(_ paths: [String]?) {
        status = service.status
        if let paths { pendingPaths?.formUnion(paths) } else { pendingPaths = nil }
        guard !notifyScheduled else { return }
        notifyScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self else { return }
            self.notifyScheduled = false
            let info: [String: Any]? = self.pendingPaths.map { ["paths": Array($0)] }
            self.pendingPaths = []
            NotificationCenter.default.post(name: Self.indexChanged, object: nil, userInfo: info)
        }
    }

    // MARK: Roots

    func addRoot(_ path: String) {
        let p = Indexer.normalize(path)
        guard !roots.contains(p) else { return }
        roots.append(p); defaults.set(roots, forKey: "roots")
        service.start(roots: roots)
    }
    func removeRoot(_ path: String) {
        roots.removeAll { $0 == path }; defaults.set(roots, forKey: "roots")
        service.start(roots: roots)
    }
    func chooseRoot() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true; p.canChooseFiles = false; p.allowsMultipleSelection = true
        p.prompt = "Index"; p.message = "Choose folders or volumes to index."
        if p.runModal() == .OK { for u in p.urls { addRoot(u.path) } }
    }

    // MARK: Quick access

    func pin(_ url: URL) {
        let p = url.standardizedFileURL.path
        if !pins.contains(p) { pins.append(p) }
    }
    func unpin(_ path: String) { pins.removeAll { $0 == path } }
    func movePin(_ path: String, by delta: Int) {
        guard let i = pins.firstIndex(of: path) else { return }
        let j = max(0, min(pins.count - 1, i + delta)); guard i != j else { return }
        pins.swapAt(i, j)
    }
    func isPinned(_ url: URL) -> Bool { pins.contains(url.standardizedFileURL.path) }

    // MARK: Ejecting drives

    struct Ejection: Equatable {
        var id = UUID()
        var name: String
        var volumes: Set<String>
        var network: Bool
        var done = false
    }

    /// True while the volume holding `url` is being ejected.
    func isEjecting(_ url: URL) -> Bool {
        guard let e = ejection, !e.done else { return false }
        return e.volumes.contains { url.path == $0 || url.path.hasPrefix($0 + "/") }
    }

    /// Ejects the whole drive holding `volume`. Never forced: if anything is still using
    /// it, the drive stays connected and the user is told what to close.
    func eject(_ volume: URL) {
        guard ejection == nil || ejection!.done else { NSSound.beep(); return }
        let fm = FileManager.default
        let name = fm.displayName(atPath: volume.path)
        let all = VolumeEjector.volumesOnSameDrive(volume)
        let paths = Set(all.map(\.path))
        let a = NSAlert()
        if transfers.values.contains(where: { !$0.isDisjoint(with: paths) }) {
            a.messageText = "“\(name)” is still being used by a copy or move."
            a.informativeText = "Wait for it to finish, or stop it from the status bar, then eject the drive. Don't unplug it yet."
            a.runModal(); return
        }
        let others = all.filter { $0.path != volume.path && (try? $0.resourceValues(forKeys: [.volumeIsBrowsableKey]))?.volumeIsBrowsable != false }
        if !others.isEmpty {
            a.messageText = "Eject the whole drive?"
            a.informativeText = "“\(name)” is on the same drive as " + others.map { "“\(fm.displayName(atPath: $0.path))”" }.joined(separator: ", ") + ". They will all be ejected."
            a.addButton(withTitle: "Eject All"); a.addButton(withTitle: "Cancel")
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }
        let local = (try? volume.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal ?? true
        let e = Ejection(name: name, volumes: paths, network: !local)
        ejection = e   // also closes any preview of a file on the drive
        service.pauseScanning(volumes: paths)
        VolumeEjector.eject(volume) { error in
            DispatchQueue.main.async { self.ejectFinished(e, error) }
        }
    }

    private func ejectFinished(_ e: Ejection, _ error: EjectError?) {
        service.resumeScanning(volumes: e.volumes)
        guard let error else {
            ejection?.done = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { if self.ejection?.id == e.id { self.ejection = nil } }
            return
        }
        ejection = nil
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = "“\(e.name)” wasn't ejected. Don't unplug it yet."
        var why = error.message
        if error.holder == getpid() { why = "Fathom is still reading it. Try again in a moment." }
        else if let pid = error.holder, let app = Self.processName(pid) { why = "It's being used by “\(app)”. Close its files on the drive, then eject again." }
        a.informativeText = why + " Nothing was forced."
        a.runModal()
    }

    private static func processName(_ pid: pid_t) -> String? {
        if let n = NSRunningApplication(processIdentifier: pid)?.localizedName { return n }
        var buf = [CChar](repeating: 0, count: 256)
        return proc_name(pid, &buf, 256) > 0 ? String(cString: buf) : nil
    }

    // MARK: History & saved searches

    func recordHistory(_ q: String) {
        let q = q.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        history.removeAll { $0 == q }; history.insert(q, at: 0)
        if history.count > 50 { history.removeLast(history.count - 50) }
        defaults.set(history, forKey: "history")
    }
    func clearHistory() { history = []; defaults.set(history, forKey: "history") }
    func saveSearch(name: String, query: String) {
        saved.append(SavedSearch(name: name, query: query)); persistSaved()
    }
    func deleteSaved(_ s: SavedSearch) { saved.removeAll { $0.id == s.id }; persistSaved() }
    private func persistSaved() { defaults.set(try? JSONEncoder().encode(saved), forKey: "saved") }

    func shutdown() { service.stop(); service.saveSync() }
}

/// Thread-safe cache for Kind strings and icons keyed by extension.
final class TypeInfo: @unchecked Sendable {
    static let shared = TypeInfo()
    private let lock = NSLock()
    private var kinds: [String: String] = [:]
    private var icons: [String: NSImage] = [:]
    private var appIcons: [String: NSImage] = [:]

    func kind(ext: String, isDir: Bool, isPackage: Bool = false) -> String {
        if isDir && !isPackage { return "Folder" }
        let key = ext.lowercased()
        lock.lock(); defer { lock.unlock() }
        if let k = kinds[key] { return k }
        let k = key.isEmpty ? "Document" : (UTType(filenameExtension: key)?.localizedDescription ?? "\(key.uppercased()) file")
        kinds[key] = k
        return k
    }

    func icon(path: String, ext: String, isDir: Bool, isPackage: Bool) -> NSImage {
        lock.lock(); defer { lock.unlock() }
        if isPackage || ext == "app" {
            // Packages (apps) have per-item icons; cache a bounded number.
            if let i = appIcons[path] { return i }
            let i = NSWorkspace.shared.icon(forFile: path)
            if appIcons.count > 400 { appIcons.removeAll() }
            appIcons[path] = i
            return i
        }
        let key = isDir ? "/folder" : ext.lowercased()
        if let i = icons[key] { return i }
        let t: UTType = isDir ? .folder : (UTType(filenameExtension: ext) ?? .data)
        let i = NSWorkspace.shared.icon(for: t)
        icons[key] = i
        return i
    }
}

/// Demo mode: launching with FATHOM_DEMO_HOME=/some/folder runs Fathom against that
/// folder as if it were the home folder, with its own fresh settings and its own index.
/// Used for screenshots and manual testing without touching the real home folder.
enum AppEnv {
    static let demoHome: URL? = ProcessInfo.processInfo.environment["FATHOM_DEMO_HOME"]
        .map { URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL }
    static var home: URL { demoHome ?? FileManager.default.homeDirectoryForCurrentUser }
    static let defaults: UserDefaults = {
        guard demoHome != nil, let d = UserDefaults(suiteName: "nz.co.chaya.fathom.demo") else { return .standard }
        d.removePersistentDomain(forName: "nz.co.chaya.fathom.demo")   // every demo run starts fresh
        return d
    }()
    /// Demo only: FATHOM_DEMO_SIZE=1280x800 sets the window's content size at launch.
    static let demoWindowSize: NSSize? = {
        guard demoHome != nil, let s = ProcessInfo.processInfo.environment["FATHOM_DEMO_SIZE"] else { return nil }
        let p = s.split(separator: "x").compactMap { Double($0) }
        return p.count == 2 ? NSSize(width: p[0], height: p[1]) : nil
    }()
    static var storeURL: URL {
        demoHome.map { $0.appendingPathComponent(".fathom-demo/index.fathomindex") } ?? IndexService.defaultStoreURL
    }
}

enum AppearanceChoice: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
    @MainActor func apply() {
        NSApp?.appearance = self == .system ? nil : NSAppearance(named: self == .dark ? .darkAqua : .aqua)
    }
}
