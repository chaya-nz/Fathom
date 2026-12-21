import AppKit
import SwiftUI
import FathomCore
import Quartz

/// Colours for the Explorer-style look, with light and dark variants.
enum Theme {
    static func dyn(_ light: NSColor, _ dark: NSColor) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light }
    }
    static func hex(_ v: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat(v >> 16 & 0xFF) / 255, green: CGFloat(v >> 8 & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
    static let content = dyn(hex(0xFFFFFF), hex(0x191919))
    static let chrome = dyn(hex(0xF3F3F3), hex(0x202020))
    static let navPane = dyn(hex(0xFAFAFA), hex(0x1C1C1C))
    static let border = dyn(hex(0xE0E0E0), hex(0x333333))
    static let field = dyn(hex(0xFFFFFF), hex(0x2B2B2B))
    static let selection = dyn(hex(0xCCE8FF), hex(0x3B4F63))
    static let selectionInactive = dyn(hex(0xD9D9D9), hex(0x383838))
    static let hover = dyn(hex(0xE5F3FF), hex(0x2A2F35))
    static let folder = hex(0xF4C142)
    static let accent = hex(0x0067C0)
}

// MARK: - Window

struct BrowserWindow: View {
    /// This tab's identity and folder; persisted by SwiftUI for window restoration.
    @Binding var tab: TabValue?
    @Environment(\.openWindow) private var openWindow
    @StateObject private var left = PaneModel()
    // Starts hidden: it only does work once dual pane is turned on.
    @StateObject private var right = PaneModel(shown: false)
    @State private var dual = false
    @State private var activeRight = false
    @State private var showNav = true
    @AppStorage("showPreview") private var showPreview = false
    @EnvironmentObject var services: AppServices

    var active: PaneModel { dual && activeRight ? right : left }

    var body: some View {
        VStack(spacing: 0) {
            CommandBar(model: active, dual: $dual, showNav: $showNav, showPreview: $showPreview)
            Rectangle().fill(Color(Theme.border)).frame(height: 1)
            HStack(spacing: 0) {
                if showNav {
                    NavPane(model: active)
                        .frame(width: 210)
                        .layoutPriority(2)
                    Rectangle().fill(Color(Theme.border)).frame(width: 1)
                }
                if dual {
                    HSplitView {
                        PaneView(model: left, isActive: !activeRight)
                            .simultaneousGesture(TapGesture().onEnded { activeRight = false })
                        PaneView(model: right, isActive: activeRight)
                            .simultaneousGesture(TapGesture().onEnded { activeRight = true })
                    }
                } else {
                    PaneView(model: left, isActive: true)
                        .frame(minWidth: 440)
                }
                if showPreview {
                    Rectangle().fill(Color(Theme.border)).frame(width: 1)
                    PreviewPane(model: active)
                        .frame(width: 280)
                        .layoutPriority(1)
                }
            }
        }
        .background(Color(Theme.content))
        .navigationTitle(title)
        .background(WindowTabbing())
        .frame(minWidth: dual ? (showPreview ? 1340 : 1060) : (showPreview ? 920 : 720), minHeight: 460)
        .onAppear {
            WindowOpener.shared.open = { p in openWindow(id: "browser", value: TabValue(path: p)) }
            if left.mode == .search && left.query.isEmpty {
                var isDir: ObjCBool = false
                if let p = tab?.path, FileManager.default.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue {
                    left.browse(URL(fileURLWithPath: p))
                } else {
                    left.browse(AppEnv.home)
                }
            }
        }
        .onChange(of: left.currentFolder) { _, u in
            if let u { var t = tab ?? TabValue(); t.path = u.path; tab = t }
        }
        .onChange(of: dual) { _, on in
            right.isShown = on
            guard on else { return }
            // First time: start in the folder already open, not in a list of everything.
            if right.mode == .search && right.query.isEmpty { right.browse(left.currentFolder ?? AppEnv.home) }
            else { right.refresh() }
        }
    }

    var title: String {
        switch active.mode {
        case .search: return active.query.isEmpty ? "Search" : "\(active.query) - Search Results"
        case .browse(let u): return FileManager.default.displayName(atPath: u.path)
        }
    }
}

// MARK: - Command bar

struct CommandBar: View {
    @ObservedObject var model: PaneModel
    @Binding var dual: Bool
    @Binding var showNav: Bool
    @Binding var showPreview: Bool
    @EnvironmentObject var services: AppServices
    @Environment(\.undoManager) private var undo
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let sel = model.selection.filter(\.exists)
        HStack(spacing: 2) {
            Menu {
                Button { model.newFolder(undo: undo) } label: { Label("Folder", systemImage: "folder.badge.plus") }
                Divider()
                ForEach(NewFileKind.allCases) { k in
                    Button { model.newFile(k) } label: { Label(k.label, systemImage: k.symbol) }
                }
            } label: {
                Label("New", systemImage: "plus.circle.fill")
            }
            .menuStyle(.borderlessButton).fixedSize().padding(.horizontal, 8)
            .disabled(model.currentFolder == nil)
            .help(model.currentFolder == nil ? "Open a folder to create items" : "Create a new folder or file")
            divider
            cmd("scissors", "Cut", disabled: sel.isEmpty) { model.cutFiles(sel) }
            cmd("doc.on.doc", "Copy", disabled: sel.isEmpty) { model.copyFiles(sel) }
            cmd("doc.on.clipboard", "Paste", disabled: model.currentFolder == nil) { model.paste(undo: undo) }
            cmd("pencil.line", "Rename", disabled: sel.isEmpty) {
                if sel.count == 1 { model.renameTarget = sel[0] } else { model.batchRenameTargets = sel.map(\.url) }
            }
            cmd("square.and.arrow.up", "Share", disabled: sel.isEmpty) { share(sel) }
            cmd("trash", "Delete", disabled: sel.isEmpty) { model.trash(sel, undo: undo) }
            divider
            Menu {
                Picker("Sort by", selection: Binding(get: { model.sortColumn }, set: { model.setSort($0, ascending: model.ascending) })) {
                    Text("Name").tag(SortColumn.name)
                    Text("Date modified").tag(SortColumn.modified)
                    Text("Type").tag(SortColumn.kind)
                    Text("Size").tag(SortColumn.size)
                    if model.mode == .search { Text("Folder").tag(SortColumn.path) }
                }.pickerStyle(.inline)
                Divider()
                Picker("Order", selection: Binding(get: { model.ascending }, set: { model.setSort(model.sortColumn, ascending: $0) })) {
                    Text("Ascending").tag(true)
                    Text("Descending").tag(false)
                }.pickerStyle(.inline)
            } label: { Label("Sort", systemImage: "arrow.up.arrow.down") }
                .menuStyle(.borderlessButton).fixedSize().padding(.horizontal, 6)
            Menu {
                Picker("Layout", selection: $model.viewMode) {
                    ForEach(ViewMode.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                }.pickerStyle(.inline)
                Divider()
                Toggle("Navigation pane", isOn: $showNav)
                Toggle("Preview pane", isOn: $showPreview)
                Toggle("Dual pane", isOn: $dual)
                Divider()
                Toggle("Hidden items", isOn: $services.showHidden)
                Divider()
                Picker("Appearance", selection: $services.appearance) {
                    ForEach(AppearanceChoice.allCases) { Text($0.label).tag($0) }
                }
            } label: { Label("View", systemImage: model.viewMode.symbol) }
                .menuStyle(.borderlessButton).fixedSize().padding(.horizontal, 6)
            Spacer()
            let dark = scheme == .dark
            cmd(dark ? "sun.max" : "moon", dark ? "Switch to light mode" : "Switch to dark mode", disabled: false) {
                services.appearance = dark ? .light : .dark
            }
            cmd(services.showHidden ? "eye" : "eye.slash", services.showHidden ? "Stop showing hidden items" : "Show hidden items", disabled: false) {
                services.showHidden.toggle()
            }
            cmd(dual ? "rectangle.split.2x1.fill" : "rectangle.split.2x1", dual ? "Close second pane" : "Show two panes", disabled: false) { dual.toggle() }
            CommandButton(symbol: showPreview ? "sidebar.right" : "sidebar.squares.right", title: "Preview pane (⌥⌘P)") { showPreview.toggle() }
                .keyboardShortcut("p", modifiers: [.command, .option])
            Menu {
                Button("Select all") { NSApp.sendAction(#selector(NSTableView.selectAll(_:)), to: nil, from: nil) }
                Button("Show in Finder") { model.reveal(sel.isEmpty ? (model.currentFolder.map { [RowInfo(path: $0.path, name: $0.lastPathComponent, parentPath: $0.deletingLastPathComponent().path, isDir: true, isPackage: false, size: 0, mtime: 0, exists: true)] } ?? []) : sel) }
                Button("Copy path") { model.copyPaths(sel) }.disabled(sel.isEmpty)
                Divider()
                Button("Rescan index") { services.service.rescanAll() }
                SettingsLink { Text("Options…") }
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().padding(.horizontal, 10)
                .accessibilityLabel("More options")
        }
        .labelStyle(.titleAndIcon)
        .font(.system(size: 12))
        .padding(.horizontal, 8).frame(height: 40)
        .background(Color(Theme.chrome))
    }

    var divider: some View { Rectangle().fill(Color(Theme.border)).frame(width: 1, height: 22).padding(.horizontal, 4) }

    func cmd(_ symbol: String, _ title: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        CommandButton(symbol: symbol, title: title, action: action).disabled(disabled)
    }

    func share(_ rows: [RowInfo]) {
        guard let v = NSApp.keyWindow?.contentView else { return }
        let picker = NSSharingServicePicker(items: rows.map(\.url))
        picker.show(relativeTo: NSRect(x: 300, y: v.bounds.height - 40, width: 1, height: 1), of: v, preferredEdge: .minY)
    }
}

/// Icon-only command with a hover background and tooltip, like Explorer's command bar.
struct CommandButton: View {
    let symbol: String
    let title: String
    let action: () -> Void
    @State private var hover = false
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14))
                .frame(width: 32, height: 28)
                .foregroundStyle(enabled ? Color.primary : Color.secondary.opacity(0.5))
                .background(RoundedRectangle(cornerRadius: 4).fill(hover && enabled ? Color(Theme.hover) : .clear))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(title)
        .accessibilityLabel(title)
    }
}

// MARK: - Address row

struct AddressRow: View {
    @ObservedObject var model: PaneModel
    @EnvironmentObject var services: AppServices
    @FocusState var searchFocused: Bool
    @State private var editingPath = false
    @State private var pathText = ""
    @FocusState private var pathFocused: Bool
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        HStack(spacing: 4) {
            CommandButton(symbol: "arrow.left", title: "Back (⌘[)") { model.goBack() }.disabled(!model.canGoBack)
                .keyboardShortcut("[", modifiers: .command)
            CommandButton(symbol: "arrow.right", title: "Forward (⌘])") { model.goForward() }.disabled(!model.canGoForward)
                .keyboardShortcut("]", modifiers: .command)
            CommandButton(symbol: "arrow.up", title: "Up to parent folder (⌘↑)") { model.goUp() }.disabled(model.currentFolder == nil || model.currentFolder?.path == "/")
            CommandButton(symbol: "arrow.clockwise", title: "Refresh") { model.refresh() }

            // Address bar
            HStack(spacing: 0) {
                if editingPath {
                    TextField("Address", text: $pathText)
                        .textFieldStyle(.plain).focused($pathFocused)
                        .onSubmit(goToTypedPath)
                        .onExitCommand { editingPath = false }
                        .padding(.horizontal, 8)
                } else {
                    Image(systemName: model.mode == .search ? "magnifyingglass" : "folder.fill")
                        .foregroundStyle(model.mode == .search ? Color.secondary : Color(Theme.folder))
                        .padding(.leading, 8).padding(.trailing, 2)
                    crumbs
                    Spacer(minLength: 20)
                        .contentShape(Rectangle())
                        .onTapGesture { beginEdit() }
                }
            }
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color(Theme.field)))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(editingPath ? Theme.accent : Theme.border), lineWidth: 1))
            .contextMenu { if let u = model.currentFolder ?? model.scope { FolderMenu(url: u) } }
            .frame(minWidth: 110)
            .layoutPriority(1)

            // Search box
            HStack(spacing: 4) {
                TextField(searchPlaceholder, text: Binding(get: { model.mode == .search ? model.query : "" }, set: { newValue in
                    if model.mode != .search {
                        // Only typing starts a search; an empty write (focus/clear) keeps browsing.
                        if !newValue.isEmpty { model.showSearch(newValue, scope: model.currentFolder) }
                    } else { model.query = newValue }
                }))
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onSubmit { services.recordHistory(model.query); model.focusTableToken += 1 }
                .onKeyPress(.downArrow) { model.focusTableToken += 1; return .handled }
                .onKeyPress(.escape) {
                    if model.query.isEmpty { return .ignored }
                    model.query = ""; return .handled
                }
                .accessibilityLabel("Search")
                if model.mode == .search && !model.query.isEmpty {
                    Button { model.query = "" } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Clear search")
                }
                Menu {
                    if services.history.isEmpty { Text("No recent searches") }
                    ForEach(services.history.prefix(15), id: \.self) { h in Button(h) { model.showSearch(h, scope: model.scope) } }
                    Divider()
                    Button("Search syntax…") { HelpState.shared.show("syntax"); openWindow(id: "help") }
                    Button("Clear history") { services.clearHistory() }.disabled(services.history.isEmpty)
                } label: { Image(systemName: "magnifyingglass") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("Recent searches and syntax")
            }
            .padding(.horizontal, 8)
            .frame(minWidth: 140, idealWidth: 260, maxWidth: 280)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 4).fill(Color(Theme.field)))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(searchFocused ? Theme.accent : Theme.border), lineWidth: 1))
        }
        .font(.system(size: 12))
        .padding(.horizontal, 6).frame(height: 40)
        .background(Color(Theme.chrome))
    }

    var searchPlaceholder: String {
        if let s = model.scope ?? model.currentFolder { return "Search \(FileManager.default.displayName(atPath: s.path))" }
        return "Search all indexed locations"
    }

    @ViewBuilder var crumbs: some View {
        switch model.mode {
        case .browse(let u):
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 0) {
                    ForEach(Array(components(u).enumerated()), id: \.offset) { i, c in
                        if i > 0 { Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(.secondary).padding(.horizontal, 3) }
                        CrumbButton(title: FileManager.default.displayName(atPath: c.path), url: c) { model.browse(c) }
                    }
                }
            }
            .accessibilityElement(children: .contain).accessibilityLabel("Address")
        case .search:
            HStack(spacing: 4) {
                if let s = model.scope {
                    CrumbButton(title: FileManager.default.displayName(atPath: s.path), url: s) { model.browse(s) }
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(.secondary)
                }
                Text(model.query.isEmpty ? "All indexed items" : "Search Results").padding(.horizontal, 4)
            }
        }
    }

    func components(_ url: URL) -> [URL] {
        var out: [URL] = []; var u = url.standardizedFileURL
        while true { out.insert(u, at: 0); if u.path == "/" { break }; u = u.deletingLastPathComponent() }
        return out
    }

    func beginEdit() {
        pathText = model.currentFolder?.path ?? model.scope?.path ?? AppEnv.home.path
        editingPath = true
        DispatchQueue.main.async { pathFocused = true }
    }

    func goToTypedPath() {
        editingPath = false
        let p = (pathText.trimmingCharacters(in: .whitespaces) as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: p, isDirectory: &isDir) {
            if isDir.boolValue { model.browse(URL(fileURLWithPath: p)) } else { NSWorkspace.shared.open(URL(fileURLWithPath: p)) }
        } else {
            let a = NSAlert(); a.messageText = "Fathom can't find “\(pathText)”."; a.informativeText = "Check the spelling and try again."; a.runModal()
        }
    }
}

