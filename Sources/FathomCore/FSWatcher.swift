import Foundation
import CoreServices

/// A coalesced set of directory changes from FSEvents.
public struct FSChangeBatch: Sendable {
    /// Directories whose immediate contents changed.
    public var directories: Set<String> = []
    /// Directories whose whole subtree must be rescanned (dropped/coalesced events).
    public var subtrees: Set<String> = []
    /// True when event history is unusable and every root needs a recovery rescan.
    public var fullRescan = false
    public var lastEventId: UInt64 = 0
    public var isEmpty: Bool { directories.isEmpty && subtrees.isEmpty && !fullRescan }
}

/// Directory-level FSEvents stream over the index roots. Directory events (not
/// per-file events) are enough because every change is resolved by listing the
/// directory, which also makes the result independent of event coalescing.
public final class FSWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "fathom.fsevents")
    private let handler: @Sendable (FSChangeBatch) -> Void

    public init(handler: @escaping @Sendable (FSChangeBatch) -> Void) { self.handler = handler }
    deinit { stop() }

    public static var currentEventId: UInt64 { FSEventsGetCurrentEventId() }

    /// UUID of the FSEvents database for the device holding `path`; if it differs
    /// from the stored one, historical event ids are meaningless.
    public static func eventDatabaseUUID(forPath path: String) -> String? {
        var st = stat()
        guard lstat(path, &st) == 0, let u = FSEventsCopyUUIDForDevice(st.st_dev) else { return nil }
        return CFUUIDCreateString(nil, u) as String?
    }

    /// Tests only: fail the next start attempts at the given stage, in order.
    enum SimulatedFailure { case create, start }
    static var simulatedFailures: [SimulatedFailure] = []

    /// Starts watching. `since` replays events after that id (0 = from now).
    /// Returns false when the stream couldn't be created or started; nothing is watched then.
    @discardableResult
    public func start(paths: [String], since: UInt64) -> Bool {
        stop()
        guard !paths.isEmpty else { return true }
        let simulated = FSWatcher.simulatedFailures.isEmpty ? nil : FSWatcher.simulatedFailures.removeFirst()
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let cb: FSEventStreamCallback = { _, info, count, pathsPtr, flagsPtr, idsPtr in
            let me = Unmanaged<FSWatcher>.fromOpaque(info!).takeUnretainedValue()
            let paths = Unmanaged<CFArray>.fromOpaque(pathsPtr).takeUnretainedValue() as! [String]
            var batch = FSChangeBatch()
            for i in 0..<count {
                let f = Int(flagsPtr[i])
                let p = Indexer.normalize(paths[i])
                batch.lastEventId = max(batch.lastEventId, idsPtr[i])
                if f & kFSEventStreamEventFlagHistoryDone != 0 { continue }
                if f & (kFSEventStreamEventFlagEventIdsWrapped) != 0 { batch.fullRescan = true; continue }
                if f & (kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped) != 0 { batch.fullRescan = true; continue }
                if f & kFSEventStreamEventFlagMustScanSubDirs != 0 { batch.subtrees.insert(p); continue }
                if f & (kFSEventStreamEventFlagRootChanged | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount) != 0 {
                    batch.subtrees.insert(p); continue
                }
                batch.directories.insert(p)
            }
            me.handler(batch)
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer)
        let sinceId = since == 0 ? FSEventStreamEventId(kFSEventStreamEventIdSinceNow) : since
        guard simulated != .create, let s = FSEventStreamCreate(nil, cb, &ctx, paths as CFArray, sinceId, 0.25, flags) else { return false }
        FSEventStreamSetDispatchQueue(s, queue)
        guard simulated != .start, FSEventStreamStart(s) else {
            FSEventStreamInvalidate(s); FSEventStreamRelease(s)
            return false
        }
        stream = s
        return true
    }

    public func stop() {
        guard let s = stream else { return }
        FSEventStreamStop(s); FSEventStreamInvalidate(s); FSEventStreamRelease(s)
        stream = nil
    }
}
