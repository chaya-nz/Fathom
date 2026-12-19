import AppKit
import SwiftUI
import FathomCore

/// Makes new windows open as tabs of the current window.
struct WindowTabbing: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async {
            guard let w = v.window else { return }
            w.tabbingMode = .preferred
            w.tabbingIdentifier = "FathomBrowser"
            // Keep the tab bar visible like Explorer, even with one tab, so "+" is always there.
            if w.tabGroup?.isTabBarVisible == false { w.toggleTabBar(nil) }
            if let size = AppEnv.demoWindowSize { w.setContentSize(size); w.center() }
        }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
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
            if !s.liveUpdates {
                Text("Live updates are off: macOS couldn't start watching for file changes, so new, moved or deleted files may not show yet. Fathom keeps retrying and catches up when it succeeds; Rescan Now refreshes everything.")
                    .font(.callout).foregroundStyle(.orange)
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
                Section("Appearance") {
                    Picker("Theme", selection: $services.appearance) {
                        ForEach(AppearanceChoice.allCases) { Text($0.label).tag($0) }
                    }.pickerStyle(.segmented)
                }
                Section("Results") {
                    Toggle("Show hidden files", isOn: $services.showHidden)
                    Toggle("Index inside packages (.app, libraries) — rescans when changed", isOn: $services.descendIntoPackages)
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
    private let model = PaneModel(shown: false)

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
            // Ignore live updates while the panel is closed (Esc, close button or toggle).
            model.isShownCheck = { [weak p] in p?.isVisible == true }
        }
        model.isShown = true
        NSApp.activate(ignoringOtherApps: true)
        panel?.makeKeyAndOrderFront(nil)
        model.showSearch()
    }
}

final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { orderOut(nil) }
}
