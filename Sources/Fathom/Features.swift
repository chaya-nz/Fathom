import AppKit
import SwiftUI
import Charts
import QuickLookThumbnailing
import FathomCore

// MARK: - View modes

enum ViewMode: String, CaseIterable, Identifiable {
    case details, small, medium, large
    var id: String { rawValue }
    var label: String {
        switch self {
        case .details: return "Details"
        case .small: return "Small icons"
        case .medium: return "Medium icons"
        case .large: return "Large icons"
        }
    }
    var symbol: String {
        switch self {
        case .details: return "list.bullet"
        case .small: return "square.grid.4x3.fill"
        case .medium: return "square.grid.3x2"
        case .large: return "square.grid.2x2"
        }
    }
    var thumb: CGFloat { self == .small ? 18 : self == .medium ? 64 : 150 }
}

// MARK: - New file templates

enum NewFileKind: String, CaseIterable, Identifiable {
    case text, markdown, rtf, html, json, csv, shell, empty
    var id: String { rawValue }
    var label: String {
        switch self {
        case .text: return "Text Document"
        case .markdown: return "Markdown Document"
        case .rtf: return "Rich Text Document"
        case .html: return "HTML Document"
        case .json: return "JSON File"
        case .csv: return "CSV Spreadsheet"
        case .shell: return "Shell Script"
        case .empty: return "Empty File"
        }
    }
    var symbol: String {
        switch self {
        case .text: return "doc.text"
        case .markdown: return "text.alignleft"
        case .rtf: return "doc.richtext"
        case .html: return "chevron.left.forwardslash.chevron.right"
        case .json: return "curlybraces"
        case .csv: return "tablecells"
        case .shell: return "terminal"
        case .empty: return "doc"
        }
    }
    var fileName: String {
        switch self {
        case .text: return "New Text Document.txt"
        case .markdown: return "New Document.md"
        case .rtf: return "New Rich Text Document.rtf"
        case .html: return "New Page.html"
        case .json: return "New File.json"
        case .csv: return "New Spreadsheet.csv"
        case .shell: return "New Script.sh"
        case .empty: return "untitled"
        }
    }
    var template: String {
        switch self {
        case .rtf: return "{\\rtf1\\ansi\\deff0 {\\fonttbl {\\f0 Helvetica;}}\n\\f0\\fs24 \n}"
        case .html: return "<!doctype html>\n<html>\n<head>\n  <meta charset=\"utf-8\">\n  <title></title>\n</head>\n<body>\n\n</body>\n</html>\n"
        case .json: return "{}\n"
        case .shell: return "#!/bin/zsh\n\n"
        case .markdown: return "# \n"
        default: return ""
        }
    }
}

// MARK: - Volumes

struct VolumeInfo: Equatable {
    var name: String
    var total: Int64
    var available: Int64
    var used: Int64 { max(0, total - available) }
    var fraction: Double { total > 0 ? Double(used) / Double(total) : 0 }

    static func of(_ url: URL) -> VolumeInfo? {
        let keys: Set<URLResourceKey> = [.volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        guard let v = try? url.resourceValues(forKeys: keys), let total = v.volumeTotalCapacity else { return nil }
        // "Important usage" includes purgeable space but is only reported for the startup
        // disk; other drives return 0, so fall back to the plain available capacity.
        let important = v.volumeAvailableCapacityForImportantUsage ?? 0
        let avail = important > 0 ? important : Int64(v.volumeAvailableCapacity ?? 0)
        return VolumeInfo(name: v.volumeName ?? url.lastPathComponent, total: Int64(total), available: avail)
    }

    var freeText: String {
        let f = ByteCountFormatter(); f.countStyle = .file
        return "\(f.string(fromByteCount: available)) free of \(f.string(fromByteCount: total))"
    }
}

struct UsageBar: View {
    let fraction: Double
    var height: CGFloat = 4
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Color(Theme.border))
                Capsule().fill(fraction > 0.9 ? Color.red : Color(Theme.accent)).frame(width: g.size.width * min(1, max(0, fraction)))
            }
        }
        .frame(height: height)
        .accessibilityElement().accessibilityLabel("\(Int(fraction * 100)) percent used")
    }
}

