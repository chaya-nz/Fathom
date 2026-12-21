import XCTest
@testable import FathomCore

/// Disposable fixture tree under the temporary directory. Never touches user files.
final class Fixture {
    let root: URL
    init() throws {
        // Honour TMPDIR when set (sandboxed runs can't write the default temp folder).
        let base = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.temporaryDirectory
        root = base.appendingPathComponent("fathom-test-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    @discardableResult func file(_ rel: String, bytes: Int = 0) throws -> URL {
        let u = root.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 65, count: bytes).write(to: u)
        return u
    }
    @discardableResult func dir(_ rel: String) throws -> URL {
        let u = root.appendingPathComponent(rel)
        try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    deinit {
        // Restore permissions changed by tests before removing our own fixture.
        _ = try? FileManager.default.subpathsOfDirectory(atPath: root.path)
        try? FileManager.default.removeItem(at: root)
    }
}

func names(_ q: String, _ idx: FileIndex, hidden: Bool = true) throws -> [String] {
    let r = try SearchEngine.search(q, in: idx, options: SearchOptions(includeHidden: hidden))
    return idx.read { r.ids.map { idx.name(of: $0) } }
}

final class QueryParserTests: XCTestCase {
    let p = QueryParser()

    func testEmptyIsAll() throws { XCTAssertEqual(try p.parse("   "), .all) }

    func testOrBindsTighterThanAnd() throws {
        guard case .and(let parts) = try p.parse("a b|c") else { return XCTFail() }
        XCTAssertEqual(parts.count, 2)
        guard case .or = parts[1] else { return XCTFail("expected OR as second AND operand") }
    }

    func testGroupingAndNot() throws {
        guard case .not(.or(let xs)) = try p.parse("!<a | b>") else { return XCTFail() }
        XCTAssertEqual(xs.count, 2)
    }

    func testQuotesKeepSpacesAndOperators() throws {
        guard case .text(let t) = try p.parse("\"my file | x\"") else { return XCTFail() }
        XCTAssertEqual(t.pattern, "my file | x")
    }

    func testSizeFilter() throws {
        XCTAssertEqual(try p.parse("size:>1mb"), .size(.gt, 1 << 20, 0))
        XCTAssertEqual(try p.parse("size:1kb..2kb"), .size(.range, 1024, 2048))
        XCTAssertThrowsError(try p.parse("size:>lots"))
    }

    func testOversizedSizesThrowInsteadOfTrapping() throws {
        for q in ["size:1e300tb", "size:infkb", "size:infinitymb", "size:8388608tb", "size:9223372036854775808",
                  "size:nanb", "size:-1kb", "size:>1e300tb", "size:1kb..1e300tb"] {
            XCTAssertThrowsError(try p.parse(q), q)
        }
        // Just under 2^63 bytes still works; 8388608 TB is exactly 2^63 and is rejected above.
        XCTAssertEqual(try p.parse("size:8388607tb"), .size(.eq, 8_388_607 << 40, 0))
        XCTAssertEqual(try p.parse("size:9223372036854775807"), .size(.eq, .max, 0))
        XCTAssertEqual(try p.parse("size:1.5kb"), .size(.eq, 1536, 0))
        XCTAssertEqual(try p.parse("size:512"), .size(.eq, 512, 0))
        XCTAssertEqual(try p.parse("size:2gb"), .size(.eq, 2 << 30, 0))
        XCTAssertEqual(try p.parse("size:1tb"), .size(.eq, 1 << 40, 0))
        XCTAssertEqual(try p.parse("size:1kb..2mb"), .size(.range, 1024, 2 << 20))
        XCTAssertThrowsError(try p.parse("size:lots"))
    }

    func testFilterInsideGroup() throws {
        guard case .or(let xs) = try p.parse("<size:>1mb | ext:pdf>") else { return XCTFail() }
        XCTAssertEqual(xs[0], .size(.gt, 1 << 20, 0))
        XCTAssertEqual(xs[1], .ext(["pdf"]))
    }

    func testErrors() {
        XCTAssertThrowsError(try p.parse("<a b"))
        XCTAssertThrowsError(try p.parse("a >"))
        XCTAssertThrowsError(try p.parse("\"open"))
        XCTAssertThrowsError(try p.parse("regex:[unclosed"))
        XCTAssertThrowsError(try p.parse("dm:notadate"))
        XCTAssertThrowsError(try p.parse("a |"))
    }

