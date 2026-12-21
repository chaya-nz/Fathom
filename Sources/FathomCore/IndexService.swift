import Foundation

public struct IndexStatus: Sendable, Equatable {
    public var phase: String = "Idle"
    public var isBusy = false
    public var entries = 0
    public var directoriesListed = 0
    public var unreadableDirectories = 0
    public var offlineRoots: [String] = []
    public var roots: [String] = []
    public var loadNote: String?          // e.g. "Index rebuilt: format changed"
    public var lastSaved: Date?
    /// False while the file watcher couldn't start: results can miss changes until a retry succeeds.
    public var liveUpdates = true
    public init() {}
}

/// Owns the index lifecycle: load → watch → scan/recover → apply FSEvents → save.
/// All index mutation happens on one serial queue, so events received during the
/// initial scan are applied after it, in order.
public final class IndexService: @unchecked Sendable {
    public let index: FileIndex
    public let indexer: Indexer
    public let storeURL: URL
    private let work = DispatchQueue(label: "fathom.index", qos: .utility)
    private let sortQueue = DispatchQueue(label: "fathom.sort", qos: .utility)
    private var watcher: FSWatcher!
    private let statusLock = NSLock()
    private var _status = IndexStatus()
    private var loadedHistoryUsable = false
    private var savedGeneration: UInt64 = 0
    private var sortScheduled = false
    private var saveTimer: DispatchSourceTimer?

    /// Called on an arbitrary queue whenever status or index contents change.
    public var onChange: (@Sendable () -> Void)?
    /// Called when index contents change, with the directories that changed, or
    /// nil when the change can't be narrowed down (scans, rescans, dropped events).
    public var onPathsChanged: (@Sendable ([String]?) -> Void)?
    /// Cancelled by `stop()` so quitting doesn't wait for a long scan to finish.
    private let shutdown = CancelToken()
    /// Seconds between attempts to restart a file watcher that failed to start.
    public var watchRetryInterval: TimeInterval = 30
    private var retryScheduled = false
    /// Set when a scan or rescan stopped early because of `stop()`.
    private var interrupted = false

    public var status: IndexStatus {
        statusLock.lock(); defer { statusLock.unlock() }
        var s = _status
        s.entries = index.read { index.liveCount }
        let p = indexer.progress
        s.directoriesListed = p.directoriesListed
        s.unreadableDirectories = p.unreadableDirectories
        return s
    }

    public init(storeURL: URL, options: IndexerOptions = .init()) {
        self.storeURL = storeURL
        var note: String?
        var loaded: FileIndex?
        if FileManager.default.fileExists(atPath: storeURL.path) {
            do { loaded = try IndexStore.load(from: storeURL) }
            catch {
                note = "Saved index couldn't be used (\(error)); rebuilding."
                // Keep the bad file for diagnosis instead of deleting it.
                try? FileManager.default.removeItem(at: storeURL.appendingPathExtension("bad"))
                try? FileManager.default.moveItem(at: storeURL, to: storeURL.appendingPathExtension("bad"))
            }
        }
        index = loaded ?? FileIndex()
        indexer = Indexer(index: index, options: options)
        loadedHistoryUsable = loaded != nil
        _status.loadNote = note
        savedGeneration = index.generation
        watcher = FSWatcher { [weak self] batch in self?.work.async { self?.apply(batch) } }
    }