struct CrumbButton: View {
    let title: String
    var url: URL? = nil
    let action: () -> Void
    @State private var hover = false
    @EnvironmentObject var services: AppServices
    var body: some View {
        Button(action: action) {
            Text(title).lineLimit(1).padding(.horizontal, 5).padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 3).fill(hover ? Color(Theme.hover) : .clear))
        }
        .buttonStyle(.plain).onHover { hover = $0 }
        .contextMenu { if let url { FolderMenu(url: url) } }
    }
}

/// Shared right-click menu for folder locations (breadcrumbs, address bar, navigation pane).
struct FolderMenu: View {
    let url: URL
    @EnvironmentObject var services: AppServices
    var body: some View {
        Button("Open in New Tab") { WindowOpener.shared.openTab(url.path) }
        Divider()
        Button("Copy Path") { copy(url.path) }
        Button("Copy Path as ~/…") { copy((url.path as NSString).abbreviatingWithTildeInPath) }
        Divider()
        if services.isPinned(url) { Button("Unpin from Quick access") { services.unpin(url.standardizedFileURL.path) } }
        else { Button("Pin to Quick access") { services.pin(url) } }
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        Button("Open in Terminal") {
            if let t = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
                NSWorkspace.shared.open([url], withApplicationAt: t, configuration: NSWorkspace.OpenConfiguration())
            }
        }
    }
    func copy(_ s: String) { let pb = NSPasteboard.general; pb.clearContents(); pb.setString(s, forType: .string) }
}

