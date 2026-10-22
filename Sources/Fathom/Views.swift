import AppKit
import SwiftUI
import FathomCore

// MARK: - Window

struct BrowserWindow: View {
    @StateObject private var left = PaneModel()
    @StateObject private var right = PaneModel()
    @State private var dual = false
    @State private var activeRight = false
    @EnvironmentObject var services: AppServices

    var active: PaneModel { dual && activeRight ? right : left }

    var body: some View {
        NavigationSplitView {
            Sidebar(model: active)
                .navigationSplitViewColumnWidth(min: 170, ideal: 200, max: 280)
        } detail: {
            Group {
                if dual {
                    HSplitView {
                        PaneView(model: left, isActive: !activeRight).onTapGesture { activeRight = false }.simultaneousGesture(TapGesture().onEnded { activeRight = false })
                        PaneView(model: right, isActive: activeRight).simultaneousGesture(TapGesture().onEnded { activeRight = true })
                    }
                } else {
                    PaneView(model: left, isActive: true)
                }
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .navigation) {
                Button { active.goBack() } label: { Image(systemName: "chevron.left") }
                    .help("Back (⌘[)").disabled(!active.canGoBack).keyboardShortcut("[", modifiers: .command)
                    .accessibilityLabel("Back")
                Button { active.goForward() } label: { Image(systemName: "chevron.right") }
                    .help("Forward (⌘])").disabled(!active.canGoForward).keyboardShortcut("]", modifiers: .command)
                    .accessibilityLabel("Forward")
            }
            ToolbarItem(placement: .primaryAction) {
                Toggle(isOn: $dual) { Image(systemName: "rectangle.split.2x1") }
                    .help("Dual pane (⇧⌘D)").keyboardShortcut("d", modifiers: [.command, .shift])
                    .accessibilityLabel("Dual pane")
            }
        }
        .navigationTitle(title)
        .background(WindowTabbing())
        .frame(minWidth: 760, minHeight: 420)
    }

    var title: String {
        switch active.mode {
        case .search: return active.query.isEmpty ? "Fathom" : active.query
        case .browse(let u): return FileManager.default.displayName(atPath: u.path)
        }
    }
}

/// Makes new windows open as tabs of the current window.
struct WindowTabbing: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { v.window?.tabbingMode = .preferred; v.window?.tabbingIdentifier = "FathomBrowser" }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: - Sidebar

struct Sidebar: View {
    @ObservedObject var model: PaneModel
    @EnvironmentObject var services: AppServices
    @State private var volumes: [URL] = []

    var body: some View {
        List {
            Section("Search") {
                row("Everything", "magnifyingglass") { model.showSearch() }
            }
            Section("Favorites") {
                ForEach(favorites, id: \.self) { u in
                    row(FileManager.default.displayName(atPath: u.path), icon(for: u)) { model.browse(u) }
                }
            }
            Section("Locations") {
                ForEach(volumes, id: \.self) { v in
                    row(FileManager.default.displayName(atPath: v.path), v.path == "/" ? "internaldrive" : "externaldrive") { model.browse(v) }
                }
            }
            if !services.saved.isEmpty {
                Section("Saved Searches") {
                    ForEach(services.saved) { s in
                        row(s.name, "star") { model.showSearch(s.query) }
                            .contextMenu { Button("Delete Saved Search") { services.deleteSaved(s) } }
                            .help(s.query)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .onAppear(perform: loadVolumes)
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in loadVolumes() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in loadVolumes() }
    }

    var favorites: [URL] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        return [home, home.appendingPathComponent("Desktop"), home.appendingPathComponent("Documents"),
                home.appendingPathComponent("Downloads"), URL(fileURLWithPath: "/Applications")]
            .filter { fm.fileExists(atPath: $0.path) }
    }

    func icon(for u: URL) -> String {
        switch u.lastPathComponent {
        case "Desktop": return "menubar.dock.rectangle"
        case "Documents": return "doc"
        case "Downloads": return "arrow.down.circle"
        case "Applications": return "square.grid.2x2"
        default: return "house"
        }
    }

    func row(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(title, systemImage: symbol).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle()) }
            .buttonStyle(.plain)
    }