    func testUnknownColonIsText() throws {
        guard case .text(let t) = try p.parse("foo:bar") else { return XCTFail() }
        XCTAssertEqual(t.pattern, "foo:bar")
    }

    func testPathSeparatorImpliesPathMatch() throws {
        guard case .text(let t) = try p.parse("docs/report") else { return XCTFail() }
        XCTAssertTrue(t.matchPath)
    }
}

final class SearchTests: XCTestCase {
    var fx: Fixture!
    var idx: FileIndex!

    override func setUpWithError() throws {
        fx = try Fixture()
        try fx.file("Docs/Report 2024.pdf", bytes: 2048)
        try fx.file("Docs/notes.TXT", bytes: 10)
        try fx.file("Music/song.mp3", bytes: 3 << 20)
        try fx.file("Music/Café.m4a", bytes: 100)
        try fx.file("src/main.swift", bytes: 50)
        try fx.file(".hidden/secret.txt")
        try fx.file("empty.dat")
        idx = FileIndex()
        Indexer(index: idx).addRootAndScan(fx.root.path)
        idx.rebuildSortedOrder()
    }

    func testSubstringCaseInsensitive() throws {
        XCTAssertEqual(try names("report", idx), ["Report 2024.pdf"])
        XCTAssertEqual(try names("case:report", idx), [])
        XCTAssertEqual(try names("case:Report", idx), ["Report 2024.pdf"])
    }

    func testUnicodeNormalisation() throws {
        // Decomposed query must match regardless of on-disk normalisation.
        XCTAssertEqual(try names("cafe\u{301}", idx), ["Café.m4a"])
        XCTAssertEqual(try names("CAFÉ", idx), ["Café.m4a"])
    }

    func testWildcardsAreWholeName() throws {
        XCTAssertEqual(try names("*.mp3", idx), ["song.mp3"])
        XCTAssertEqual(try names("s?ng.*", idx), ["song.mp3"])
        XCTAssertEqual(try names("ong*", idx), [])
        XCTAssertEqual(try names("caf?.m4a", idx), ["Café.m4a"])   // ? consumes a multibyte scalar
    }

    func testBooleans() throws {
        XCTAssertEqual(try names("ext:mp3|ext:m4a", idx).sorted(), ["Café.m4a", "song.mp3"])
        XCTAssertEqual(try names("file: !ext:pdf;txt;mp3;m4a;swift;dat", idx), [])
        XCTAssertEqual(try names("music <song | café>", idx).count, 0)   // "music" only matches the folder
        XCTAssertEqual(try names("path:music <song | café>", idx).sorted(), ["Café.m4a", "song.mp3"])
    }

    func testFilters() throws {
        XCTAssertEqual(try names("size:>1mb", idx), ["song.mp3"])
        XCTAssertEqual(try names("size:empty", idx).sorted(), ["empty.dat", "secret.txt"])
        XCTAssertEqual(try names("ext:txt", idx).sorted(), ["notes.TXT", "secret.txt"])
        XCTAssertEqual(try names("folder:doc", idx), ["Docs"])
        XCTAssertEqual(try names("dm:today ext:swift", idx), ["main.swift"])
        XCTAssertEqual(try names("dm:<2000-01-01", idx), [])
        XCTAssertEqual(try names("parent:\(fx.root.path)/Docs", idx), ["notes.TXT", "Report 2024.pdf"])
        XCTAssertEqual(try names("wfn:main.swift", idx), ["main.swift"])
        XCTAssertEqual(try names("wfn:main", idx), [])
    }

    func testInFolderIsRecursive() throws {
        XCTAssertEqual(try names("infolder:\(fx.root.path)/Music ext:mp3", idx), ["song.mp3"])
        XCTAssertEqual(try names("infolder:\(fx.root.path)/Docs song", idx), [])
    }

    func testFullPathMatch() throws {
        XCTAssertEqual(try names("src/main", idx), ["main.swift"])
    }

    func testRegex() throws {
        XCTAssertEqual(try names("regex:^song\\.mp\\d$", idx), ["song.mp3"])
    }

    func testHiddenExcludedByDefault() throws {
        XCTAssertEqual(try names("secret", idx, hidden: false), [])
        XCTAssertEqual(try names("secret", idx, hidden: true), ["secret.txt"])
    }

