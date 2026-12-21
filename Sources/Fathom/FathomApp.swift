import AppKit
import SwiftUI
import FathomCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ n: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = true
        // `swift run` launches a bare executable; make it a regular foreground app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        HotKeyCenter.shared.onPress = { MainActor.assumeIsolated { QuickPanelController.shared.toggle() } }
        MainActor.assumeIsolated { HotKeyCenter.shared.register(AppServices.shared.hotKey) }
    }
    func applicationWillTerminate(_ n: Notification) {
        MainActor.assumeIsolated { AppServices.shared.shutdown() }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Dock icon click: restore a minimised window, bring one forward, or open a new one.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        MainActor.assumeIsolated { WindowOpener.shared.showMainWindow() }
        return false
    }

    /// Returning to the app (⌘Tab, clicking it in the app switcher) with every window
    /// closed or minimised would otherwise show nothing.
    func applicationDidBecomeActive(_ n: Notification) {
        MainActor.assumeIsolated {
            let o = WindowOpener.shared
            if !o.browserWindows.contains(where: { $0.isVisible && !$0.isMiniaturized }) { o.showMainWindow() }
        }
    }
}

/// Opens and finds browser windows from AppKit code. `open` is captured from the
/// SwiftUI environment of the first window/commands that appear.
@MainActor
final class WindowOpener {
    static let shared = WindowOpener()
    var open: ((String?) -> Void)?

    var browserWindows: [NSWindow] {
        NSApp.windows.filter { $0.tabbingIdentifier == "FathomBrowser" || $0.identifier?.rawValue.hasPrefix("browser") == true }
    }

    func showMainWindow() {
        let wins = browserWindows
        if let w = wins.first(where: { $0.isVisible && !$0.isMiniaturized }) {
            w.makeKeyAndOrderFront(nil)
        } else if let w = wins.first(where: \.isMiniaturized) {
            w.deminiaturize(nil)
            w.makeKeyAndOrderFront(nil)
        } else {
            open?(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Opens a folder in a new tab of the key browser window.
    func openTab(_ path: String) { open?(path) }

    func selectTab(_ n: Int) {
        guard let w = NSApp.keyWindow, let tabs = w.tabbedWindows ?? [w] as [NSWindow]?, n < tabs.count else { return }
        tabs[n].makeKeyAndOrderFront(nil)
    }
}

/// Window value for a browser tab. The id keeps every tab distinct: SwiftUI brings an
/// existing window forward instead of opening a new one when the value matches.
struct TabValue: Codable, Hashable {
    var id = UUID()
    var path: String?
}

struct PaneKey: FocusedValueKey { typealias Value = PaneModel }
extension FocusedValues {
    var pane: PaneModel? { get { self[PaneKey.self] } set { self[PaneKey.self] = newValue } }
}

@main
struct FathomApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    // Don't observe AppServices here: every index change would rebuild the menu bar and
    // blank whichever menu is open. The views observe it themselves.
    var body: some Scene {
        // Each tab is a window holding the folder it shows, so tabs restore to
        // their folders on relaunch.
        WindowGroup("Fathom", id: "browser", for: TabValue.self) { $tab in
            BrowserWindow(tab: $tab).environmentObject(AppServices.shared)
                .defaultAppStorage(AppEnv.defaults)
        }
        .defaultSize(width: 1280, height: 780)
        .commands { FathomCommands(); HelpCommands() }

        Window("Fathom Help", id: "help") { HelpView() }
            .defaultSize(width: 860, height: 620)
            .notReopenedAtLaunch()

        Settings { SettingsView().environmentObject(AppServices.shared) }
    }
}

struct FathomCommands: Commands {
    @FocusedValue(\.pane) var pane
    @Environment(\.openWindow) var openWindow
    /// Read from defaults so only a theme change, not every index change, rebuilds the menus.
    @AppStorage("appearance", store: AppEnv.defaults) private var appearance = AppearanceChoice.system

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("New Tab") { openWindow(id: "browser") }.keyboardShortcut("t", modifiers: .command)
            Button("New Tab at Current Folder") {
                openWindow(id: "browser", value: TabValue(path: pane?.currentFolder?.path))
            }.keyboardShortcut("t", modifiers: [.command, .shift])
            Button("New Folder") { pane?.newFolder(undo: NSApp.keyWindow?.undoManager) }
                .keyboardShortcut("n", modifiers: [.command, .shift]).disabled(pane?.currentFolder == nil)
            Divider()
            Button("Quick Search Window") { QuickPanelController.shared.toggle() }
        }
        CommandGroup(after: .textEditing) {
            Button("Find") { pane?.showSearch() }.keyboardShortcut("f", modifiers: .command)
        }
        CommandGroup(before: .toolbar) {
            Picker("Appearance", selection: Binding(get: { appearance }, set: { AppServices.shared.appearance = $0 })) {
                ForEach(AppearanceChoice.allCases) { Text($0.label).tag($0) }
            }
            Divider()
        }
        CommandMenu("Go") {
            Button("Enclosing Folder") { pane?.goUp() }.keyboardShortcut(.upArrow, modifiers: .command).disabled(pane?.currentFolder == nil)
            Divider()
            Button("Home") { pane?.browse(AppEnv.home) }.keyboardShortcut("h", modifiers: [.command, .shift])
            Button("Desktop") { pane?.browse(AppEnv.home.appendingPathComponent("Desktop")) }.keyboardShortcut("d", modifiers: [.command, .option])
            Button("Downloads") { pane?.browse(AppEnv.home.appendingPathComponent("Downloads")) }.keyboardShortcut("l", modifiers: [.command, .option])
            Button("Applications") { pane?.browse(URL(fileURLWithPath: "/Applications")) }.keyboardShortcut("a", modifiers: [.command, .shift])
        }
        CommandGroup(before: .windowList) {
            Button("Show Fathom Window") { WindowOpener.shared.showMainWindow() }.keyboardShortcut("0", modifiers: .command)
            Divider()
            ForEach(1..<10) { n in
                Button("Show Tab \(n)") { WindowOpener.shared.selectTab(n - 1) }
                    .keyboardShortcut(KeyEquivalent(Character("\(n)")), modifiers: .command)
            }
            Divider()
        }
        CommandMenu("Index") {
            Button("Rescan All Locations") { AppServices.shared.service.rescanAll() }
            Button("Add Location…") { AppServices.shared.chooseRoot() }
        }
    }
}