// MARK: - Navigation pane

struct NavPane: View {
    @ObservedObject var model: PaneModel
    @EnvironmentObject var services: AppServices
    @State private var volumes: [URL] = []
    @State private var volumeInfo: [URL: VolumeInfo] = [:]
    @State private var ejectable: Set<URL> = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                NavRow(title: "Search everything", symbol: "magnifyingglass", tint: .secondary, depth: 0,
                       selected: model.mode == .search && model.scope == nil) { model.showSearch(nil, scope: nil) }
                NavFolder(url: AppEnv.home, title: "Home", symbol: "house.fill", tint: Color(Theme.accent), depth: 0, model: model)
                Spacer().frame(height: 8)
                NavHeader(title: "Quick access")
                ForEach(services.pins, id: \.self) { p in
                    let (sym, tint) = pinStyle(p)
                    NavFolder(url: URL(fileURLWithPath: p), title: FileManager.default.displayName(atPath: p), symbol: sym, tint: tint, depth: 0, model: model, pinned: true)
                }
                if services.pins.isEmpty {
                    Text("Right-click a folder › Pin to Quick access").font(.caption).foregroundStyle(.tertiary).padding(.leading, 18)
                }
                Spacer().frame(height: 8)
                NavHeader(title: "This Mac")
                ForEach(volumes, id: \.self) { v in
                    NavFolder(url: v, title: volumeTitle(v), symbol: v.path == "/" ? "internaldrive.fill" : "externaldrive.fill", tint: .secondary, depth: 0, model: model, volume: volumeInfo[v], ejectable: ejectable.contains(v))
                }
                if let e = services.ejection { EjectNote(ejection: e) }
                if !services.saved.isEmpty {
                    Spacer().frame(height: 8)
                    NavHeader(title: "Saved searches")
                    ForEach(services.saved) { s in
                        NavRow(title: s.name, symbol: "star.fill", tint: .yellow, depth: 0, selected: model.mode == .search && model.query == s.query) {
                            model.showSearch(s.query, scope: nil)
                        }
                        .contextMenu { Button("Delete") { services.deleteSaved(s) } }
                        .help(s.query)
                    }
                }
            }
            .padding(.vertical, 6)
        }
        .background(Color(Theme.navPane))
        .font(.system(size: 12))
        .onAppear(perform: loadVolumes)
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in loadVolumes() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in loadVolumes() }
        .accessibilityLabel("Navigation pane")
    }

    func pinStyle(_ p: String) -> (String, Color) {
        let h = AppEnv.home.path
        switch p {
        case h + "/Desktop": return ("menubar.dock.rectangle", Color(Theme.accent))
        case h + "/Downloads": return ("arrow.down.circle.fill", .green)
        case h + "/Documents": return ("doc.fill", Color(Theme.accent))
        case h + "/Pictures": return ("photo.fill", .teal)
        case h + "/Music": return ("music.note", .orange)
        case h + "/Movies": return ("film.fill", .purple)
        case "/Applications": return ("square.grid.2x2.fill", Color(Theme.accent))
        default: return ("folder.fill", Color(Theme.folder))
        }
    }

    var quickAccess: [(String, URL, String, Color)] {
        let h = AppEnv.home
        let items: [(String, String, Color)] = [
            ("Desktop", "menubar.dock.rectangle", Color(Theme.accent)),
            ("Downloads", "arrow.down.circle.fill", .green),
            ("Documents", "doc.fill", Color(Theme.accent)),
            ("Pictures", "photo.fill", .teal),
            ("Music", "music.note", .orange),
            ("Movies", "film.fill", .purple),
        ]
        var out = items.map { ($0.0, h.appendingPathComponent($0.0), $0.1, $0.2) }
        out.append(("Applications", URL(fileURLWithPath: "/Applications"), "square.grid.2x2.fill", Color(Theme.accent)))
        return out.filter { FileManager.default.fileExists(atPath: $0.1.path) }
    }

    func volumeTitle(_ v: URL) -> String {
        let name = FileManager.default.displayName(atPath: v.path)
        return v.path == "/" ? "\(name) (/)" : name
    }

    func loadVolumes() {
        volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        var info: [URL: VolumeInfo] = [:]
        for v in volumes { info[v] = VolumeInfo.of(v) }
        volumeInfo = info
        ejectable = Set(volumes.filter(VolumeEjector.canEject))
    }
}