    func loadVolumes() {
        volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
    }
}

// MARK: - Pane

struct PaneView: View {
    @ObservedObject var model: PaneModel
    var isActive: Bool
    var compact = false
    @EnvironmentObject var services: AppServices
    @FocusState private var searchFocused: Bool
    @State private var showHelp = false
    @State private var showSave = false
    @State private var saveName = ""
    @Environment(\.undoManager) private var undo

    var body: some View {
        VStack(spacing: 0) {
            header
            if let e = model.queryError {
                Label(e, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.bottom, 6)
                    .accessibilityLabel("Query error: \(e)")
            }
            Divider()
            ZStack {
                ResultsTable(model: model)
                emptyState
            }
            Divider()
            StatusBar(model: model)
        }
        .overlay(alignment: .top) { if isActive && !compact { Rectangle().fill(Color.accentColor.opacity(0.0)).frame(height: 0) } }
        .onChange(of: model.focusSearchToken) { _, _ in searchFocused = true }
        .focusedSceneValue(\.pane, isActive ? model : nil)
        .onAppear { if model.mode == .search { searchFocused = true } }
        .sheet(item: $model.renameTarget) { r in RenameSheet(row: r) { model.rename(r, to: $0, undo: undo) } }
        .sheet(isPresented: Binding(get: { !model.batchRenameTargets.isEmpty }, set: { if !$0 { model.batchRenameTargets = [] } })) {
            BatchRenameSheet(urls: model.batchRenameTargets) { rep in model.report(rep, verb: "Renamed"); model.refresh() }
        }
    }

    @ViewBuilder var header: some View {
        HStack(spacing: 8) {
            if case .browse(let u) = model.mode, !compact {
                Breadcrumbs(url: u) { model.browse($0) }
                Spacer()
                Button { model.showSearch() } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.borderless).help("Search everything (⌘F)").accessibilityLabel("Search")
            } else {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Search filenames — try  report ext:pdf dm:thisyear", text: $model.query)
                    .textFieldStyle(.plain)
                    .font(.system(size: compact ? 18 : 15))
                    .focused($searchFocused)
                    .onSubmit { services.recordHistory(model.query); model.focusTableToken += 1 }
                    .onKeyPress(.downArrow) { model.focusTableToken += 1; return .handled }
                    .onKeyPress(.escape) { if model.query.isEmpty { return .ignored }; model.query = ""; return .handled }
                    .accessibilityLabel("Search query")
                if !model.query.isEmpty {
                    Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless).foregroundStyle(.secondary).accessibilityLabel("Clear search")
                }
                Menu {
                    if services.history.isEmpty { Text("No recent searches") }
                    ForEach(services.history.prefix(15), id: \.self) { h in Button(h) { model.query = h } }
                    Divider()
                    Button("Save Search…") { saveName = model.query; showSave = true }.disabled(model.query.isEmpty)
                    Button("Clear History") { services.clearHistory() }.disabled(services.history.isEmpty)
                } label: { Image(systemName: "clock.arrow.circlepath") }
                    .menuStyle(.borderlessButton).fixedSize().help("Recent and saved searches").accessibilityLabel("Search history")
                Button { showHelp.toggle() } label: { Image(systemName: "questionmark.circle") }
                    .buttonStyle(.borderless).help("Search syntax").accessibilityLabel("Search syntax help")
                    .popover(isPresented: $showHelp, arrowEdge: .bottom) { SyntaxHelp() }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, compact ? 12 : 8)
        .alert("Save Search", isPresented: $showSave) {
            TextField("Name", text: $saveName)
            Button("Save") { services.saveSearch(name: saveName.isEmpty ? model.query : saveName, query: model.query) }
            Button("Cancel", role: .cancel) {}
        } message: { Text(model.query) }
    }

    @ViewBuilder var emptyState: some View {
        if let e = model.browseError {
            ContentUnavailableView {
                Label("Can't Show This Folder", systemImage: "lock.fill")
            } description: { Text(e) } actions: {
                if e.contains("Full Disk Access") {
                    Button("Open Privacy Settings") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!)
                    }
                }
            }
        } else if model.rows.count == 0 && model.queryError == nil {
            if model.mode == .search && services.status.isBusy && services.status.entries == 0 {
                ContentUnavailableView("Building the index…", systemImage: "hourglass", description: Text("Results appear as folders are scanned."))
            } else if model.mode == .search && !model.query.isEmpty {
                ContentUnavailableView.search(text: model.query)
            } else if model.mode != .search {
                ContentUnavailableView("Empty Folder", systemImage: "folder")
            }
        }
    }
}