    public static var defaultStoreURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Fathom", isDirectory: true).appendingPathComponent("index-v\(FileIndex.formatVersion).fathomindex")
    }

    private func setPhase(_ phase: String, busy: Bool) {
        statusLock.lock(); _status.phase = phase; _status.isBusy = busy; statusLock.unlock()
        onChange?()
    }

    private func refreshRoots() {
        let roots = index.rootPaths()
        let offline = roots.filter { !FileManager.default.fileExists(atPath: $0) }
        statusLock.lock(); _status.roots = roots; _status.offlineRoots = offline; statusLock.unlock()
    }

    /// Starts the service with the desired set of roots.
    public func start(roots desired: [String]) {
        work.async { [self] in
            let want = desired.map(Indexer.normalize)
            for r in index.rootPaths() where !want.contains(r) { index.removeRoot(path: r) }
            let have = Set(index.rootPaths())

            // History is usable only if the stored FSEvents DB UUIDs still match.
            var historyOK = loadedHistoryUsable && index.lastEventId != 0
            for r in have {
                let u = FSWatcher.eventDatabaseUUID(forPath: r)
                if let stored = index.eventDBUUIDs[r], u != nil, stored != u { historyOK = false }
                if let u { index.eventDBUUIDs[r] = u }
            }
            for r in want where !have.contains(r) { index.eventDBUUIDs[r] = FSWatcher.eventDatabaseUUID(forPath: r) }

            let since = historyOK ? index.lastEventId : FSWatcher.currentEventId
            if !historyOK { index.lastEventId = since }
            startWatching(want, since: since)
            refreshRoots()

            for r in want where !have.contains(r) {
                setPhase("Indexing \(r)…", busy: true)
                indexer.addRootAndScan(r, cancel: shutdown)
                refreshRoots(); onChange?(); onPathsChanged?(nil)
            }
            if !historyOK && !have.isEmpty {
                // App downtime with no usable event history: verify everything.
                for r in have where want.contains(r) {
                    setPhase("Verifying \(r)…", busy: true)
                    indexer.reconcile(path: r, recursive: true, cancel: shutdown)
                }
            } else if historyOK {
                setPhase("Catching up on changes…", busy: true)  // replayed events follow on this queue
            }
            if shutdown.isCancelled { interrupted = true; return }   // saveSync() handles the partial scan
            rebuildSortNow()
            loadedHistoryUsable = true
            setPhase(readyPhase, busy: false)
            onPathsChanged?(nil)
            scheduleSaveTimer()
            save()
        }
    }

    public func addRoot(_ path: String) {
        let roots = index.rootPaths() + [Indexer.normalize(path)]
        start(roots: Array(Set(roots)).sorted())
    }

    public func removeRoot(_ path: String) {
        start(roots: index.rootPaths().filter { $0 != Indexer.normalize(path) })
    }

    /// Full recovery rescan of all roots (diff-based; unchanged entries keep their ids).
    public func rescanAll() {
        work.async { [self] in
            for r in index.rootPaths() {
                setPhase("Rescanning \(r)…", busy: true)
                indexer.reconcile(path: r, recursive: true, cancel: shutdown)
            }
            if shutdown.isCancelled { interrupted = true; return }
            refreshRoots()
            rebuildSortNow()
            setPhase(readyPhase, busy: false)
            onPathsChanged?(nil)
        }
    }

    /// Call when volumes mount/unmount: re-verifies roots that came back.
    public func volumesChanged() {
        work.async { [self] in
            let before = Set(status.offlineRoots)
            refreshRoots()
            let back = before.subtracting(status.offlineRoots)
            for r in back { setPhase("Reconnecting \(r)…", busy: true); indexer.reconcile(path: r, recursive: true, cancel: shutdown) }
            if shutdown.isCancelled { interrupted = interrupted || !back.isEmpty; return }
            if !back.isEmpty { startWatching(index.rootPaths(), since: index.lastEventId); onPathsChanged?(nil) }
            setPhase(readyPhase, busy: false)
        }
    }

    /// Stops reading these volumes at once, so a scan can't block ejecting them.
    public func pauseScanning(volumes: Set<String>) { indexer.setPaused(volumes, true) }

    /// Ends the pause once skipped work has drained. If the volumes are still mounted
    /// (the eject failed), re-verifies their roots, since changes may have been skipped.
    public func resumeScanning(volumes: Set<String>) {
        work.async { [self] in
            indexer.setPaused(volumes, false)
            let mounted = index.rootPaths().filter { r in
                volumes.contains { r == $0 || r.hasPrefix($0 + "/") } && FileManager.default.fileExists(atPath: r)
            }
            guard !mounted.isEmpty else { return }
            for r in mounted { setPhase("Verifying \(r)…", busy: true); indexer.reconcile(path: r, recursive: true, cancel: shutdown) }
            if shutdown.isCancelled { interrupted = true; return }
            setPhase(readyPhase, busy: false)
            scheduleSortRebuild()
            onPathsChanged?(nil)
        }
    }

    /// Phase shown when no work is running; never "Up to date" while changes aren't being watched.
    private var readyPhase: String { status.liveUpdates ? "Up to date" : "Indexed, but live updates are off. Retrying…" }

    /// Starts the watcher (on the work queue). On failure, marks live updates as off and retries;
    /// a retry replays events since the last applied id, so changes made meanwhile are caught up.
    private func startWatching(_ paths: [String], since: UInt64) {
        let ok = watcher.start(paths: paths, since: since)
        statusLock.lock(); _status.liveUpdates = ok; statusLock.unlock()
        if ok {
            if status.phase == "Indexed, but live updates are off. Retrying…" { setPhase(readyPhase, busy: false) }
            return
        }
        onChange?()
        guard !retryScheduled else { return }
        retryScheduled = true
        work.asyncAfter(deadline: .now() + watchRetryInterval) { [weak self] in
            guard let self else { return }
            self.retryScheduled = false
            guard !self.shutdown.isCancelled, !self.status.liveUpdates else { return }
            self.startWatching(self.index.rootPaths(), since: self.index.lastEventId)
        }
    }

    private func apply(_ batch: FSChangeBatch) {
        if shutdown.isCancelled { return }
        if batch.fullRescan {
            for r in index.rootPaths() { indexer.reconcile(path: r, recursive: true, cancel: shutdown) }
        } else {
            for p in batch.subtrees { indexer.reconcile(path: p, recursive: true, cancel: shutdown) }
            for p in batch.directories where !batch.subtrees.contains(p) { indexer.reconcile(path: p, recursive: false, cancel: shutdown) }
        }
        // An interrupted batch must replay on next launch, so don't record its event id.
        if shutdown.isCancelled { return }
        if batch.lastEventId > 0 { index.write { index.lastEventId = max(index.lastEventId, batch.lastEventId) } }
        if batch.subtrees.contains(where: { r in index.rootPaths().contains(r) }) { refreshRoots() }
        if status.phase.hasPrefix("Catching up") { setPhase(readyPhase, busy: false) }
        scheduleSortRebuild()
        onChange?()
        onPathsChanged?(batch.fullRescan ? nil : Array(batch.subtrees.union(batch.directories)))
    }

    /// Changes whether package contents are indexed and rescans so it takes effect now.
    public func setDescendIntoPackages(_ on: Bool) {
        work.async { [self] in indexer.options.descendIntoPackages = on }
        rescanAll()
    }

    /// Blocks until all queued index work has run. For tests and quitting.
    public func waitUntilIdle() { work.sync {} }

    private func rebuildSortNow() { index.rebuildSortedOrder() }

    private func scheduleSortRebuild() {
        guard index.needsSortRebuild, !sortScheduled else { return }
        sortScheduled = true
        sortQueue.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self else { return }
            self.index.rebuildSortedOrder()
            self.work.async { self.sortScheduled = false }
        }
    }

    private func scheduleSaveTimer() {
        guard saveTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: work)
        // Infrequent: the full index is rewritten each time, and FSEvents replay
        // (from the saved event id) covers anything newer after a crash.
        t.schedule(deadline: .now() + 1800, repeating: 1800)
        t.setEventHandler { [weak self] in
            guard let self, self.index.generation != self.savedGeneration else { return }
            self.save()
        }
        t.resume()
        saveTimer = t
    }

    /// Saves on the work queue (consistent with event ids applied so far).
    public func save() {
        let gen = index.generation
        do {
            try IndexStore.save(index, to: storeURL)
            savedGeneration = gen
            statusLock.lock(); _status.lastSaved = Date(); statusLock.unlock()
        } catch {
            statusLock.lock(); _status.loadNote = "Couldn't save index: \(error.localizedDescription)"; statusLock.unlock()
        }
    }

    /// Saves after queued work has run. After `stop()` that work returns promptly.
    public func saveSync() {
        work.sync {
            // A scan cut short by quitting leaves parts of the index unverified;
            // dropping the event id makes the next launch verify every root.
            if interrupted { index.write { index.lastEventId = 0 } }
            save()
        }
    }

    /// Stops watching and cancels in-progress scans so quitting is fast.
    public func stop() { watcher.stop(); shutdown.cancel() }
}