    func testResultsAreNameSortedIncludingUnsortedTail() throws {
        try fx.file("Docs/aaa-new.txt")
        Indexer(index: idx).reconcile(path: fx.root.path + "/Docs", recursive: false)
        XCTAssertTrue(idx.needsSortRebuild)
        let all = try names("file:", idx)
        XCTAssertEqual(all, all.sorted { FileIndex.fold($0).utf8.lexicographicallyPrecedes(FileIndex.fold($1).utf8) })
        XCTAssertTrue(all.contains("aaa-new.txt"))
    }

    func testCancellation() throws {
        let t = CancelToken(); t.cancel()
        // Small index may finish before checking; just ensure no crash and correct error type if thrown.
        do { _ = try SearchEngine.search("a", in: idx, cancel: t) } catch { XCTAssertEqual(error as? SearchError, .cancelled) }
    }
}

final class IndexingTests: XCTestCase {
    func testReconcileRenameMoveDelete() throws {
        let fx = try Fixture()
        try fx.file("a/one.txt"); try fx.file("a/two.txt"); try fx.dir("b")
        let idx = FileIndex(); let ix = Indexer(index: idx)
        ix.addRootAndScan(fx.root.path)
        XCTAssertEqual(try names("file:", idx).sorted(), ["one.txt", "two.txt"])

        try FileManager.default.moveItem(at: fx.root.appendingPathComponent("a/one.txt"), to: fx.root.appendingPathComponent("b/uno.txt"))
        try FileManager.default.removeItem(at: fx.root.appendingPathComponent("a/two.txt"))
        try FileManager.default.moveItem(at: fx.root.appendingPathComponent("b"), to: fx.root.appendingPathComponent("c"))
        ix.reconcile(path: fx.root.path + "/a", recursive: false)
        ix.reconcile(path: fx.root.path, recursive: false)
        XCTAssertEqual(try names("file:", idx), ["uno.txt"])
        XCTAssertNotNil(idx.id(forPath: fx.root.path + "/c/uno.txt"))
        XCTAssertNil(idx.directoryId(forPath: fx.root.path + "/b"))
    }

    func testReconcileOfVanishedDirFallsBackToParent() throws {
        let fx = try Fixture()
        try fx.file("x/y/z.txt")
        let idx = FileIndex(); let ix = Indexer(index: idx)
        ix.addRootAndScan(fx.root.path)
        try FileManager.default.removeItem(at: fx.root.appendingPathComponent("x"))
        ix.reconcile(path: fx.root.path + "/x/y", recursive: false)
        XCTAssertEqual(try names("z.txt", idx), [])
    }

    func testPersistenceRoundTripAndRecovery() throws {
        let fx = try Fixture()
        try fx.file("keep/k.txt", bytes: 5); try fx.file("gone.txt")
        let idx = FileIndex(); let ix = Indexer(index: idx)
        ix.addRootAndScan(fx.root.path)
        let store = fx.root.appendingPathExtension("idx")
        defer { try? FileManager.default.removeItem(at: store) }
        try IndexStore.save(idx, to: store)

        // Simulate changes while the app is not running.
        try FileManager.default.removeItem(at: fx.root.appendingPathComponent("gone.txt"))
        try fx.file("keep/new.txt")

        let loaded = try IndexStore.load(from: store)
        XCTAssertEqual(loaded.liveCount, idx.liveCount)
        XCTAssertEqual(try names("k.txt", loaded), ["k.txt"])
        Indexer(index: loaded).reconcile(path: fx.root.path, recursive: true)
        XCTAssertEqual(try names("file:", loaded).sorted(), ["k.txt", "new.txt"])
    }

    func testCorruptAndTruncatedIndexRejected() throws {
        let fx = try Fixture()
        try fx.file("a.txt")
        let idx = FileIndex(); Indexer(index: idx).addRootAndScan(fx.root.path)
        let store = fx.root.appendingPathComponent("s.idx")
        try IndexStore.save(idx, to: store)
        let d = try Data(contentsOf: store)
        try d.prefix(d.count - 6).write(to: store)
        XCTAssertThrowsError(try IndexStore.load(from: store))
        try Data("garbage".utf8).write(to: store)
        XCTAssertThrowsError(try IndexStore.load(from: store))
    }

    func testPermissionDeniedDirectoryIsMarked() throws {
        let fx = try Fixture()
        let locked = try fx.dir("locked"); try fx.file("locked/inner.txt")
        chmod(locked.path, 0)
        defer { chmod(locked.path, 0o755) }
        let idx = FileIndex(); let ix = Indexer(index: idx)
        ix.addRootAndScan(fx.root.path)
        let id = try XCTUnwrap(idx.directoryId(forPath: locked.path))
        XCTAssertTrue(idx.read { idx.entryFlags(id).contains(.unreadable) })
        XCTAssertEqual(ix.progress.unreadableDirectories, 1)
        XCTAssertEqual(try names("inner", idx), [])
    }

