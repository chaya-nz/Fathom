import Foundation
import IOKit

public struct EjectError: Error, Equatable {
    /// Process that refused to let go of the drive, when macOS reports one.
    public var holder: pid_t?
    public var message: String
}

/// Ejects drives through macOS's own unmount, which finishes pending writes first and
/// refuses while any file is open. There is deliberately no way to force it.
public enum VolumeEjector {
    /// Mount point of the volume holding the folder `url`, following symlinks.
    public static func volume(of url: URL) -> String? {
        (try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeURLKey]))?.volume?.standardizedFileURL.path
    }

    /// True for external, removable, disk-image and network volumes; never for the
    /// startup disk (even an external one) or fixed internal drives.
    public static func canEject(_ volume: URL) -> Bool {
        let keys: Set<URLResourceKey> = [.volumeIsInternalKey, .volumeIsEjectableKey, .volumeIsRemovableKey, .volumeIsLocalKey, .volumeIsRootFileSystemKey]
        guard let v = try? volume.resourceValues(forKeys: keys), v.volumeIsRootFileSystem != true else { return false }
        if v.volumeIsLocal == false { return true }
        guard v.volumeIsInternal != true || v.volumeIsEjectable == true || v.volumeIsRemovable == true else { return false }
        return !volumesOnSameDrive(volume).contains { $0.path == "/" }
    }

    /// Every mounted volume on the same physical drive, including `volume`.
    /// Ejecting a drive disconnects all of them.
    public static func volumesOnSameDrive(_ volume: URL) -> [URL] {
        guard let drive = physicalDrive(volume.path) else { return [volume] }
        let all = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []
        return all.filter { physicalDrive($0.path) == drive }
    }

    /// BSD name of the outermost disk behind a mount point. An APFS volume lives on a
    /// synthesized disk, so walk up the I/O registry to the real one.
    static func physicalDrive(_ path: String) -> String? {
        var fs = statfs()
        guard statfs(path, &fs) == 0 else { return nil }
        let dev = withUnsafeBytes(of: &fs.f_mntfromname) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
        guard dev.hasPrefix("/dev/disk") else { return nil }
        var entry = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, String(dev.dropFirst(5))))
        func property(_ key: String) -> Any? { IORegistryEntryCreateCFProperty(entry, key as CFString, nil, 0)?.takeRetainedValue() }
        var drive: String?
        while entry != 0 {
            if IOObjectConformsTo(entry, "IOMedia") != 0, property("Whole") as? Bool == true { drive = property("BSD Name") as? String }
            var parent: io_registry_entry_t = 0
            let ok = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS
            IOObjectRelease(entry)
            entry = ok ? parent : 0
        }
        return drive
    }

    /// Unmounts every volume on the drive and ejects it. `completion(nil)` (on any queue)
    /// means macOS has finished writing and let go of the drive. A busy drive is retried
    /// briefly, because previews and Spotlight often release it within a second or two.
    public static func eject(_ volume: URL, attempts: Int = 3, retryDelay: TimeInterval = 1,
                             completion: @escaping @Sendable (EjectError?) -> Void) {
        guard canEject(volume) else { return completion(EjectError(message: "This drive can't be ejected.")) }
        let volumes = volumesOnSameDrive(volume).map(\.path)
        attempt(volume, volumes, attempts, retryDelay, completion)
    }

    private static func attempt(_ volume: URL, _ volumes: [String], _ left: Int, _ delay: TimeInterval,
                                _ completion: @escaping @Sendable (EjectError?) -> Void) {
        // A failed attempt can still have unmounted some volumes; carry on with one that is left.
        func remaining() -> URL? {
            let mounted = Set((FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []).map(\.path))
            return mounted.contains(volume.path) ? volume : volumes.first(where: mounted.contains).map { URL(fileURLWithPath: $0) }
        }
        let target = remaining() ?? volume
        let local = (try? target.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal ?? true
        FileManager.default.unmountVolume(at: target, options: local ? [.allPartitionsAndEjectDisk, .withoutUI] : .withoutUI) { error in
            guard let e = error as NSError? else {
                return completion(remaining() == nil ? nil : EjectError(message: "Part of the drive is still connected."))
            }
            let busy = e.domain == NSCocoaErrorDomain && e.code == NSFileManagerUnmountBusyError
            if busy && left > 1 {
                DispatchQueue.global().asyncAfter(deadline: .now() + delay) { attempt(volume, volumes, left - 1, delay, completion) }
                return
            }
            let pid = (e.userInfo[NSFileManagerUnmountDissentingProcessIdentifierErrorKey] as? NSNumber)?.int32Value
            completion(EjectError(holder: pid, message: busy ? "A file on it is still open." : e.localizedDescription))
        }
    }
}