// MARK: - Folder statistics

enum FileCategory: String, CaseIterable, Identifiable {
    case images = "Images", video = "Video", audio = "Audio", documents = "Documents", code = "Code",
         archives = "Archives", apps = "Apps", other = "Other"
    var id: String { rawValue }
    var color: Color {
        switch self {
        case .images: return .teal
        case .video: return .purple
        case .audio: return .orange
        case .documents: return .blue
        case .code: return .green
        case .archives: return .brown
        case .apps: return .pink
        case .other: return .gray
        }
    }
    static let map: [String: FileCategory] = {
        var m: [String: FileCategory] = [:]
        for e in ["jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "tif", "tiff", "bmp", "svg", "raw", "cr2", "cr3", "nef", "arw", "dng", "psd", "ico", "avif"] { m[e] = .images }
        for e in ["mov", "mp4", "m4v", "mkv", "avi", "wmv", "webm", "mpg", "mpeg", "3gp"] { m[e] = .video }
        for e in ["mp3", "m4a", "aac", "wav", "aif", "aiff", "flac", "alac", "ogg", "opus", "wma", "caf"] { m[e] = .audio }
        for e in ["pdf", "doc", "docx", "pages", "txt", "rtf", "md", "odt", "xls", "xlsx", "numbers", "csv", "ppt", "pptx", "key", "epub"] { m[e] = .documents }
        for e in ["swift", "c", "h", "m", "mm", "cpp", "hpp", "js", "ts", "tsx", "jsx", "py", "rb", "go", "rs", "java", "kt", "json", "yaml", "yml", "toml", "xml", "html", "css", "sh", "zsh", "sql", "php", "cs", "lua"] { m[e] = .code }
        for e in ["zip", "gz", "tgz", "bz2", "xz", "7z", "rar", "tar", "dmg", "iso", "pkg", "zst"] { m[e] = .archives }
        for e in ["app", "dylib", "framework", "exe", "appex"] { m[e] = .apps }
        return m
    }()
    static func of(name: String, isPackage: Bool) -> FileCategory {
        let ext = (name as NSString).pathExtension.lowercased()
        if isPackage && ext == "app" { return .apps }
        return map[ext] ?? .other
    }
}

struct CategoryTotal: Identifiable {
    var category: FileCategory
    var count: Int
    var bytes: Int64
    var id: String { category.rawValue }
}

struct FolderStats {
    struct FileRef: Identifiable { var path: String; var name: String; var size: Int64; var mtime: Int64; var id: String { path } }

    var url: URL
    var filesHere = 0
    var foldersHere = 0
    var bytesHere: Int64 = 0
    /// Subfolder totals come from the index; nil when the folder is outside indexed locations.
    var recursive: Bool = false
    var totalFiles = 0
    var totalFolders = 0
    var totalBytes: Int64 = 0
    var categories: [CategoryTotal] = []
    var largest: [FileRef] = []
    var newest: FileRef?
    var oldest: FileRef?
    var volume: VolumeInfo?

