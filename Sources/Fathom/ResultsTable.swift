import AppKit
import SwiftUI
import Quartz
import FathomCore

/// NSTableView subclass: keyboard workflow and Quick Look panel control.
@MainActor final class FileTableView: NSTableView, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    weak var coordinator: ResultsTable.Coordinator?

    override func keyDown(with e: NSEvent) {
        let cmd = e.modifierFlags.contains(.command)
        let opt = e.modifierFlags.contains(.option)
        switch Int(e.keyCode) {
        case 36, 76:  coordinator?.openSelected()                         // Return / Enter
        case 49:      toggleQuickLook()                                   // Space
        case 51 where cmd: coordinator?.trashSelected()                   // ⌘⌫
        case 125 where cmd: coordinator?.openSelected()                   // ⌘↓
        case 126 where cmd: coordinator?.model.goUp()                     // ⌘↑
        case 53:      coordinator?.model.focusSearchToken += 1            // Esc → search field
        case 8 where cmd && opt: coordinator?.model.copyPaths(coordinator?.selectedRows() ?? [])  // ⌥⌘C
        case 8 where cmd: coordinator?.model.copyFiles(coordinator?.selectedRows() ?? [])         // ⌘C
        case 9 where cmd: coordinator?.model.paste(undo: window?.undoManager)                     // ⌘V
        default: super.keyDown(with: e)
        }
    }

    @objc func toggleQuickLook() {
        guard let p = QLPreviewPanel.shared() else { return }
        if QLPreviewPanel.sharedPreviewPanelExists() && p.isVisible { p.orderOut(nil) } else { p.makeKeyAndOrderFront(nil) }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = self; panel.delegate = self }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = nil; panel.delegate = nil }
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { coordinator?.selectedRows().count ?? 0 }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        (coordinator?.selectedRows()[index].url as NSURL?)
    }
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        // Arrow keys in the panel move the table selection.
        if event.type == .keyDown { keyDown(with: event); return true }
        return false
    }
}