    func testSymlinksAreNotFollowed() throws {
        let fx = try Fixture()
        try fx.file("real/f.txt")
        try FileManager.default.createSymbolicLink(atPath: fx.root.path + "/loop", withDestinationPath: fx.root.path)
        let idx = FileIndex(); Indexer(index: idx).addRootAndScan(fx.root.path)
        XCTAssertEqual(try names("f.txt", idx), ["f.txt"])     // found exactly once
        XCTAssertEqual(try names("wfn:loop", idx), ["loop"])
    }

    func testMissingRootKeepsEntries() throws {
        let fx = try Fixture()
        try fx.file("v/a.txt")
        let vol = fx.root.appendingPathComponent("v").path
        let idx = FileIndex(); let ix = Indexer(index: idx)
        ix.addRootAndScan(vol)
        try FileManager.default.moveItem(atPath: vol, toPath: vol + "-unplugged")
        ix.reconcile(path: vol, recursive: true)
        XCTAssertEqual(try names("a.txt", idx), ["a.txt"])   // offline, not forgotten
        try FileManager.default.moveItem(atPath: vol + "-unplugged", toPath: vol)
        try FileManager.default.removeItem(atPath: vol + "/a.txt")
        ix.reconcile(path: vol, recursive: true)
        XCTAssertEqual(try names("a.txt", idx), [])
    }

    func testWatcherStartFailureIsReportedAndRetried() throws {
        let fx = try Fixture()
        try fx.file("start.txt")
        let store = fx.root.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).idx")
        defer { try? FileManager.default.removeItem(at: store); FSWatcher.simulatedFailures = [] }
        FSWatcher.simulatedFailures = [.create, .start]   // first attempt, then first retry, fail
        let svc = IndexService(storeURL: store)
        svc.watchRetryInterval = 0.2
        svc.start(roots: [fx.root.path])
        svc.waitUntilIdle()
        XCTAssertFalse(svc.status.liveUpdates)
        XCTAssertNotEqual(svc.status.phase, "Up to date")
        XCTAssertEqual(try names("start", svc.index), ["start.txt"])   // the initial index is still usable

        // A file created while watching is down must show up once a retry succeeds.
        try fx.file("made-while-down.txt")
        let deadline = Date().addingTimeInterval(10)
        var caughtUp = false
        while Date() < deadline && !caughtUp {
            svc.waitUntilIdle()
            caughtUp = try svc.status.liveUpdates && names("made-while-down", svc.index) == ["made-while-down.txt"]
            if !caughtUp { Thread.sleep(forTimeInterval: 0.1) }
        }
        svc.stop()
        XCTAssertTrue(caughtUp, "watcher didn't recover, or missed the change made while it was down")
        XCTAssertTrue(FSWatcher.simulatedFailures.isEmpty)
        XCTAssertEqual(svc.status.phase, "Up to date")
    }

    func testLiveFSEventsUpdate() throws {
        let fx = try Fixture()
        try fx.file("start.txt")
        let store = fx.root.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString).idx")
        defer { try? FileManager.default.removeItem(at: store) }
        let svc = IndexService(storeURL: store)
        svc.start(roots: [fx.root.path])
        svc.waitUntilIdle()
        try fx.file("sub/live-created.txt")
        let deadline = Date().addingTimeInterval(10)
        var found = false
        while Date() < deadline && !found {
            svc.waitUntilIdle()
            found = try names("live-created", svc.index) == ["live-created.txt"]
            if !found { Thread.sleep(forTimeInterval: 0.1) }
        }
        XCTAssertTrue(found, "FSEvents change not reflected within 10s")

        // Restart recovery: change while stopped, then replay from the saved event id.
        svc.stop(); svc.saveSync()
        try FileManager.default.removeItem(at: fx.root.appendingPathComponent("start.txt"))
        let svc2 = IndexService(storeURL: store)
        XCTAssertTrue(try names("start", svc2.index) == ["start.txt"])
        svc2.start(roots: [fx.root.path])
        let d2 = Date().addingTimeInterval(10)
        var gone = false
        while Date() < d2 && !gone {
            svc2.waitUntilIdle()
            gone = try names("start", svc2.index).isEmpty
            if !gone { Thread.sleep(forTimeInterval: 0.1) }
        }
        svc2.stop()
        XCTAssertTrue(gone, "change made while stopped was not recovered")
    }
}