/// Tells the user when it is safe to unplug: only after macOS has let go of the drive.
struct EjectNote: View {
    let ejection: AppServices.Ejection
    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            if ejection.done { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
            else { ProgressView().controlSize(.mini) }
            Text(text).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.leading, 18).padding(.trailing, 8).padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
    var text: String {
        if ejection.network { return ejection.done ? "“\(ejection.name)” disconnected." : "Disconnecting “\(ejection.name)”…" }
        return ejection.done ? "“\(ejection.name)” ejected. Safe to unplug." : "Ejecting “\(ejection.name)”… Keep it plugged in."
    }
}

struct NavHeader: View {
    let title: String
    var body: some View {
        Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
            .padding(.leading, 14).padding(.vertical, 4)
    }
}

struct NavRow: View {
    let title: String
    let symbol: String
    let tint: Color
    let depth: Int
    var selected = false
    var expander: Binding<Bool>? = nil
    var volume: VolumeInfo? = nil
    var eject: (() -> Void)? = nil
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        // Eject sits beside the row, not in it, so pressing the row can never eject.
        HStack(spacing: 0) {
            row
            if let eject {
                Button(action: eject) {
                    Image(systemName: "eject.fill").font(.system(size: 10)).foregroundStyle(.secondary)
                        .frame(width: 24, height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain).help("Eject “\(title)”").accessibilityLabel("Eject \(title)")
                .padding(.trailing, 6)
            }
        }
        .background(RoundedRectangle(cornerRadius: 4).fill(selected ? Color(Theme.selection) : hover ? Color(Theme.hover) : .clear).padding(.horizontal, 4))
        .onHover { hover = $0 }
    }