struct Breadcrumbs: View {
    let url: URL
    let go: (URL) -> Void
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 2) {
                ForEach(Array(components.enumerated()), id: \.offset) { i, u in
                    if i > 0 { Image(systemName: "chevron.compact.right").foregroundStyle(.tertiary).font(.caption).accessibilityHidden(true) }
                    Button(FileManager.default.displayName(atPath: u.path)) { go(u) }
                        .buttonStyle(.borderless)
                        .fontWeight(i == components.count - 1 ? .semibold : .regular)
                        .foregroundStyle(i == components.count - 1 ? .primary : .secondary)
                }
            }
        }
        .accessibilityElement(children: .contain).accessibilityLabel("Path")
    }
    var components: [URL] {
        var out: [URL] = []; var u = url.standardizedFileURL
        while true { out.insert(u, at: 0); if u.path == "/" { break }; u = u.deletingLastPathComponent() }
        return out
    }
}

struct StatusBar: View {
    @ObservedObject var model: PaneModel
    @EnvironmentObject var services: AppServices
    @State private var showCoverage = false

    var body: some View {
        let s = services.status
        HStack(spacing: 10) {
            Text(model.info).monospacedDigit()
            if !model.warnings.isEmpty { Text(model.warnings.joined(separator: "; ")).foregroundStyle(.orange) }
            if let op = model.operation {
                ProgressView().controlSize(.small)
                Text(op.text)
                if let c = op.cancel { Button("Stop") { c.cancel() }.controlSize(.small) }
            }
            Spacer()
            if s.isBusy { ProgressView().controlSize(.small); Text(s.phase).lineLimit(1).truncationMode(.middle) }
            Button { showCoverage.toggle() } label: {
                HStack(spacing: 4) {
                    if s.unreadableDirectories > 0 || !s.offlineRoots.isEmpty { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                    Text("\(s.entries.formatted()) indexed").monospacedDigit()
                }
            }
            .buttonStyle(.borderless)
            .help("Index coverage")
            .popover(isPresented: $showCoverage) { CoverageView().padding().frame(width: 360) }
        }
        .font(.caption).foregroundStyle(.secondary)
        .padding(.horizontal, 12).padding(.vertical, 5)
    }
}

struct CoverageView: View {
    @EnvironmentObject var services: AppServices
    var body: some View {
        let s = services.status
        VStack(alignment: .leading, spacing: 8) {
            Text("Index Coverage").font(.headline)
            Text("\(s.entries.formatted()) items in \(s.roots.count) location\(s.roots.count == 1 ? "" : "s"). Only these locations are searched:")
            ForEach(s.roots, id: \.self) { r in
                Label((r as NSString).abbreviatingWithTildeInPath, systemImage: s.offlineRoots.contains(r) ? "externaldrive.badge.xmark" : "folder")
                    .foregroundStyle(s.offlineRoots.contains(r) ? .orange : .primary)
            }
            if !s.offlineRoots.isEmpty {
                Text("Offline locations keep their last known contents and are re-verified when they reconnect.").font(.callout).foregroundStyle(.secondary)
            }
            if s.unreadableDirectories > 0 {
                Text("\(s.unreadableDirectories) folder\(s.unreadableDirectories == 1 ? "" : "s") couldn't be read (permissions or privacy protection). Their contents are missing from results. Full Disk Access helps only for macOS privacy-protected locations, not for folders other users own.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let n = s.loadNote { Text(n).font(.callout).foregroundStyle(.orange) }
            if let saved = s.lastSaved { Text("Index saved \(saved.formatted(date: .omitted, time: .shortened))").font(.caption).foregroundStyle(.secondary) }
            HStack {
                Button("Rescan Now") { services.service.rescanAll() }
                SettingsLink { Text("Locations…") }
            }
        }
    }
}

// MARK: - Syntax help

struct SyntaxHelp: View {
    let rows: [(String, String)] = [
        ("report invoice", "Both words (AND, any order)"),
        ("jpg | png", "Either (OR binds tighter than AND)"),
        ("!draft", "Exclude"),
        ("<a | b> c", "Grouping with < >"),
        ("\"two words\"", "Exact phrase; quotes also escape | ! < >"),
        ("*.pdf   rep?rt", "Wildcards match the whole name"),
        ("docs/2024", "A term with / matches the full path"),
        ("ext:jpg;png", "Extension list"),
        ("size:>10mb  size:1kb..5mb  size:large", "Size (files only; 1 KB = 1024 B)"),
        ("dm:today  dm:2024-05  dm:>2024-01-01  dm:last7days", "Date modified"),
        ("file:  folder:", "Only files / folders (also as prefix: folder:src)"),
        ("parent:~/Documents", "Direct children of a folder"),
        ("case:  wfn:  path:", "Case-sensitive, whole filename, match full path"),
        ("regex:^IMG_\\d+\\.heic$", "Regular expression (time-limited)"),
        ("audio: video: pic: doc: zip: exe:", "Type macros"),
    ]
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Search Syntax").font(.headline)
            Text("A documented subset of Everything's syntax. Matching is case- and accent-normalisation-insensitive by default.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                ForEach(rows, id: \.0) { r in
                    GridRow {
                        Text(r.0).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        Text(r.1).font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            Text("Differences from Everything: no content search, no folder sizes, no `count:`/`dupe:` functions; ext:/size: apply to files only; `<`/`>` after a filter name are comparisons.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding().frame(width: 560)
    }
}

// MARK: - Rename

extension RowInfo: Identifiable { var id: String { path } }

struct RenameSheet: View {
    let row: RowInfo
    let commit: (String) -> Void
    @State private var name = ""
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Rename “\(row.name)”").font(.headline)
            TextField("Name", text: $name).focused($focused).onSubmit(apply).frame(width: 360)
            HStack { Spacer(); Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Rename", action: apply).keyboardShortcut(.defaultAction).disabled(name.isEmpty || name == row.name) }
        }
        .padding()
        .onAppear { name = row.name; focused = true }
    }
    func apply() { dismiss(); if name != row.name { commit(name) } }
}

struct BatchRenameSheet: View {
    let urls: [URL]
    let done: (OpReport) -> Void
    @State private var rule = FileOps.RenameRule()
    @Environment(\.dismiss) private var dismiss

    var plan: [FileOps.RenamePlanItem] { FileOps.planRename(urls, rule: rule) }

    var body: some View {
        let p = plan
        VStack(alignment: .leading, spacing: 10) {
            Text("Batch Rename \(urls.count) Items").font(.headline)
            Form {
                HStack { TextField("Find", text: $rule.find); TextField("Replace with", text: $rule.replace); Toggle("Match case", isOn: $rule.caseSensitive) }
                HStack { TextField("Add prefix", text: $rule.prefix); TextField("Add suffix (before extension)", text: $rule.suffix) }
                HStack {
                    Toggle("Append number", isOn: $rule.numbering)
                    Stepper("Start at \(rule.startNumber)", value: $rule.startNumber, in: 0...99999).disabled(!rule.numbering)
                    Stepper("\(rule.digits) digits", value: $rule.digits, in: 1...6).disabled(!rule.numbering)
                }
            }
            Table(p) {
                TableColumn("Current") { Text($0.source.lastPathComponent).foregroundStyle(.secondary) }
                TableColumn("New") { Text($0.newName).foregroundStyle($0.changes ? .primary : .secondary) }
                TableColumn("") { i in if let pr = i.problem { Label(pr, systemImage: "xmark.octagon.fill").foregroundStyle(.red) } }
            }
            .frame(minHeight: 220)
            let problems = p.filter { $0.problem != nil }.count
            HStack {
                Text(problems > 0 ? "\(problems) problem\(problems == 1 ? "" : "s") — fix them to continue. Nothing is overwritten." : "\(p.filter(\.changes).count) items will be renamed.")
                    .font(.callout).foregroundStyle(problems > 0 ? .red : .secondary)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Rename") { let rep = FileOps.applyRename(p); dismiss(); done(rep) }
                    .keyboardShortcut(.defaultAction).disabled(problems > 0 || !p.contains(where: \.changes))
            }
        }
        .padding().frame(width: 640, height: 480)
    }
}

extension FileOps.RenamePlanItem: Identifiable { public var id: String { source.path } }

// MARK: - Settings

struct SettingsView: View {
    @EnvironmentObject var services: AppServices
    @State private var selection: String?

    var body: some View {
        TabView {
            Form {
                Section {
                    List(services.roots, id: \.self, selection: $selection) { r in
                        Label((r as NSString).abbreviatingWithTildeInPath, systemImage: services.status.offlineRoots.contains(r) ? "externaldrive.badge.xmark" : "folder")
                    }
                    .frame(height: 150)
                    HStack {
                        Button("Add…") { services.chooseRoot() }
                        Button("Remove") { if let s = selection { services.removeRoot(s) } }.disabled(selection == nil)
                        Spacer()
                        Button("Rescan All") { services.service.rescanAll() }
                    }
                } header: { Text("Indexed Locations") } footer: {
                    Text("Fathom indexes only these folders, on this Mac. Symlinks are not followed and other volumes are not crossed into; add a volume explicitly to index it. Network shares can be added but are refreshed only by events macOS reports for them; use Rescan All for an authoritative refresh.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Results") {
                    Toggle("Show hidden files", isOn: $services.showHidden)
                    Toggle("Index inside packages (.app, libraries) — takes effect after Rescan", isOn: $services.descendIntoPackages)
                }
                Section("Quick Search Window") {
                    Picker("Global shortcut", selection: $services.hotKey) {
                        ForEach(HotKeyChoice.allCases) { Text($0.label).tag($0) }
                    }
                    if !HotKeyCenter.shared.lastRegistrationOK { Text("That shortcut is in use by another app.").foregroundStyle(.orange) }
                }
                Section("Privacy") {
                    Text("Filenames, paths, the index and search history are stored only on this Mac (~/Library/Application Support/Fathom and app preferences). Fathom makes no network connections.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Clear Search History") { services.clearHistory() }
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("General", systemImage: "gearshape") }
        }
        .frame(width: 560, height: 560)
    }
}

// MARK: - Quick search panel

@MainActor
final class QuickPanelController {
    static let shared = QuickPanelController()
    private var panel: NSPanel?
    private let model = PaneModel()

    func toggle() {
        if let p = panel, p.isVisible { p.orderOut(nil); return }
        if panel == nil {
            let p = KeyablePanel(contentRect: NSRect(x: 0, y: 0, width: 720, height: 420),
                                 styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel], backing: .buffered, defer: false)
            p.titleVisibility = .hidden; p.titlebarAppearsTransparent = true
            p.isFloatingPanel = true; p.level = .floating; p.hidesOnDeactivate = false
            p.isMovableByWindowBackground = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.contentView = NSHostingView(rootView: PaneView(model: model, isActive: true, compact: true).environmentObject(AppServices.shared))
            p.center()
            panel = p
        }
        NSApp.activate(ignoringOtherApps: true)
        panel?.makeKeyAndOrderFront(nil)
        model.showSearch()
    }
}

final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { orderOut(nil) }
}