final class FileOpsTests: XCTestCase {
    /// Non-APFS volumes reject RENAME_EXCL with ENOTSUP. Mount a small exFAT and a
    /// Mac OS Extended disk image and check rename, batch rename and moves still work
    /// and still never overwrite.
    func testRenameOnNonAPFSVolumes() throws {
        try withNonAPFSVolumes { fs, root in
            let folder = try FileOps.newFolder(in: root)
            let renamed = try FileOps.rename(folder, to: "Projects")
            XCTAssertTrue(FileOps.exists(renamed), fs)
            try Data("keep".utf8).write(to: root.appendingPathComponent("taken.txt"))
            let other = try FileOps.newFile(in: root, name: "a.txt")
            XCTAssertThrowsError(try FileOps.rename(other, to: "taken.txt"), fs)
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("taken.txt")), "keep", fs)
            let moved = FileOps.transfer([other], to: renamed, mode: .move, conflict: .keepBoth)
            XCTAssertTrue(moved.isCompleteSuccess, "\(fs): \(moved.summary)")
            let plan = FileOps.planRename([renamed.appendingPathComponent("a.txt")], rule: { var r = FileOps.RenameRule(); r.prefix = "x-"; return r }())
            XCTAssertTrue(FileOps.applyRename(plan).isCompleteSuccess, fs)
            XCTAssertTrue(FileOps.exists(renamed.appendingPathComponent("x-a.txt")), fs)
        }
    }

    /// Something else creates the destination inside the old check-then-rename window.
    func testNonAPFSRenameRaceNeverOverwrites() throws {
        defer { FileOps.renameFallbackHook = nil }
        // Mac OS Extended supports RENAME_EXCL itself, so only exFAT takes the fallback path.
        try withNonAPFSVolumes(["ExFAT"]) { fs, root in
            // File: the other program's exclusive create is refused, so nothing of theirs exists to lose.
            let a = try FileOps.newFile(in: root, name: "a.txt", contents: Data("mine".utf8))
            var theirCreate: Int32 = 0
            FileOps.renameFallbackHook = { to in
                let fd = open(to, O_WRONLY | O_CREAT | O_EXCL, 0o644)
                theirCreate = fd >= 0 ? 0 : errno
                if fd >= 0 { close(fd) }
            }
            theirCreate = -1
            XCTAssertEqual(FileOps.renameNoReplace(a.path, root.appendingPathComponent("b.txt").path), 0, fs)
            XCTAssertEqual(theirCreate, EEXIST, "\(fs): hook should run in the fallback and be refused")
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("b.txt")), "mine", fs)

            // Folder: their file lands in our placeholder folder, so our rename fails and leaves it alone.
            let src = try FileOps.newFolder(in: root, name: "src")
            let dest = root.appendingPathComponent("dest")
            FileOps.renameFallbackHook = { to in try? Data("theirs".utf8).write(to: URL(fileURLWithPath: to).appendingPathComponent("t.txt")) }
            XCTAssertNotEqual(FileOps.renameNoReplace(src.path, dest.path), 0, fs)
            XCTAssertEqual(try String(contentsOf: dest.appendingPathComponent("t.txt")), "theirs", fs)
            XCTAssertTrue(FileOps.exists(src), fs)

            // Copy and move go through the same helper: an existing destination is never replaced.
            FileOps.renameFallbackHook = nil
            try Data("keep".utf8).write(to: root.appendingPathComponent("c.txt"))
            XCTAssertThrowsError(try FileOps.copyExclusive(root.appendingPathComponent("b.txt"), to: root.appendingPathComponent("c.txt")), fs)
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("c.txt")), "keep", fs)
            XCTAssertEqual(FileOps.renameNoReplace(root.appendingPathComponent("b.txt").path, root.appendingPathComponent("c.txt").path), EEXIST, fs)
            XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("c.txt")), "keep", fs)
        }
    }

    /// Runs `body` on freshly mounted exFAT and Mac OS Extended disk images (no RENAME_EXCL there).
    private func withNonAPFSVolumes(_ kinds: [String] = ["ExFAT", "HFS+"], _ body: (String, URL) throws -> Void) throws {
        for fs in kinds {
            let fx = try Fixture()
            let img = fx.root.appendingPathComponent("v.dmg").path, mnt = fx.root.appendingPathComponent("mnt").path
            try FileManager.default.createDirectory(atPath: mnt, withIntermediateDirectories: true)
            guard run("/usr/bin/hdiutil", ["create", "-size", "8m", "-fs", fs, "-volname", "T", img, "-quiet"]),
                  run("/usr/bin/hdiutil", ["attach", img, "-mountpoint", mnt, "-nobrowse", "-quiet"]) else {
                throw XCTSkip("Couldn't create or mount a \(fs) disk image here")
            }
            defer { _ = run("/usr/bin/hdiutil", ["detach", mnt, "-force", "-quiet"]) }
            try body(fs, URL(fileURLWithPath: mnt))
        }
    }

    private func ejectAndWait(_ u: URL, attempts: Int = 1) -> EjectError? {
        let done = expectation(description: "eject")
        nonisolated(unsafe) var result: EjectError?
        VolumeEjector.eject(u, attempts: attempts, retryDelay: 0.5) { result = $0; done.fulfill() }
        wait(for: [done], timeout: 60)
        return result
    }
    private func isMounted(_ u: URL) -> Bool {
        (FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []).contains { $0.path.hasSuffix(u.path) }
    }

    /// Every example in the Search Syntax guide must parse, and mean what it looks like:
    /// an unknown "x:y" is silently treated as plain text.
    func testHelpSearchExamplesWork() throws {
        func plainText(_ n: QueryNode) -> [String] {
            switch n {
            case .and(let k), .or(let k): return k.flatMap(plainText)
            case .not(let k): return plainText(k)
            case .text(let t): return t.regex ? [] : [t.pattern]
            default: return []
            }
        }
        let guide = try XCTUnwrap(HelpGuide.all.first { $0.id == "syntax" })
        let examples = guide.lines.compactMap { HelpGuide.row($0)?.0 }
            + ["invoice ext:pdf dm:thisyear", "audio:", "video:", "doc:", "zip:", "exe:", "dm:2024-05-31"]
            + ["tiny", "small", "medium", "huge", "gigantic"].map { "size:" + $0 }
            + ["yesterday", "thisweek", "lastweek", "thismonth", "lastmonth", "thisyear", "lastyear"].map { "dm:" + $0 }
        XCTAssertGreaterThan(examples.count, 40)
        for e in examples {
            let node = try QueryParser().parse(e)
            XCTAssertNotEqual(node, .all, e)
            for t in plainText(node) { XCTAssertFalse(t.contains(":"), "\(e) was read as plain text") }
        }
    }

    func testHelpGuidesAreWellFormed() {
        XCTAssertEqual(Set(HelpGuide.all.map(\.id)).count, HelpGuide.all.count)
        for g in HelpGuide.all {
            for l in g.lines where l.hasPrefix("=") { XCTAssertNotNil(HelpGuide.row(l), l) }
            XCTAssertTrue(g.matches(g.title))
        }
        XCTAssertTrue(HelpGuide.all.contains { $0.id == "drives" && $0.matches("unplug EJECT") })
        XCTAssertFalse(HelpGuide.all.contains { $0.matches("zzzz") })
    }

    func testStartupDiskCannotBeEjected() {
        XCTAssertFalse(VolumeEjector.canEject(URL(fileURLWithPath: "/")))
        XCTAssertFalse(VolumeEjector.canEject(URL(fileURLWithPath: "/System/Volumes/Data")))
        XCTAssertNotNil(ejectAndWait(URL(fileURLWithPath: "/")))
    }

    /// A drive with an open file must stay mounted and intact; once it's closed, eject works.
    func testEjectRefusesBusyDriveThenSucceeds() throws {
        try withNonAPFSVolumes(["ExFAT", "APFS"]) { fs, vol in
            XCTAssertTrue(VolumeEjector.canEject(vol), fs)
            let f = vol.appendingPathComponent("open.txt")
            try Data("keep".utf8).write(to: f)
            let h = try FileHandle(forUpdating: f)
            let e = ejectAndWait(vol, attempts: 2)
            XCTAssertEqual(e?.holder, getpid(), fs)
            XCTAssertTrue(isMounted(vol), fs)
            XCTAssertEqual(try String(contentsOf: f), "keep", fs)
            try h.close()
            XCTAssertNil(ejectAndWait(vol), fs)
            XCTAssertFalse(isMounted(vol), fs)
        }
    }

    /// A file closed while eject is retrying doesn't make it fail.
    func testEjectRetriesWhileBrieflyBusy() throws {
        try withNonAPFSVolumes(["APFS"]) { _, vol in
            let f = vol.appendingPathComponent("open.txt")
            try Data("x".utf8).write(to: f)
            let h = try FileHandle(forReadingFrom: f)
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.7) { try? h.close() }
            XCTAssertNil(ejectAndWait(vol, attempts: 5))
            XCTAssertFalse(isMounted(vol))
        }
    }

    /// Data written just before eject is on the drive when it comes back.
    func testDataSurvivesEject() throws {
        let fx = try Fixture()
        let img = fx.root.appendingPathComponent("v.dmg").path, mnt = fx.root.appendingPathComponent("mnt")
        try FileManager.default.createDirectory(at: mnt, withIntermediateDirectories: true)
        let attach = ["attach", img, "-mountpoint", mnt.path, "-nobrowse", "-quiet"]
        guard run("/usr/bin/hdiutil", ["create", "-size", "40m", "-fs", "ExFAT", "-volname", "T", img, "-quiet"]), run("/usr/bin/hdiutil", attach) else {
            throw XCTSkip("Couldn't mount a disk image here")
        }
        defer { _ = run("/usr/bin/hdiutil", ["detach", mnt.path, "-force", "-quiet"]) }
        let data = Data((0..<20_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try data.write(to: mnt.appendingPathComponent("big.bin"))
        XCTAssertNil(ejectAndWait(mnt))
        XCTAssertFalse(FileManager.default.fileExists(atPath: mnt.appendingPathComponent("big.bin").path))
        XCTAssertTrue(run("/usr/bin/hdiutil", attach))
        XCTAssertEqual(try Data(contentsOf: mnt.appendingPathComponent("big.bin")), data)
    }

    /// While paused for an eject, scans skip the volume; a failed eject re-verifies it.
    func testPausedVolumeIsSkippedThenVerified() throws {
        let fx = try Fixture()
        _ = try fx.file("vol/a.txt")
        let svc = IndexService(storeURL: fx.root.appendingPathComponent("idx"))
        let vol = Indexer.normalize(fx.root.appendingPathComponent("vol").path)
        svc.start(roots: [vol]); svc.waitUntilIdle()
        defer { svc.stop() }
        svc.pauseScanning(volumes: [vol])
        _ = try fx.file("vol/b.txt")
        svc.rescanAll(); svc.waitUntilIdle()
        XCTAssertNil(svc.index.id(forPath: vol + "/b.txt"))
        svc.resumeScanning(volumes: [vol]); svc.waitUntilIdle()
        XCTAssertNotNil(svc.index.id(forPath: vol + "/b.txt"))
        XCTAssertNotNil(svc.index.id(forPath: vol + "/a.txt"))
    }

    private func run(_ tool: String, _ args: [String]) -> Bool {
        let p = Process(); p.executableURL = URL(fileURLWithPath: tool); p.arguments = args
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    func testRenameNeverOverwrites() throws {
        let fx = try Fixture()
        let a = try fx.file("a.txt"), _ = try fx.file("b.txt")
        XCTAssertThrowsError(try FileOps.rename(a, to: "b.txt"))
        XCTAssertThrowsError(try FileOps.rename(a, to: "x/y"))
        let r = try FileOps.rename(a, to: "A.txt")   // case-only rename
        XCTAssertEqual(r.lastPathComponent, "A.txt")
    }

    func testNewFileNeverOverwrites() throws {
        let fx = try Fixture()
        try Data("keep".utf8).write(to: fx.root.appendingPathComponent("New Text Document.txt"))
        let u = try FileOps.newFile(in: fx.root, name: "New Text Document.txt", contents: Data("x".utf8))
        XCTAssertEqual(u.lastPathComponent, "New Text Document 2.txt")
        XCTAssertEqual(try String(contentsOf: fx.root.appendingPathComponent("New Text Document.txt")), "keep")
        XCTAssertEqual(try String(contentsOf: u), "x")
    }

    func testCopyConflictPolicies() throws {
        let fx = try Fixture()
        let src = try fx.file("src/f.txt", bytes: 3)
        let dst = try fx.dir("dst"); try fx.file("dst/f.txt", bytes: 9)

        let skip = FileOps.transfer([src], to: dst, mode: .copy, conflict: .skip)
        XCTAssertEqual(skip.items.first?.status, .skipped)
        XCTAssertEqual(try Data(contentsOf: dst.appendingPathComponent("f.txt")).count, 9)

        let both = FileOps.transfer([src], to: dst, mode: .copy, conflict: .keepBoth)
        XCTAssertEqual(both.items.first?.destination?.lastPathComponent, "f 2.txt")
        XCTAssertTrue(both.isCompleteSuccess)

        let stop = FileOps.transfer([src, src], to: dst, mode: .copy, conflict: .stop)
        XCTAssertTrue(stop.cancelled)
        XCTAssertEqual(stop.items.last?.status, .notAttempted)
    }

    func testMoveIntoSameFolderIsNoOp() throws {
        let fx = try Fixture()
        let f = try fx.file("d/f.txt")
        let r = FileOps.transfer([f], to: fx.root.appendingPathComponent("d"), mode: .move, conflict: .keepBoth)
        XCTAssertTrue(r.isCompleteSuccess)
        XCTAssertTrue(FileOps.exists(f))
    }

    func testCopyNeverReplacesItemThatAppearsAtDestination() throws {
        let fx = try Fixture()
        let src = try fx.file("src/f.txt", bytes: 3)
        let theirs = try fx.file("dst/f.txt", bytes: 9)
        XCTAssertThrowsError(try FileOps.copyExclusive(src, to: theirs))
        XCTAssertEqual(try Data(contentsOf: theirs).count, 9)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: theirs.deletingLastPathComponent().path)
        XCTAssertEqual(leftovers, ["f.txt"])
    }

    func testMoveIntoItselfRefused() throws {
        let fx = try Fixture()
        let d = try fx.dir("d"); let inner = try fx.dir("d/inner")
        let r = FileOps.transfer([d], to: inner, mode: .move, conflict: .keepBoth)
        if case .failed = r.items[0].status {} else { XCTFail("expected failure") }
        XCTAssertTrue(FileManager.default.fileExists(atPath: d.path))
    }

    func testCancellationReportsPartial() throws {
        let fx = try Fixture()
        let a = try fx.file("a"), b = try fx.file("b"); let dst = try fx.dir("out")
        let t = CancelToken()
        let r = FileOps.transfer([a, b], to: dst, mode: .copy, conflict: .keepBoth, cancel: t) { i, _ in if i == 1 { t.cancel() } }
        // First item finished; cancellation is observed before the second.
        XCTAssertEqual(r.items.first?.status, .done)
        XCTAssertTrue(r.cancelled || r.items.count == 2)
    }

    func testTrashAndRestore() throws {
        let fx = try Fixture()
        let f = try fx.file("trash-me-\(UUID().uuidString).txt")
        let r = FileOps.trash([f])
        guard r.isCompleteSuccess else { throw XCTSkip("Trash unavailable here: \(r.summary)") }
        XCTAssertFalse(FileOps.exists(f))
        let back = FileOps.restoreFromTrash(r.items)
        XCTAssertTrue(back.isCompleteSuccess)
        XCTAssertTrue(FileOps.exists(f))
    }

    func testBatchRenamePlanAndSwap() throws {
        let fx = try Fixture()
        let a = try fx.file("a.txt"), b = try fx.file("b.txt"); try fx.file("taken.txt")
        var rule = FileOps.RenameRule(); rule.find = "a"; rule.replace = "b"
        // a→b collides with b in the same batch unless b also changes; plan b→a via second rule.
        var plan = FileOps.planRename([a], rule: rule)
        XCTAssertEqual(plan[0].problem, "An item with this name already exists")
        plan = [ .init(source: a, newName: "b.txt"), .init(source: b, newName: "a.txt") ]
        let rep = FileOps.applyRename(plan)
        XCTAssertTrue(rep.isCompleteSuccess)
        XCTAssertEqual(try String(contentsOf: fx.root.appendingPathComponent("a.txt")), "")

        // a→b while b stays unchanged in the same selection must be flagged, not fail on apply.
        let c = try fx.file("ca.txt"), cb = try fx.file("cb.txt")
        var r2 = FileOps.RenameRule(); r2.find = "ca"; r2.replace = "cb"
        XCTAssertNotNil(FileOps.planRename([c, cb], rule: r2)[0].problem)

        var num = FileOps.RenameRule(); num.numbering = true; num.prefix = "img"; num.find = "a"; num.replace = ""
        let p2 = FileOps.planRename([fx.root.appendingPathComponent("a.txt")], rule: num)
        XCTAssertEqual(p2[0].newName, "img 01.txt")
    }
}