    private var row: some View {
        HStack(alignment: volume == nil ? .center : .top, spacing: 4) {
            Group {
                if let e = expander {
                    Button { e.wrappedValue.toggle() } label: {
                        Image(systemName: e.wrappedValue ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8, weight: .bold)).foregroundStyle(.secondary)
                            .frame(width: 14, height: 20).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel(e.wrappedValue ? "Collapse" : "Expand")
                } else { Color.clear.frame(width: 14) }
            }
            Image(systemName: symbol).foregroundStyle(tint).frame(width: 18)
            if let v = volume {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).lineLimit(1).truncationMode(.middle)
                    UsageBar(fraction: v.fraction)
                    Text(v.freeText).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                }
                .padding(.vertical, 4)
            } else {
                Text(title).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, CGFloat(4 + depth * 14)).padding(.trailing, eject == nil ? 8 : 4)
        .frame(minHeight: 26)
        .contentShape(Rectangle())
        .onTapGesture(perform: action)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityAction(.default, action)   // otherwise a press goes to the row's first inner button
    }
}

/// Lazily expanding folder node of the navigation tree.
struct NavFolder: View {
    let url: URL
    let title: String
    let symbol: String
    let tint: Color
    let depth: Int
    @ObservedObject var model: PaneModel
    var pinned = false
    var volume: VolumeInfo? = nil
    var ejectable = false
    @EnvironmentObject var services: AppServices
    @State private var expanded = false
    @State private var children: [URL]?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NavRow(title: title, symbol: symbol, tint: tint, depth: depth,
                   selected: model.currentFolder?.standardizedFileURL.path == url.standardizedFileURL.path,
                   expander: (children?.isEmpty == true) ? nil : $expanded, volume: volume,
                   eject: ejectable && !services.isEjecting(url) ? { services.eject(url) } : nil) { model.browse(url) }
                .contextMenu {
                    FolderMenu(url: url)
                    if ejectable {
                        Divider()
                        Button("Eject “\(title)”") { services.eject(url) }.disabled(services.isEjecting(url))
                    }
                    if pinned {
                        Divider()
                        Button("Move Up") { services.movePin(url.path, by: -1) }
                        Button("Move Down") { services.movePin(url.path, by: 1) }
                    }
                }
            if expanded, let kids = children {
                ForEach(kids, id: \.self) { c in
                    NavFolder(url: c, title: c.lastPathComponent, symbol: "folder.fill", tint: Color(Theme.folder), depth: depth + 1, model: model)
                }
            }
        }
        .onChange(of: expanded) { _, e in if e { load() } }
        .onAppear { if depth > 0 && children == nil { probe() } }
    }

    func subfolders(limit: Int = .max) -> [URL] {
        let opts: FileManager.DirectoryEnumerationOptions = AppServices.shared.showHidden ? [] : [.skipsHiddenFiles]
        let urls = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isPackageKey], options: opts)) ?? []
        var out: [URL] = []
        for u in urls {
            let v = try? u.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey])
            if v?.isDirectory == true && v?.isPackage != true { out.append(u); if out.count >= limit { break } }
        }
        return out.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// Cheap check so leaf folders show no expander.
    func probe() { if subfolders(limit: 1).isEmpty { children = [] } }
    func load() { children = subfolders() }
}

