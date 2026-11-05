import AppKit
import SwiftUI
import Quartz
import FathomCore

/// NSTableView subclass: keyboard workflow and Quick Look panel control.
@MainActor final class FileTableView: NSTableView, @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    weak var coordinator: ResultsTable.Coordinator?
    var hoverRow = -1

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with e: NSEvent) { setHover(row(at: convert(e.locationInWindow, from: nil))) }
    override func mouseExited(with e: NSEvent) { setHover(-1) }
    private func setHover(_ r: Int) {
        guard r != hoverRow else { return }
        for old in [hoverRow, r] where old >= 0 && old < numberOfRows {
            if let v = rowView(atRow: old, makeIfNecessary: false) as? ExplorerRowView { v.hovered = old == r }
        }
        hoverRow = r
    }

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
        case 7 where cmd: coordinator?.model.cutFiles(coordinator?.selectedRows() ?? [])        // ⌘X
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
        table.style = .plain
        table.usesAlternatingRowBackgroundColors = false
        table.backgroundColor = Theme.content
        table.gridStyleMask = []
        table.selectionHighlightStyle = .regular
        table.allowsMultipleSelection = true
        table.allowsColumnReordering = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.rowHeight = 26
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.setAccessibilityLabel("Results")
        let cols: [(SortColumn, String, CGFloat)] = [(.name, "Name", 320), (.modified, "Date modified", 150), (.kind, "Type", 150), (.size, "Size", 90), (.path, "Folder", 320)]
        for (id, title, w) in cols {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id.rawValue))
            c.title = title; c.width = w; c.minWidth = 50
            c.sortDescriptorPrototype = NSSortDescriptor(key: id.rawValue, ascending: true)
            c.headerCell.attributedStringValue = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor])
            if id == .size { c.headerCell.alignment = .right }
            table.addTableColumn(c)
        }
        table.autosaveName = "FathomExplorerColumns"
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
        scroll.drawsBackground = true
        scroll.backgroundColor = Theme.content
        context.coordinator.table = table
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        let c = context.coordinator
        c.model = model
        // Explorer shows the Folder column only for search results.
        c.table?.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(SortColumn.path.rawValue))?.isHidden = model.mode != .search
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
            let f = DateFormatter(); f.dateStyle = .short; f.timeStyle = .short; return f
        }()
        private let sizeFormatter = ByteCountFormatter()
        static let folderIcon: NSImage = {
            let cfg = NSImage.SymbolConfiguration(pointSize: 14, weight: .regular).applying(.init(paletteColors: [Theme.folder]))
            return NSImage(systemSymbolName: "folder.fill", accessibilityDescription: "Folder")!.withSymbolConfiguration(cfg)!
        }()

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let v = (tableView.makeView(withIdentifier: ExplorerRowView.ident, owner: nil) as? ExplorerRowView) ?? ExplorerRowView()
            v.identifier = ExplorerRowView.ident
            v.hovered = (tableView as? FileTableView)?.hoverRow == row
            return v
        }

        init(model: PaneModel) { self.model = model; self.rows = model.rows }

        // MARK: Data

        func reloadPreservingSelection() {
            guard let t = table else { return }
            let explicit = !model.pendingSelect.isEmpty
            let resetScroll = model.resetScroll
            model.resetScroll = false
            let origin = t.enclosingScrollView?.contentView.bounds.origin
            let selected = explicit ? model.pendingSelect : selectedRows().map(\.path)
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
            // Only move the view for navigation. Live index refreshes happen several times
            // a second and must leave the user's scroll position alone.
            if explicit, let f = set.first {
                t.scrollRowToVisible(f)
            } else if resetScroll {
                if rows.count > 0 { t.scrollRowToVisible(set.first ?? 0) }
            } else if let origin, let clip = t.enclosingScrollView?.contentView {
                let maxY = max(0, t.frame.height - clip.bounds.height)
                clip.scroll(to: NSPoint(x: origin.x, y: min(origin.y, maxY)))
                t.enclosingScrollView?.reflectScrolledClipView(clip)
            }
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
                cell.imageView?.image = r.isDir && !r.isPackage ? Coordinator.folderIcon : TypeInfo.shared.icon(path: r.path, ext: r.ext, isDir: r.isDir, isPackage: r.isPackage)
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
            tf.font = .systemFont(ofSize: 12)
            tf.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(tf); cell.textField = tf
            if withImage {
                let iv = NSImageView(); iv.translatesAutoresizingMaskIntoConstraints = false
                iv.imageScaling = .scaleProportionallyUpOrDown
                cell.addSubview(iv); cell.imageView = iv
                NSLayoutConstraint.activate([
                    iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
                    iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                    iv.widthAnchor.constraint(equalToConstant: 16), iv.heightAnchor.constraint(equalToConstant: 16),
                    tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6),
                ])
            } else {
                tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8).isActive = true
            }
            NSLayoutConstraint.activate([
                tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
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
                if targets.count == 1, let f = targets.first, f.isDir && !f.isPackage {
                    add("Open in New Tab", #selector(menuNewTab))
                    let pinned = AppServices.shared.isPinned(f.url)
                    add(pinned ? "Unpin from Quick access" : "Pin to Quick access", #selector(menuPin))
                }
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
                add("Cut", #selector(menuCut), key: "x", mods: .command)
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
        @objc func menuNewTab() {
            if let r = targetRows().first { WindowOpener.shared.openTab(r.path) }
        }
        @objc func menuPin() {
            guard let r = targetRows().first else { return }
            let s = AppServices.shared
            if s.isPinned(r.url) { s.unpin(r.url.standardizedFileURL.path) } else { s.pin(r.url) }
        }
        @objc func menuRename() { model.renameTarget = targetRows().first }
        @objc func menuBatchRename() { model.batchRenameTargets = targetRows().map(\.url) }
        @objc func menuDuplicate() { model.duplicate(targetRows(), undo: table?.window?.undoManager) }
        @objc func menuTrash() { model.trash(targetRows(), undo: table?.window?.undoManager) }
        @objc func menuCut() { model.cutFiles(targetRows()) }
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

/// Row with Explorer-style flat hover and selection fills; text stays dark on selection.
final class ExplorerRowView: NSTableRowView {
    static let ident = NSUserInterfaceItemIdentifier("ExplorerRow")
    var hovered = false { didSet { if hovered != oldValue { needsDisplay = true } } }

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override func drawBackground(in dirtyRect: NSRect) {
        Theme.content.setFill(); bounds.fill()
        if hovered && !isSelected {
            Theme.hover.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 1), xRadius: 3, yRadius: 3).fill()
        }
    }

    override func drawSelection(in dirtyRect: NSRect) {
        let active = window?.isKeyWindow == true && (window?.firstResponder as? NSView).map { $0.isDescendant(of: superview ?? self) } == true
        (active ? Theme.selection : Theme.selectionInactive).setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 1), xRadius: 3, yRadius: 3).fill()
    }
}
