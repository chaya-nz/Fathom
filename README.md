# Fathom

A native macOS file manager with Everything-style instant filename search. It's built with Swift, SwiftUI and AppKit, and it's inspired by [Everything](https://www.voidtools.com) from voidtools. It is an independent implementation: no code, icons or branding are taken from Everything.

![Fathom browsing a folder with the preview pane showing folder stats](docs/screenshots/browse.png)

More: [search](docs/screenshots/search.png) · [large icons in dark mode](docs/screenshots/icons-dark.png) · [chaya.co.nz/fathom](https://chaya.co.nz/fathom)

<a href="https://www.buymeacoffee.com/jswnz" target="_blank" rel="noopener noreferrer"><img src="https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png" alt="Buy Me a Coffee" height="60" width="217"></a>

- **Minimum macOS:** 14 Sonoma. **Architectures:** Apple Silicon and Intel (universal binary).
- **Distribution model:** not sandboxed. It is meant for Developer ID signing and notarization, not the Mac App Store (see [Distribution](#permissions--distribution)).
- **Privacy:** filenames, the index, search history and saved searches stay on the Mac. The app makes no network connections and sends no telemetry.

## Install

1. Download `Fathom-0.1.2.dmg` from the [latest release](https://github.com/chaya-nz/Fathom/releases/latest) and open it.
2. Drag **Fathom** onto **Applications**.
3. Open Fathom. The first time, macOS asks *"Fathom" is an app downloaded from the internet. Are you sure you want to open it?* Click **Open**.

Requires macOS 14 Sonoma or later, on Apple silicon or Intel.

Fathom 0.1.1 and later are signed by **Chaya Ltd** and notarized by Apple, so there's no "Open Anyway" step. If you still have 0.1.0, which wasn't notarized, replace it with the latest release. Because 0.1.1 uses a new app ID (`nz.co.chaya.fathom`), macOS treats it as a new app: your settings, pins and folder permissions start fresh once, while your search index carries over.

Fathom may then ask for these permissions. Click **Allow** for the ones you want searchable:

- **Desktop, Documents and Downloads folders:** Fathom reads file names there so it can search them. It doesn't open or upload your files.
- **Removable and network volumes:** asked when you browse or index an external or network drive, for the same reason.
- **Full Disk Access (optional):** only needed to search places macOS protects, such as Mail, Messages and Safari data. Fathom works without it; to turn it on, go to System Settings › Privacy & Security › Full Disk Access.

The global quick-search shortcut needs no extra permission.

## Build & run

Requires Xcode 15 or later (tested with Xcode 27.1 and Swift 6.4 on macOS 27.0.1).

```bash
swift test                                   # core tests (parser, search, indexing, FSEvents, file ops)
swift run Fathom                             # debug run
./Packaging/build-app.sh                     # dist/Fathom.app (universal, ad-hoc signed) + dist/Fathom-<version>.dmg
swift build -c release --product fathom-bench && .build/release/fathom-bench 1000000 30
.build/release/fathom-bench --fs "$TMPDIR" 200000   # real filesystem scan benchmark (disposable tree)
```

On first launch Fathom indexes your home folder. You can change the indexed locations in **Settings › Indexed Locations**.

## Architecture

| Module (`Sources/FathomCore`) | Responsibility |
|---|---|
| `FileIndex` | Struct-of-arrays index: raw UTF-8 names plus case-folded NFC names, parent ids, size, mtime and flags. Uses a pthread read/write lock. Deletions are tombstoned. A name-sorted permutation means results arrive already sorted by name. |
| `Indexer` | Reconciles a directory listing (`readdir` + `fstatat`, no symlink following, no device crossing, dataless/cloud files are never materialised) against the index. The initial scan, FSEvents updates and recovery rescans all use this same diff path. |
| `FSWatcher` | Directory-level FSEvents stream with persisted event ids. Handles MustScanSubDirs, dropped events, wrapped ids and root-changed events. |
| `IndexService` | Lifecycle: load, start watching, scan or verify, apply events on a serial queue, then save. Also handles history-UUID validation and volume reconnects. |
| `IndexStore` | Versioned binary format. Writes are atomic (temp file plus rename) and have a trailer check. A corrupt file or format change is moved aside as `.bad` and the index is rebuilt. |
| `Query` / `SearchEngine` | Parser for a subset of Everything's syntax, compiled into matcher nodes. Matching runs in parallel, in order-preserving chunks, with cancellation and a regex time budget. |
| `FileOps` | Trash, put-back, rename without replacing (`RENAME_EXCL`, or an exclusive-create claim where that flag is unsupported), new folder, duplicate, copy/move with conflict policies, and two-phase batch rename. |
| `Sources/Fathom` | The app. A SwiftUI shell with a virtualised AppKit `NSTableView` for results, Quick Look, drag & drop, a global hotkey panel, tabs and dual panes. |

### Why a custom index instead of Spotlight

Spotlight (`NSMetadataQuery` / `mdfind`) needs no scanning, but it fails several requirements:

- It skips excluded and privacy-restricted locations, many hidden files and some volumes.
- Its import lag is unbounded.
- Its query language can't express Everything's semantics, such as substring-anywhere matching, wildcards and the OR/AND precedence.
- It can't report coverage honestly.

NTFS-specific tricks Everything uses (MFT and USN journal reads) have no APFS equivalent. Fathom therefore keeps its own persistent filename index and maintains it with FSEvents. Fathom does not use Spotlight at all, so it does not depend on Spotlight being enabled.

### Recovery model

- **On quit,** and every 2 minutes when the index has changed, the index is saved along with the last applied FSEvents id and the FSEvents database UUID of each root.
- **On launch with a matching UUID,** FSEvents replays everything that changed since the saved id. This is covered by `testLiveFSEventsUpdate`, which deletes a file while the service is stopped.
- **When history is unusable** (UUID mismatch, missing id, wrapped ids or dropped events), every root is reconciled recursively. The reconcile is a diff, so unchanged entries keep their ids.
- **Changes during the initial scan:** the stream starts *before* the scan, and events queue behind it on the same serial queue.
- **Disconnected roots** keep their last-known entries and show as *offline*. When the volume mounts again, the root is re-verified.

## Performance (measured, not promised)

Measurements were taken on an Apple M5 MacBook with 16 GB RAM, running macOS 27.0.1 with a release build. Full output is in `docs/bench-index.txt` and `docs/bench-fs.txt`.

**Index-query benchmark:** 1,000,000 synthetic entries, warm index, 30 iterations each, engine time only (no UI).

| query | results | p50 ms | p95 ms |
|---|---:|---:|---:|
| `r` | 555,416 | 3.8 | 4.6 |
| `report` | 65,109 | 6.2 | 7.1 |
| `invoice 12` | 3,177 | 7.0 | 7.7 |
| `café` | 65,613 | 6.1 | 8.1 |
| `*.pdf` | 63,152 | 12.0 | 13.0 |
| `ext:jpg;png size:>10mb` | 106,840 | 14.9 | 17.3 |
| `report \| invoice !draft` | 124,106 | 22.3 | 24.9 |
| `src/test` (full-path match) | 0 | 35.6 | 40.0 |
| `regex:^img_.*\d{4}\.heic$` | 2,138 | 229 | 238 |

Other measurements:

- **Memory and index file (1M synthetic entries):** about 130 MB resident for the index. The index file is 43.8 MB; saving takes 0.08 s and loading 1.5 s.
- **Sorting 1M results** by size or date takes about 210 ms. The default name order costs nothing extra.
- **Real filesystem scan:** 202,041 entries took 0.57 s (about 350k entries/s, 33 MB RSS) on a fresh synthetic tree on the internal SSD. A home folder with cold caches will be slower.

**Not measured:**

- End-to-end keystroke-to-pixel latency in the UI.
- Idle CPU over long periods.
- Very large real homes.

Regex queries miss the 100 ms target at 1M entries.

## Permissions & distribution

- **Not sandboxed.** A file manager has to browse and operate on arbitrary user-chosen locations, and FSEvents-based reindexing of whole volumes is impractical with sandbox security-scoped bookmarks. The right channel is Developer ID signing plus notarization.
- **Access prompts:** macOS asks for access to Desktop, Documents, Downloads, removable and network volumes the first time they are read. Usage strings are in `Info.plist`.
- **Full Disk Access** is only needed for TCC-protected data, such as Mail, Messages, Safari or other apps' containers. It does **not** grant access to folders that other users' POSIX permissions protect. The app says so where such folders appear, in the coverage popover and the browse error state.
- **No root privileges** are needed or used.
- **Signing status:** releases are signed with Developer ID (Chaya Ltd) and notarized by Apple, with the ticket stapled to the DMG. Without signing settings, `build-app.sh` signs ad hoc for local use. To build a notarized release:

  ```bash
  xcrun notarytool store-credentials fathom-notary --team-id 28ASK3JA33   # once
  SIGN_IDENTITY="Developer ID Application: Chaya Ltd (28ASK3JA33)" NOTARY_PROFILE=fathom-notary ./Packaging/build-app.sh
  ```

## Filesystem notes

- **No-overwrite guarantee:** rename, move, batch rename and copy never replace an existing item. On APFS and Mac OS Extended this is atomic (`RENAME_EXCL`). exFAT, FAT and some network shares don't support that, so Fathom first claims the name with an exclusive create of an empty placeholder and then renames over it. Anything that appears at that name afterwards is refused or left alone. One narrow gap remains there: a program that opens Fathom's brief, empty placeholder *file* without exclusive create, and writes into it, loses what it wrote. On network shares, exclusive create is only as reliable as the server.
- **Symlinks** are indexed but never followed, so loops are impossible.
- **Other devices:** the indexer never crosses onto another device from a root (`st_dev` check).
- **Packages** (`.app`, libraries) are indexed as single items. Settings can turn on indexing their contents.
- **Hidden files:** dot-files, `UF_HIDDEN` items and anything under a hidden folder are indexed. They are filtered from results unless **Show hidden files** is on.
- **Ejecting drives:** the eject button next to a drive uses macOS's own unmount, which finishes pending writes first and refuses while any file is open. Fathom never forces it. "Safe to unplug" appears only after macOS has let go of the drive. If a drive holds several volumes, Fathom names them and asks first, because ejecting disconnects all of them.
- **Case-sensitive volumes:** names are stored exactly as on disk. Matching is case-insensitive unless the query uses `case:`.
- **Unicode:** composed and decomposed spellings match each other because matching uses NFC + lowercase.
- **Cloud placeholders:** the scanner sets `IOPOL_MATERIALIZE_DATALESS_FILES_OFF`, so listing never downloads file contents. Dataless directories that can't be listed show as unreadable.
- **Network shares:** they can be added as roots, but FSEvents only reports changes made from this Mac. Use **Rescan All** for an authoritative refresh. No periodic auto-rescan exists yet.

## Feature checklist

**Implemented and tested** (automated tests):

- Query parser: AND, OR (binds tighter than AND), `!`, `< >` grouping and quotes.
- Wildcards, full-path terms, `ext:`, `size:`, `dm:`, `file:`/`folder:`, `parent:`, `case:`, `wfn:`, `path:`, `regex:` and type macros.
- Errors for invalid queries.
- Parallel search with cancellation and a regex timeout.
- Reconcile handles create, rename, move and delete. A vanished directory falls back to its parent.
- Ejecting: busy drives refuse and stay intact, brief holds are retried, data written just before eject survives, the startup disk can't be ejected.
- Persistence round trip; rejection of corrupt and truncated index files; recovery after downtime.
- Live FSEvents updates and replay after a restart.
- Permission-denied folders are marked; symlinks are not followed; an offline root keeps its entries.
- File operations: rename never overwrites (including a destination created mid-rename on exFAT); copy conflicts support keep both, skip and stop; moving a folder into itself is refused; partial results on cancellation; Trash and restore; batch rename with conflict detection and swaps.

**Implemented, verified manually (launched the app):**

- Help menu and the searchable Help window. The guides live in `HelpGuides.swift`; a test checks every search example.
- App launch, indexing a chosen folder, the live results table, sidebar and status bar.

**Implemented but not exercised in a UI test:**

- Sortable columns, multi-select and selection preservation across live updates.
- Context menu: Open, Open With, Reveal, Copy, Copy Path, Rename, Batch Rename, Duplicate, Trash.
- Quick Look (Space), Return to open, ⌘⌫ to Trash, ⌘↑ / ⌘[ / ⌘].
- Breadcrumb browsing and back/forward.
- Drag & drop to and from Finder and between panes, with conflict prompt, progress and Stop.
- Undo for Trash, rename, move and duplicate.
- Tabs (⌘T) and dual pane (toolbar button).
- Global quick-search panel. The shortcut is chosen from a list of presets.
- Search history, and the coverage, permission and offline states.

**Partial:**

- The global shortcut offers presets only; there is no free-form key recorder.
- Network shares have no periodic refresh.
- Undo for "New Folder" is not offered (deliberately).
- Accessibility labels exist for controls and rows, but no VoiceOver pass has been done.

**Deferred:**

- Grid view.
- Folder sizes.
- Content search.
- Index exclusion rules.
- Configurable columns.
- A UI automation test suite.

## Known issues

- Each root is shown as a result row with its full path. This is useful, but it looks odd at the top of name-sorted results.
- Sorting by Location builds a path for every result. Expect about 1 s for over 1M results.
- The `Kind` column uses Uniform Type descriptions based on the extension only; it doesn't inspect file contents.
- The name sort is a byte-wise comparison of folded names, not Finder's locale-aware "natural" sort. Browse mode does use the natural sort.


## Screenshots and demo mode

The screenshots use made-up files, never a real home folder. To recreate them:

```bash
swift Packaging/make-demo.swift /Users/Shared/Alex
FATHOM_DEMO_HOME=/Users/Shared/Alex FATHOM_DEMO_SIZE=1320x820 dist/Fathom.app/Contents/MacOS/Fathom -ApplePersistenceIgnoreState YES
```

In demo mode Fathom treats `FATHOM_DEMO_HOME` as the home folder and uses its own fresh settings and index, so your real settings and index are left alone.

## Support

Fathom is free. If it saves you time, you can buy me a coffee:

<a href="https://www.buymeacoffee.com/jswnz" target="_blank" rel="noopener noreferrer"><img src="https://cdn.buymeacoffee.com/buttons/v2/default-yellow.png" alt="Buy Me a Coffee" height="60" width="217"></a>

## License

MIT. See [LICENSE](LICENSE).