// MARK: - Pane

struct PaneView: View {
    @ObservedObject var model: PaneModel
    var isActive: Bool
    var compact = false
    @EnvironmentObject var services: AppServices
    @FocusState private var searchFocused: Bool
    @Environment(\.undoManager) private var undo

    var body: some View {
        VStack(spacing: 0) {
            if compact {
                CompactSearchField(model: model, focused: $searchFocused)
            } else {
                AddressRow(model: model, searchFocused: _searchFocused)
                Rectangle().fill(Color(Theme.border)).frame(height: 1)
            }
            if let e = model.queryError {
                Label(e, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .background(Color(Theme.content))
                    .accessibilityLabel("Query error: \(e)")
            }
            ZStack {
                if model.viewMode == .details { ResultsTable(model: model) } else { IconGrid(model: model) }
                emptyState
            }
            .overlay(alignment: .top) {
                if isActive && !compact { Rectangle().fill(Color(Theme.accent)).frame(height: 2).opacity(0.0) }
            }
            Rectangle().fill(Color(Theme.border)).frame(height: 1)
            StatusBar(model: model)
        }
        .onChange(of: model.focusSearchToken) { _, _ in searchFocused = true }
        .focusedSceneValue(\.pane, isActive ? model : nil)
        .sheet(item: $model.renameTarget) { r in RenameSheet(row: r) { model.rename(r, to: $0, undo: undo) } }
        .sheet(isPresented: Binding(get: { !model.batchRenameTargets.isEmpty }, set: { if !$0 { model.batchRenameTargets = [] } })) {
            BatchRenameSheet(urls: model.batchRenameTargets) { rep in model.report(rep, verb: "Renamed"); model.refresh() }
        }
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
                Text("No items match your search.").foregroundStyle(.secondary).padding(.top, 40).frame(maxHeight: .infinity, alignment: .top)
            } else if model.mode != .search {
                Text("This folder is empty.").foregroundStyle(.secondary).padding(.top, 40).frame(maxHeight: .infinity, alignment: .top)
            }
        }
    }
}

