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
}

struct PaneKey: FocusedValueKey { typealias Value = PaneModel }
extension FocusedValues {
    var pane: PaneModel? { get { self[PaneKey.self] } set { self[PaneKey.self] = newValue } }
}

@main
struct FathomApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var services = AppServices.shared

    var body: some Scene {
        WindowGroup("Fathom", id: "browser") {
            BrowserWindow().environmentObject(services)
        }
        .commands { FathomCommands() }

        Settings { SettingsView().environmentObject(services) }
    }
}

struct FathomCommands: Commands {
    @FocusedValue(\.pane) var pane
    @Environment(\.openWindow) var openWindow

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("New Tab") { openWindow(id: "browser") }.keyboardShortcut("t", modifiers: .command)
            Button("New Folder") { pane?.newFolder(undo: NSApp.keyWindow?.undoManager) }
                .keyboardShortcut("n", modifiers: [.command, .shift]).disabled(pane?.currentFolder == nil)
            Divider()
            Button("Quick Search Window") { QuickPanelController.shared.toggle() }
        }
        CommandGroup(after: .textEditing) {
            Button("Find") { pane?.showSearch() }.keyboardShortcut("f", modifiers: .command)
        }
        CommandMenu("Go") {
            Button("Enclosing Folder") { pane?.goUp() }.keyboardShortcut(.upArrow, modifiers: .command).disabled(pane?.currentFolder == nil)
            Divider()
            Button("Home") { pane?.browse(FileManager.default.homeDirectoryForCurrentUser) }.keyboardShortcut("h", modifiers: [.command, .shift])
            Button("Desktop") { pane?.browse(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")) }.keyboardShortcut("d", modifiers: [.command, .option])
            Button("Downloads") { pane?.browse(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")) }.keyboardShortcut("l", modifiers: [.command, .option])
            Button("Applications") { pane?.browse(URL(fileURLWithPath: "/Applications")) }.keyboardShortcut("a", modifiers: [.command, .shift])
        }
        CommandMenu("Index") {
            Button("Rescan All Locations") { AppServices.shared.service.rescanAll() }
            Button("Add Location…") { AppServices.shared.chooseRoot() }
        }
    }
}
