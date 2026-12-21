import SwiftUI
import FathomCore

/// Which guide the Help window shows.
@MainActor
final class HelpState: ObservableObject {
    static let shared = HelpState()
    @Published var guide: HelpGuide.ID? = HelpGuide.all[0].id
    @Published var query = ""
    /// Jumps to a guide, clearing any search that would hide it from the list.
    func show(_ id: HelpGuide.ID) { query = ""; guide = id }
}

extension Scene {
    /// Doesn't reopen this window at the next launch (macOS 14 has no way to ask for that).
    func notReopenedAtLaunch() -> some Scene {
        if #available(macOS 15, *) { return restorationBehavior(.disabled) } else { return self }
    }
}

/// Help menu: the window, then every guide by name.
struct HelpCommands: Commands {
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button("Fathom Help") { openWindow(id: "help") }.keyboardShortcut("?", modifiers: .command)
            Divider()
            ForEach(HelpGuide.all) { g in
                Button(g.title) { HelpState.shared.show(g.id); openWindow(id: "help") }
            }
        }
    }
}

struct HelpView: View {
    @ObservedObject private var state = HelpState.shared

    var body: some View {
        let found = HelpGuide.all.filter { $0.matches(state.query) }
        NavigationSplitView {
            List(found, selection: $state.guide) { Label($0.title, systemImage: $0.symbol) }
                .overlay { if found.isEmpty { ContentUnavailableView.search(text: state.query) } }
                .searchable(text: $state.query, placement: .sidebar, prompt: "Search help")
                .navigationSplitViewColumnWidth(250)   // fits the longest guide name; must come last
        } detail: {
            if let g = HelpGuide.all.first(where: { $0.id == state.guide }) { GuideView(guide: g).id(g.id) }
            else { ContentUnavailableView("Choose a Guide", systemImage: "book") }
        }
        // Searching shows the first match when the open guide isn't one.
        .onChange(of: state.query) { _, _ in
            if let first = found.first, !found.contains(where: { $0.id == state.guide }) { state.guide = first.id }
        }
        .frame(minWidth: 640, minHeight: 400)
        .background(NoTabs())
    }
}

/// Keeps the Help window out of the browser's tabs.
private struct NoTabs: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { v.window?.tabbingMode = .disallowed }
        return v
    }
    func updateNSView(_ v: NSView, context: Context) {}
}

struct GuideView: View {
    let guide: HelpGuide
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                Text(guide.title).font(.title.bold()).accessibilityAddTraits(.isHeader)
                ForEach(Array(guide.lines.enumerated()), id: \.offset) { line($0.element) }
            }
            .textSelection(.enabled)
            .frame(maxWidth: 620, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle(guide.title)
    }

    @ViewBuilder func line(_ s: String) -> some View {
        if let (example, meaning) = HelpGuide.row(s) {
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                Text(verbatim: example)
                    // Key symbols are cramped in the monospaced font.
                    .font(guide.id == "syntax" ? .system(.callout, design: .monospaced) : .body)
                    .frame(width: 200, alignment: .leading)
                Text(verbatim: meaning).foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        } else if s.hasPrefix("## ") {
            Text(s.dropFirst(3)).font(.headline).padding(.top, 10).accessibilityAddTraits(.isHeader)
        } else if s.hasPrefix("> ") {
            Label { md(s.dropFirst(2)) } icon: { Image(systemName: "lightbulb.fill").foregroundStyle(.yellow) }
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.5)))
        } else if s.hasPrefix("- ") {
            item("•", s.dropFirst(2))
        } else if let dot = s.firstIndex(of: "."), Int(s[..<dot]) != nil {
            item(String(s[...dot]), s[s.index(dot, offsetBy: 2)...])
        } else { md(s[...]) }
    }

    func item(_ mark: String, _ text: Substring) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(mark).foregroundStyle(.secondary).frame(width: 18, alignment: .trailing)
            md(text)
        }
        .accessibilityElement(children: .combine)
    }

    func md(_ s: Substring) -> Text { Text(LocalizedStringKey(String(s))) }
}