/// Large search field for the floating quick-search panel.
struct CompactSearchField: View {
    @ObservedObject var model: PaneModel
    var focused: FocusState<Bool>.Binding
    @EnvironmentObject var services: AppServices
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search all indexed locations", text: $model.query)
                .textFieldStyle(.plain).font(.system(size: 18))
                .focused(focused)
                .onSubmit { services.recordHistory(model.query); model.focusTableToken += 1 }
                .onKeyPress(.downArrow) { model.focusTableToken += 1; return .handled }
        }
        .padding(12)
        .onAppear { focused.wrappedValue = true }
    }
}

struct StatusBar: View {
    @ObservedObject var model: PaneModel
    @EnvironmentObject var services: AppServices
    @State private var showCoverage = false
    private let bytes = ByteCountFormatter()

    var body: some View {
        let s = services.status
        let sel = model.selection
        HStack(spacing: 14) {
            Text(countText).monospacedDigit()
            if sel.isEmpty, model.mode != .search, let st = model.stats {
                Text(bytes.string(fromByteCount: st.bytesHere) + (st.recursive ? " here  ·  \(bytes.string(fromByteCount: st.totalBytes)) with subfolders" : "")).monospacedDigit()
            }
            if !sel.isEmpty {
                Text("\(sel.count) item\(sel.count == 1 ? "" : "s") selected" + selSize(sel)).monospacedDigit()
            }
            if !model.warnings.isEmpty { Text(model.warnings.joined(separator: "; ")).foregroundStyle(.orange) }
            if let op = model.operation {
                ProgressView().controlSize(.mini)
                Text(op.text)
                if let c = op.cancel { Button("Stop") { c.cancel() }.controlSize(.mini) }
            }
            Spacer()
            if s.isBusy { ProgressView().controlSize(.mini); Text(s.phase).lineLimit(1).truncationMode(.middle) }
            else if !s.liveUpdates { Text("Live updates off, retrying").foregroundStyle(.orange) }
            if model.mode != .search, let v = model.stats?.volume {
                HStack(spacing: 5) {
                    Image(systemName: "internaldrive")
                    UsageBar(fraction: v.fraction).frame(width: 50)
                    Text("\(v.name): \(v.freeText)").monospacedDigit()
                }
            }
            Button { showCoverage.toggle() } label: {
                HStack(spacing: 4) {
                    if s.unreadableDirectories > 0 || !s.offlineRoots.isEmpty || !s.liveUpdates { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                    Text("Index: \(s.entries.formatted())").monospacedDigit()
                }
            }
            .buttonStyle(.plain).help("Index coverage")
            .popover(isPresented: $showCoverage) { CoverageView().padding().frame(width: 360) }
        }
        .font(.system(size: 11)).foregroundStyle(.secondary)
        .padding(.horizontal, 12).frame(height: 24)
        .background(Color(Theme.content))
    }

    var countText: String {
        let n = model.rows.count
        var t = "\(n.formatted()) item\(n == 1 ? "" : "s")"
        if model.mode == .search, let ms = model.info.split(separator: "·").last { t += "  ·  \(ms.trimmingCharacters(in: .whitespaces))" }
        return t
    }

    func selSize(_ sel: [RowInfo]) -> String {
        let files = sel.filter { !$0.isDir }
        guard !files.isEmpty else { return "" }
        return "  \(bytes.string(fromByteCount: files.reduce(0) { $0 + $1.size }))"
    }
}

// MARK: - Preview pane

/// Explorer-style preview pane: Quick Look preview of the single selected item.
struct PreviewPane: View {
    @ObservedObject var model: PaneModel
    @EnvironmentObject var services: AppServices
    private let bytes = ByteCountFormatter()