struct ResultsTable: NSViewRepresentable {
    @ObservedObject var model: PaneModel

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = FileTableView()
        table.coordinator = context.coordinator
        table.style = .inset
        table.usesAlternatingRowBackgroundColors = true
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.rowHeight = 22
        table.intercellSpacing = NSSize(width: 6, height: 2)
        table.setAccessibilityLabel("Results")
        let cols: [(SortColumn, String, CGFloat)] = [(.name, "Name", 300), (.path, "Location", 320), (.kind, "Kind", 130), (.size, "Size", 80), (.modified, "Date Modified", 150)]
        for (id, title, w) in cols {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id.rawValue))
            c.title = title; c.width = w; c.minWidth = 50
            c.sortDescriptorPrototype = NSSortDescriptor(key: id.rawValue, ascending: true)
            if id == .size { c.headerCell.alignment = .right }
            table.addTableColumn(c)
        }
        table.autosaveName = "FathomResults"
        table.autosaveTableColumns = true
        table.sortDescriptors = [NSSortDescriptor(key: model.sortColumn.rawValue, ascending: model.ascending)]
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked)
        table.menu = context.coordinator.makeMenu()
        table.registerForDraggedTypes([.fileURL])
        table.setDraggingSourceOperationMask([.copy, .move, .link], forLocal: false)
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: true)

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        context.coordinator.table = table
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        let c = context.coordinator
        c.model = model
        if c.lastReload != model.reloadToken {
            c.lastReload = model.reloadToken
            c.reloadPreservingSelection()
        }
        if c.lastFocus != model.focusTableToken {
            c.lastFocus = model.focusTableToken
            DispatchQueue.main.async {
                guard let t = c.table else { return }
                t.window?.makeFirstResponder(t)
                if t.selectedRow < 0 && t.numberOfRows > 0 { t.selectRowIndexes([0], byExtendingSelection: false) }
            }
        }
    }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        var model: PaneModel
        weak var table: FileTableView?
        var lastReload = -1
        var lastFocus = 0
        private var rows: RowSource
        private let dateFormatter: DateFormatter = {
            let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short; f.doesRelativeDateFormatting = true; return f
        }()
        private let sizeFormatter = ByteCountFormatter()

        init(model: PaneModel) { self.model = model; self.rows = model.rows }

        // MARK: Data

        func reloadPreservingSelection() {
            guard let t = table else { return }
            let selected = model.pendingSelect.isEmpty ? selectedRows().map(\.path) : model.pendingSelect
            let wasFocused = t.window?.firstResponder === t
            let anchor = t.selectedRow >= 0 ? t.selectedRow : nil
            rows = model.rows
            model.pendingSelect = []
            t.reloadData()
            var set = IndexSet()
            if selected.count <= 200 {
                for p in selected { if let i = rows.position(ofPath: p) { set.insert(i) } }
            }
            if set.isEmpty, wasFocused, let a = anchor, rows.count > 0 { set.insert(min(a, rows.count - 1)) }
            t.selectRowIndexes(set, byExtendingSelection: false)
            if let f = set.first { t.scrollRowToVisible(f) } else if rows.count > 0 && anchor == nil { t.scrollRowToVisible(0) }
            selectionChanged()
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let col = tableColumn, row < rows.count else { return nil }
            let r = rows.row(row)
            let isName = col.identifier.rawValue == SortColumn.name.rawValue
            let ident = NSUserInterfaceItemIdentifier(isName ? "nameCell" : "textCell")
            let cell = (tableView.makeView(withIdentifier: ident, owner: nil) as? NSTableCellView) ?? makeCell(ident, withImage: isName)
            let tf = cell.textField!
            tf.textColor = r.exists ? (col.identifier.rawValue == SortColumn.name.rawValue ? .labelColor : .secondaryLabelColor) : .tertiaryLabelColor
            tf.alignment = .left
            switch SortColumn(rawValue: col.identifier.rawValue)! {
            case .name:
                tf.stringValue = r.name
                cell.imageView?.image = TypeInfo.shared.icon(path: r.path, ext: r.ext, isDir: r.isDir, isPackage: r.isPackage)
                cell.setAccessibilityLabel("\(r.name), \(r.isDir ? "folder" : TypeInfo.shared.kind(ext: r.ext, isDir: false))")
            case .path: tf.stringValue = (r.parentPath as NSString).abbreviatingWithTildeInPath; tf.lineBreakMode = .byTruncatingHead
            case .kind: tf.stringValue = TypeInfo.shared.kind(ext: r.ext, isDir: r.isDir, isPackage: r.isPackage)
            case .size:
                tf.stringValue = r.isDir && !r.isPackage ? "--" : sizeFormatter.string(fromByteCount: r.size)
                tf.alignment = .right
            case .modified: tf.stringValue = r.mtime > 0 ? dateFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(r.mtime))) : "--"
            }
            return cell
        }

        private func makeCell(_ id: NSUserInterfaceItemIdentifier, withImage: Bool) -> NSTableCellView {
            let cell = NSTableCellView()
            cell.identifier = id
            let tf = NSTextField(labelWithString: "")
            tf.lineBreakMode = .byTruncatingMiddle
            tf.font = .systemFont(ofSize: NSFont.systemFontSize)
            tf.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(tf); cell.textField = tf
            if withImage {
                let iv = NSImageView(); iv.translatesAutoresizingMaskIntoConstraints = false
                iv.imageScaling = .scaleProportionallyUpOrDown
                cell.addSubview(iv); cell.imageView = iv
                NSLayoutConstraint.activate([
                    iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    iv.widthAnchor.constraint(equalToConstant: 16), iv.heightAnchor.constraint(equalToConstant: 16),
                    tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                ])
            } else {
                tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2).isActive = true
            }
            NSLayoutConstraint.activate([
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            return cell
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard let d = tableView.sortDescriptors.first, let key = d.key, let c = SortColumn(rawValue: key) else { return }
            model.setSort(c, ascending: d.ascending)
        }

        func tableViewSelectionDidChange(_ notification: Notification) { selectionChanged() }

        private func selectionChanged() {
            model.selection = selectedRows()
            if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible { QLPreviewPanel.shared().reloadData() }
        }

        func selectedRows() -> [RowInfo] {
            guard let t = table else { return [] }
            let sel = t.selectedRowIndexes
            if sel.count > 5000 { return sel.prefix(5000).map { rows.row($0) } }
            return sel.compactMap { $0 < rows.count ? rows.row($0) : nil }
        }

        /// Context-menu targets: clicked row (if outside selection) or the selection.
        private func targetRows() -> [RowInfo] {
            guard let t = table else { return [] }
            let clicked = t.clickedRow
            if clicked >= 0 && !t.selectedRowIndexes.contains(clicked) { return [rows.row(clicked)] }
            return selectedRows()
        }

        // MARK: Actions

        @objc func doubleClicked() {
            guard let t = table, t.clickedRow >= 0 else { return }
            model.open(selectedRows())
        }
        func openSelected() { model.open(selectedRows()) }
        func trashSelected() { model.trash(selectedRows(), undo: table?.window?.undoManager) }

        // MARK: Context menu

        func makeMenu() -> NSMenu { let m = NSMenu(); m.delegate = self; return m }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            let targets = targetRows()
            func add(_ title: String, _ sel: Selector, key: String = "", mods: NSEvent.ModifierFlags = []) {
                let i = NSMenuItem(title: title, action: sel, keyEquivalent: key); i.keyEquivalentModifierMask = mods; i.target = self; menu.addItem(i)
            }
            if !targets.isEmpty {
                add("Open", #selector(menuOpen))
                let openWith = NSMenuItem(title: "Open With", action: nil, keyEquivalent: "")
                let sub = NSMenu()
                if let first = targets.first {
                    for app in NSWorkspace.shared.urlsForApplications(toOpen: first.url).prefix(15) {
                        let it = NSMenuItem(title: FileManager.default.displayName(atPath: app.path), action: #selector(menuOpenWith(_:)), keyEquivalent: "")
                        it.representedObject = app; it.target = self
                        it.image = NSWorkspace.shared.icon(forFile: app.path); it.image?.size = NSSize(width: 16, height: 16)
                        sub.addItem(it)
                    }
                }
                if sub.items.isEmpty { sub.addItem(NSMenuItem(title: "No applications", action: nil, keyEquivalent: "")) }
                openWith.submenu = sub; menu.addItem(openWith)
                add("Quick Look", #selector(menuQuickLook), key: " ")
                add("Reveal in Finder", #selector(menuReveal))
                if model.mode == .search, let f = targets.first {
                    add("Show Enclosing Folder in Fathom", #selector(menuEnclosing))
                    _ = f
                }
                menu.addItem(.separator())
                if targets.count == 1 { add("Rename…", #selector(menuRename)) }
                if targets.count > 1 { add("Batch Rename \(targets.count) Items…", #selector(menuBatchRename)) }
                add("Duplicate", #selector(menuDuplicate))
                add("Move to Trash", #selector(menuTrash), key: "\u{8}", mods: .command)
                menu.addItem(.separator())
                add("Copy", #selector(menuCopy), key: "c", mods: .command)
                add("Copy Path", #selector(menuCopyPath), key: "c", mods: [.command, .option])
            }
            if model.currentFolder != nil {
                if !targets.isEmpty { menu.addItem(.separator()) }
                add("New Folder", #selector(menuNewFolder))
                add("Paste", #selector(menuPaste), key: "v", mods: .command)
            }
        }

        @objc func menuOpen() { model.open(targetRows()) }
        @objc func menuOpenWith(_ s: NSMenuItem) {
            guard let app = s.representedObject as? URL else { return }
            NSWorkspace.shared.open(targetRows().map(\.url), withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        }
        @objc func menuQuickLook() { table?.toggleQuickLook() }
        @objc func menuReveal() { model.reveal(targetRows()) }
        @objc func menuEnclosing() {
            guard let r = targetRows().first else { return }
            model.pendingSelect = [r.path]
            model.browse(URL(fileURLWithPath: r.parentPath))
        }
        @objc func menuRename() { model.renameTarget = targetRows().first }
        @objc func menuBatchRename() { model.batchRenameTargets = targetRows().map(\.url) }
        @objc func menuDuplicate() { model.duplicate(targetRows(), undo: table?.window?.undoManager) }
        @objc func menuTrash() { model.trash(targetRows(), undo: table?.window?.undoManager) }
        @objc func menuCopy() { model.copyFiles(targetRows()) }
        @objc func menuCopyPath() { model.copyPaths(targetRows()) }
        @objc func menuNewFolder() { model.newFolder(undo: table?.window?.undoManager) }
        @objc func menuPaste() { model.paste(undo: table?.window?.undoManager) }

        // MARK: Drag and drop

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            let r = rows.row(row)
            return r.exists ? r.url as NSURL : nil
        }

        func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
            let dest = dropDestination(row: row, op: op)
            guard dest != nil else { return [] }
            if op == .above { tableView.setDropRow(-1, dropOperation: .on) }
            if (info.draggingSourceOperationMask.contains(.copy) && NSEvent.modifierFlags.contains(.option)) { return .copy }
            return info.draggingSourceOperationMask.contains(.move) ? .move : .copy
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation op: NSTableView.DropOperation) -> Bool {
            guard let dest = dropDestination(row: row, op: op) else { return false }
            let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            guard !urls.isEmpty else { return false }
            // Finder semantics: move within a volume, copy across volumes; Option forces copy.
            let sameVolume = urls.allSatisfy {
                (try? $0.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject) == (try? dest.resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier as? NSObject)
            }
            let copy = NSEvent.modifierFlags.contains(.option) || !sameVolume || !info.draggingSourceOperationMask.contains(.move)
            model.transfer(urls, to: dest, mode: copy ? .copy : .move, undo: tableView.window?.undoManager)
            return true
        }

        private func dropDestination(row: Int, op: NSTableView.DropOperation) -> URL? {
            if op == .on, row >= 0, row < rows.count {
                let r = rows.row(row)
                if r.isDir && !r.isPackage && r.exists { return r.url }
            }
            return model.currentFolder
        }
    }
}