    static func compute(url: URL, items: [RowInfo], index: FileIndex, includeHidden: Bool) -> FolderStats {
        var s = FolderStats(url: url)
        for r in items { if r.isDir && !r.isPackage { s.foldersHere += 1 } else { s.filesHere += 1; s.bytesHere += r.size } }
        s.volume = VolumeInfo.of(url)

        var cats: [FileCategory: (Int, Int64)] = [:]
        var largest: [FileRef] = []
        func consider(_ f: FileRef) {
            if largest.count < 5 || f.size > largest.last!.size {
                largest.append(f); largest.sort { $0.size > $1.size }
                if largest.count > 5 { largest.removeLast() }
            }
            if f.mtime > 0 {
                if s.newest == nil || f.mtime > s.newest!.mtime { s.newest = f }
                if s.oldest == nil || f.mtime < s.oldest!.mtime { s.oldest = f }
            }
        }

        let path = Indexer.normalize(url.path)
        if index.directoryId(forPath: path) != nil,
           let out = try? SearchEngine.run(.inFolder(path), in: index, options: SearchOptions(includeHidden: includeHidden)) {
            s.recursive = true
            index.read {
                for id in out.ids {
                    let f = index.entryFlags(id)
                    if f.contains(.directory) && !f.contains(.package) { s.totalFolders += 1; continue }
                    let name = index.name(of: id), size = index.fileSize(id)
                    s.totalFiles += 1; s.totalBytes += size
                    let c = FileCategory.of(name: name, isPackage: f.contains(.package))
                    cats[c, default: (0, 0)].0 += 1; cats[c, default: (0, 0)].1 += size
                    if largest.count < 5 || size > largest.last!.size || index.modified(id) > (s.newest?.mtime ?? 0) || index.modified(id) < (s.oldest?.mtime ?? .max) {
                        consider(FileRef(path: index.path(of: id), name: name, size: size, mtime: index.modified(id)))
                    }
                }
            }
        } else {
            for r in items where !(r.isDir && !r.isPackage) {
                let c = FileCategory.of(name: r.name, isPackage: r.isPackage)
                cats[c, default: (0, 0)].0 += 1; cats[c, default: (0, 0)].1 += r.size
                consider(FileRef(path: r.path, name: r.name, size: r.size, mtime: r.mtime))
            }
            s.totalFiles = s.filesHere; s.totalFolders = s.foldersHere; s.totalBytes = s.bytesHere
        }
        s.categories = cats.map { CategoryTotal(category: $0.key, count: $0.value.0, bytes: $0.value.1) }.sorted { $0.bytes > $1.bytes }
        s.largest = largest
        return s
    }
}

/// Shown in the right-hand pane when nothing is selected in a folder.
struct StatsPanel: View {
    let stats: FolderStats
    @ObservedObject var model: PaneModel
    private let f: ByteCountFormatter = { let f = ByteCountFormatter(); f.countStyle = .file; return f }()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Image(systemName: "folder.fill").font(.system(size: 26)).foregroundStyle(Color(Theme.folder))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(FileManager.default.displayName(atPath: stats.url.path)).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                        Text("\(stats.filesHere.formatted()) files, \(stats.foldersHere.formatted()) folders").foregroundStyle(.secondary)
                    }
                }

                section("Size") {
                    fact("Files in this folder", f.string(fromByteCount: stats.bytesHere))
                    if stats.recursive {
                        fact("Including subfolders", f.string(fromByteCount: stats.totalBytes))
                        fact("All files", stats.totalFiles.formatted())
                        fact("All subfolders", stats.totalFolders.formatted())
                    } else {
                        Text("Subfolder totals are available for folders inside indexed locations.").font(.caption).foregroundStyle(.secondary)
                    }
                }

                if !stats.categories.isEmpty {
                    section(stats.recursive ? "File types (including subfolders)" : "File types") {
                        Chart(stats.categories) { c in
                            SectorMark(angle: .value("Size", max(c.bytes, 1)), innerRadius: .ratio(0.6), angularInset: 1)
                                .foregroundStyle(c.category.color)
                        }
                        .frame(height: 130)
                        .accessibilityLabel("File types chart")
                        ForEach(stats.categories) { c in
                            HStack(spacing: 6) {
                                Circle().fill(c.category.color).frame(width: 8, height: 8)
                                Text(c.category.rawValue)
                                Spacer()
                                Text("\(c.count.formatted())").foregroundStyle(.secondary).monospacedDigit()
                                Text(f.string(fromByteCount: c.bytes)).monospacedDigit().frame(width: 70, alignment: .trailing)
                            }
                        }
                    }
                }

                if !stats.largest.isEmpty {
                    section("Largest files") {
                        ForEach(stats.largest) { r in
                            Button { reveal(r.path) } label: {
                                HStack { Text(r.name).lineLimit(1).truncationMode(.middle); Spacer(); Text(f.string(fromByteCount: r.size)).foregroundStyle(.secondary).monospacedDigit() }
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain).help(r.path)
                        }
                    }
                }

                if stats.newest != nil || stats.oldest != nil {
                    section("Activity") {
                        if let n = stats.newest { dated("Most recent", n) }
                        if let o = stats.oldest { dated("Oldest", o) }
                    }
                }

                if let v = stats.volume {
                    section("Drive · \(v.name)") {
                        UsageBar(fraction: v.fraction, height: 8)
                        Text(v.freeText).foregroundStyle(.secondary)
                        if v.total > 0 && stats.recursive {
                            Text("This folder uses \(String(format: "%.1f", Double(stats.totalBytes) / Double(v.total) * 100))% of the drive").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .font(.system(size: 11))
            .padding(12)
        }
    }

    func section<C: View>(_ title: String, @ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title.uppercased()).font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            c()
        }
    }
    func fact(_ k: String, _ v: String) -> some View {
        HStack { Text(k).foregroundStyle(.secondary); Spacer(); Text(v).monospacedDigit() }
    }
    func dated(_ k: String, _ r: FolderStats.FileRef) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(k).foregroundStyle(.secondary)
            Button { reveal(r.path) } label: { Text(r.name).lineLimit(1).truncationMode(.middle) }.buttonStyle(.plain).help(r.path)
            Text(Date(timeIntervalSince1970: TimeInterval(r.mtime)).formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.tertiary)
        }
    }
    func reveal(_ path: String) {
        let u = URL(fileURLWithPath: path)
        model.pendingSelect = [path]
        model.browse(u.deletingLastPathComponent())
    }
}