    var body: some View {
        let sel = model.selection.filter(\.exists)
        VStack(spacing: 0) {
            if sel.count == 1, let r = sel.first, !(r.isDir && !r.isPackage), !services.isEjecting(r.url) {
                QuickLookView(url: r.url)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("Preview of \(r.name)")
                Rectangle().fill(Color(Theme.border)).frame(height: 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(r.name).font(.system(size: 12, weight: .semibold)).lineLimit(2).textSelection(.enabled)
                    Text(TypeInfo.shared.kind(ext: r.ext, isDir: r.isDir, isPackage: r.isPackage)).foregroundStyle(.secondary)
                    if !r.isPackage { Text(bytes.string(fromByteCount: r.size)).foregroundStyle(.secondary) }
                    if r.mtime > 0 {
                        Text("Modified " + Date(timeIntervalSince1970: TimeInterval(r.mtime)).formatted(date: .abbreviated, time: .shortened)).foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 11))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
            } else if sel.isEmpty, model.mode != .search, let st = model.stats {
                StatsPanel(stats: st, model: model)
            } else {
                Spacer()
                Image(systemName: sel.isEmpty ? "eye" : sel.count > 1 ? "square.stack" : "folder")
                    .font(.system(size: 28)).foregroundStyle(.tertiary)
                Text(sel.isEmpty ? "Select a file to preview." : sel.count > 1 ? "\(sel.count) items selected" : "No preview for folders")
                    .font(.system(size: 12)).foregroundStyle(.secondary).padding(.top, 6)
                Spacer()
            }
        }
        .background(Color(Theme.content))
    }
}

struct QuickLookView: NSViewRepresentable {
    let url: URL
    func makeNSView(context: Context) -> QLPreviewView {
        let v = QLPreviewView(frame: .zero, style: .compact)!
        v.autostarts = true
        v.shouldCloseWithWindow = false
        return v
    }
    func updateNSView(_ v: QLPreviewView, context: Context) {
        if (v.previewItem as? NSURL) as URL? != url { v.previewItem = url as NSURL }
    }
    static func dismantleNSView(_ v: QLPreviewView, coordinator: ()) { v.close() }
}