// MARK: - Thumbnails & icon views

final class ThumbCache: @unchecked Sendable {
    static let shared = ThumbCache()
    let cache: NSCache<NSString, NSImage> = { let c = NSCache<NSString, NSImage>(); c.countLimit = 2000; return c }()
}

struct ThumbView: View {
    let row: RowInfo
    let size: CGFloat
    @State private var image: NSImage?

    var body: some View {
        Group {
            if row.isDir && !row.isPackage {
                Image(systemName: "folder.fill").resizable().aspectRatio(contentMode: .fit)
                    .foregroundStyle(Color(Theme.folder)).padding(size * 0.06)
            } else {
                Image(nsImage: image ?? TypeInfo.shared.icon(path: row.path, ext: row.ext, isDir: row.isDir, isPackage: row.isPackage))
                    .resizable().interpolation(.high).aspectRatio(contentMode: .fit)
            }
        }
        .frame(width: size, height: size)
        .task(id: "\(row.path)#\(Int(size))") { await load() }
    }

    func load() async {
        guard size > 24, !(row.isDir && !row.isPackage), row.exists else { return }
        let key = "\(row.path)#\(Int(size))#\(row.mtime)" as NSString
        if let c = ThumbCache.shared.cache.object(forKey: key) { image = c; return }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let req = QLThumbnailGenerator.Request(fileAt: row.url, size: CGSize(width: size, height: size), scale: scale, representationTypes: .all)
        if let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req) {
            ThumbCache.shared.cache.setObject(rep.nsImage, forKey: key)
            image = rep.nsImage
        }
    }
}

/// Small / medium / large icon views. Lazily renders only visible items.
struct IconGrid: View {
    @ObservedObject var model: PaneModel
    @EnvironmentObject var services: AppServices
    @State private var selected: Set<Int> = []
    @State private var anchor: Int?
    @State private var hover: Int?
    @Environment(\.undoManager) private var undo

    var body: some View {
        let mode = model.viewMode
        let n = model.rows.count
        let cols = [GridItem(.adaptive(minimum: mode == .small ? 210 : mode.thumb + 36, maximum: mode == .small ? 320 : mode.thumb + 60), spacing: mode == .small ? 2 : 8, alignment: .top)]
        ScrollView {
            LazyVGrid(columns: cols, alignment: .leading, spacing: mode == .small ? 0 : 10) {
                ForEach(0..<n, id: \.self) { i in cell(i, mode) }
            }
            .padding(10)
        }
        .background(Color(Theme.content).onTapGesture { setSelection([]) })
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(.return) { model.open(rows(selected)); return .handled }
        .onKeyPress(keys: [.delete]) { press in
            guard press.modifiers.contains(.command) else { return .ignored }
            model.trash(rows(selected), undo: undo); return .handled
        }
        .onChange(of: model.reloadToken) { _, _ in
            // Keep selection on refresh when the same paths are still present.
            let keep = model.pendingSelect.isEmpty ? model.selection.map(\.path) : model.pendingSelect
            model.pendingSelect = []
            setSelection(Set(keep.compactMap { model.rows.position(ofPath: $0) }))
        }
    }

    func rows(_ s: Set<Int>) -> [RowInfo] { s.sorted().filter { $0 < model.rows.count }.map { model.rows.row($0) } }

    func setSelection(_ s: Set<Int>) {
        selected = s
        model.selection = rows(s)
    }

    func click(_ i: Int) {
        let m = NSEvent.modifierFlags
        if m.contains(.command) {
            var s = selected; if s.contains(i) { s.remove(i) } else { s.insert(i) }; setSelection(s); anchor = i
        } else if m.contains(.shift), let a = anchor {
            setSelection(Set(min(a, i)...max(a, i)))
        } else {
            setSelection([i]); anchor = i
        }
    }

    @ViewBuilder func cell(_ i: Int, _ mode: ViewMode) -> some View {
        let r = model.rows.row(i)
        let isSel = selected.contains(i)
        Group {
            if mode == .small {
                HStack(spacing: 6) {
                    ThumbView(row: r, size: 16)
                    Text(r.name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 6).frame(height: 24)
            } else {
                VStack(spacing: 4) {
                    ThumbView(row: r, size: mode.thumb)
                    Text(r.name).lineLimit(2).multilineTextAlignment(.center).truncationMode(.middle)
                        .frame(maxWidth: mode.thumb + 30)
                }
                .padding(6)
                .frame(maxWidth: .infinity)
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(r.exists ? Color.primary : Color.secondary)
        .background(RoundedRectangle(cornerRadius: 4).fill(isSel ? Color(Theme.selection) : hover == i ? Color(Theme.hover) : .clear))
        .contentShape(Rectangle())
        .onHover { hover = $0 ? i : (hover == i ? nil : hover) }
        .gesture(TapGesture(count: 2).onEnded { setSelection([i]); model.open([r]) }
            .exclusively(before: TapGesture().onEnded { click(i) }))
        .onDrag { NSItemProvider(object: r.url as NSURL) }
        .contextMenu { menu(i, r) }
        .help(r.name)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(r.name)
        .accessibilityAddTraits(isSel ? .isSelected : [])
    }

    @ViewBuilder func menu(_ i: Int, _ r: RowInfo) -> some View {
        let targets = selected.contains(i) ? rows(selected) : [r]
        Button("Open") { model.open(targets) }
        Button("Reveal in Finder") { model.reveal(targets) }
        if targets.count == 1, r.isDir && !r.isPackage {
            Button("Open in New Tab") { WindowOpener.shared.openTab(r.path) }
            if services.isPinned(r.url) { Button("Unpin from Quick access") { services.unpin(r.url.standardizedFileURL.path) } }
            else { Button("Pin to Quick access") { services.pin(r.url) } }
        }
        Divider()
        if targets.count == 1 { Button("Rename…") { model.renameTarget = r } }
        else { Button("Batch Rename \(targets.count) Items…") { model.batchRenameTargets = targets.map(\.url) } }
        Button("Duplicate") { model.duplicate(targets, undo: undo) }
        Button("Move to Trash") { model.trash(targets, undo: undo) }
        Divider()
        Button("Cut") { model.cutFiles(targets) }
        Button("Copy") { model.copyFiles(targets) }
        Button("Copy Path") { model.copyPaths(targets) }
    }
}
