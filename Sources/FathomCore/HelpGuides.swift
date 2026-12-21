/// The in-app help. Kept as plain data so tests can check that every search example works.
///
/// Body lines: `## ` heading, `- ` bullet, `1. ` step, `> ` tip, `= example => meaning` table
/// row, anything else a paragraph. Inline Markdown (**bold**, `code`, links) works everywhere.
public struct HelpGuide: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let symbol: String
    public let body: String

    public var lines: [String] { body.split(separator: "\n").map(String.init) }

    /// True when every word of `query` appears in the guide.
    public func matches(_ query: String) -> Bool {
        let text = title + "\n" + body
        return query.split(separator: " ").allSatisfy { text.localizedStandardContains($0) }
    }

    /// The two halves of a `= example => meaning` line.
    public static func row(_ line: String) -> (String, String)? {
        guard line.hasPrefix("= "), let r = line.range(of: " => ", options: .backwards) else { return nil }
        return (String(line[line.index(line.startIndex, offsetBy: 2)..<r.lowerBound]), String(line[r.upperBound...]))
    }

    public static let all: [HelpGuide] = [
        HelpGuide(id: "start", title: "Getting Started", symbol: "sparkles", body: #"""
Fathom is a file manager with instant search. It keeps a list of your file names on this Mac, so results appear as you type.
## The first time you open it
1. Fathom indexes your home folder. You can use the app while it works; progress shows in the status bar at the bottom.
2. macOS may ask to let Fathom see your Desktop, Documents and Downloads. Click **Allow** for the folders you want to search.
3. When the status bar shows only the item count, such as **Index: 120,000**, the index is ready.
## Finding your way around
- **Left:** Home, Quick access and your drives.
- **Top:** the command bar, the address bar and the search box.
- **Middle:** your files. Double-click a folder to open it.
- **Right:** the preview pane. Turn it on with the button at the top right, or ⌥⌘P.
- **Bottom:** item counts, copy progress, free space and the index status.
> Fathom reads file names, sizes and dates. It doesn't search inside files.
"""#),
        HelpGuide(id: "search", title: "Searching", symbol: "magnifyingglass", body: #"""
## Search one folder
1. Open the folder.
2. Click the search box at the top right and start typing. Results come from that folder and everything inside it.
The folder must be inside an indexed location. See **Indexed Locations**.
## Search everywhere
- Press ⌘F, or click **Search everything** at the top left.
- From any app, press ⌃⌥Space to open the quick search window. You can change this shortcut in **Settings**.
## Work with the results
- Press ↓ or Return to move from the search box to the results.
- Press Return to open the selected item, or Space for Quick Look.
- To see where a file is, right-click it and choose **Show Enclosing Folder in Fathom**.
- Press Esc in the search box to clear it.
- Click the magnifying glass in the search box for recent searches.
> Capital letters don't matter, and words can be in any order: `invoice march` finds "March Invoice.pdf".
"""#),
        HelpGuide(id: "syntax", title: "Search Syntax", symbol: "text.magnifyingglass", body: #"""
Type any of these in the search box. You can combine them, for example `invoice ext:pdf dm:thisyear`.
## Words
= report invoice => Both words, in any order
= jpg | png => Either one
= !draft => Leave out names containing this
= <jpg | png> holiday => Group with < and >
= "two words" => This exact phrase
= *.pdf => * stands for any characters, and the pattern must match the whole name
= rep?rt.txt => ? stands for one character
= docs/2024 => With a slash, the whole path is searched
## Type
= ext:jpg;png => These file extensions
= pic: => Pictures. Also audio: video: doc: zip: exe:
= pic:holiday => Pictures with "holiday" in the name
= file: => Only files
= folder:projects => Only folders with this in the name
## Size
= size:>10mb => Bigger than 10 MB
= size:1kb..5mb => Between two sizes
= size:empty => Empty files
= size:large => 1 to 16 MB. Also tiny, small, medium, huge and gigantic
## Date modified
= dm:today => Also yesterday, thisweek, lastweek, thismonth, lastmonth, thisyear, lastyear
= dm:last7days => Any number of days works
= dm:2024-05 => A year, a month or a day (2024-05-31)
= dm:>2024-01-01 => After a date
= dm:2024-01..2024-03 => Between two dates
## Place
= parent:~/Documents => Directly in this folder
= infolder:~/Documents => Anywhere inside this folder
= infolder:"~/My Projects" => Put quotes around paths with spaces
## Exact matching
= case:README => Capital letters must match
= wfn:notes.txt => The whole file name must match
= path:work => Search the whole path, not just the name
= regex:^IMG_\d+\.heic$ => Regular expression. Very slow ones stop early
> `ext:` and `size:` find files only, never folders. 1 KB is 1,024 bytes here.
"""#),
        HelpGuide(id: "browse", title: "Browsing and Views", symbol: "folder", body: #"""
## Move between folders
- Click any part of the address bar to jump to that folder.
- Click the empty space in the address bar to type or paste a path, then press Return.
- Right-click a folder in the address bar or on the left for **Copy Path**, **Open in New Tab** and **Open in Terminal**.
- Use the arrows, or ⌘[ for back, ⌘] for forward and ⌘↑ for the parent folder.
## Change how files look
- **View** switches between details and small, medium or large icons.
- **Sort** changes the order. In details view you can also click a column heading.
- **View › Hidden items**, or the eye button, shows files macOS normally hides.
- The moon or sun button switches between dark and light. To follow your Mac's setting again, choose **View › Appearance › System**.
## Preview pane
Select a file to preview it. With nothing selected, the pane shows folder size, file types and the largest files. Subfolder totals need the folder to be in an indexed location.
## Quick access
Right-click a folder and choose **Pin to Quick access**. Right-click a pin to move it up or down, or to unpin it.
## Tabs and two panes
- Press ⌘T for a new tab, or ⇧⌘T for a new tab at the same folder.
- **View › Dual pane**, or the split button at the top right, shows two folders side by side, handy for dragging files across.
"""#),
        HelpGuide(id: "files", title: "Working with Files", symbol: "doc.on.doc", body: #"""
## Copy and move
- Use **Cut**, **Copy** and **Paste** in the command bar, or ⌘X, ⌘C and ⌘V.
- Drag files to a folder in details view. On the same drive this moves them; to another drive it copies them. Hold ⌥ to always copy.
- If a name is already taken, Fathom asks whether to keep both or skip. It never replaces your existing file.
- To stop a long copy, click **Stop** in the status bar.
## Create
Open a folder and click **New** for a folder, text file, spreadsheet and more.
## Rename
- Select one item and click **Rename**.
- Select several and click **Rename** to change them all at once: find and replace, add text before or after, or add numbers. You see every new name before anything changes.
## Delete
**Delete**, or ⌘⌫, moves items to the Trash, so you can get them back. Fathom has no permanent delete.
## Undo
Press ⌘Z after renaming, moving, duplicating or moving something to the Trash.
"""#),
        HelpGuide(id: "drives", title: "External Drives and Ejecting", symbol: "externaldrive", body: #"""
Connected drives appear on the left under **This Mac**, with their free space.
## Eject a drive
1. Click the eject button next to the drive, or right-click the drive and choose **Eject**.
2. Wait for **Safe to unplug**. Until then, keep the drive plugged in.
Your startup disk has no eject button.
## If it won't eject
The message names the app that is using the drive. Close its files on that drive, then eject again. Fathom never forces a drive out, because that can damage files.
- If Fathom is copying to or from the drive, wait for the copy to finish or click **Stop** in the status bar.
- If the drive holds several volumes, Fathom lists the others first, because ejecting disconnects all of them.
> Pulling a drive out before **Safe to unplug** can lose files, whichever app you use.
## Search an external drive
Add it in **Settings › Indexed Locations**. While it is unplugged, its files still show in results but can't be opened. Fathom checks the drive again when you reconnect it.
"""#),
        HelpGuide(id: "locations", title: "Indexed Locations", symbol: "internaldrive", body: #"""
Fathom searches only the folders you choose. To begin with, that is your home folder.
## Add or remove a location
1. Open **Settings** (⌘,).
2. Under **Indexed Locations**, click **Add…** and choose a folder or drive. To remove one, select it and click **Remove**.
Removing a location doesn't touch the files in it.
## Keeping up to date
- Fathom notices new, renamed and deleted files by itself.
- To check everything again, choose **Index › Rescan All Locations**.
- Click **Index** in the status bar to see what is covered and what couldn't be read.
## Good to know
- **Network drives:** changes made by other computers may not appear until you rescan.
- **Apps and photo libraries** count as single items. To search inside them, turn on **Index inside packages** in Settings.
- **iCloud files** that aren't downloaded are listed, and indexing doesn't download them.
"""#),
        HelpGuide(id: "keys", title: "Keyboard Shortcuts", symbol: "keyboard", body: #"""
## Search
= ⌘F => Search everywhere
= ⌃⌥Space => Quick search window, from any app (change it in Settings)
= ↓ or Return => Go from the search box to the results
= Esc => Clear the search box, or go from the file list to the search box
## Files
= Return or ⌘↓ => Open
= Space => Quick Look
= ⌘X  ⌘C  ⌘V => Cut, copy, paste
= ⌥⌘C => Copy path
= ⌘⌫ => Move to Trash
= ⇧⌘N => New folder
= ⌘Z => Undo
## Go to
= ⌘[  and  ⌘] => Back and forward
= ⌘↑ => Parent folder
= ⇧⌘H => Home
= ⌥⌘D => Desktop
= ⌥⌘L => Downloads
= ⇧⌘A => Applications
## Windows and tabs
= ⌘T => New tab
= ⇧⌘T => New tab at the current folder
= ⌘1 to ⌘9 => Go to a tab
= ⌘0 => Show the Fathom window
= ⌥⌘P => Show or hide the preview pane
= ⌘, => Settings
> Space, Esc, ⌘↓ and the copy and paste keys work in details view.
"""#),
        HelpGuide(id: "trouble", title: "Troubleshooting", symbol: "wrench.and.screwdriver", body: #"""
## A file doesn't show up in search
1. Click **Index** in the status bar and check that the file's folder is inside a listed location. If not, add it in **Settings**.
2. If the name starts with a dot, or the file is in a hidden folder, turn on **View › Hidden items**.
3. Choose **Index › Rescan All Locations**.
## "Can't Show This Folder"
macOS is blocking access.
- **Desktop, Documents or Downloads:** open System Settings › Privacy & Security › Files and Folders and turn them on for Fathom.
- **Mail, Messages or Safari data:** these need Full Disk Access, in the same part of System Settings. Fathom works without it.
- **Another user's folders** stay private, even with Full Disk Access.
## The status bar says "Live updates off, retrying"
macOS couldn't start telling Fathom about changes. Fathom keeps trying and catches up by itself. To refresh now, choose **Index › Rescan All Locations**.
## The quick search shortcut does nothing
Another app may be using it. Choose a different one in **Settings › Quick Search Window**.
## A drive won't eject
See **External Drives and Ejecting**.
## Still stuck?
[Report a problem on GitHub](https://github.com/chaya-nz/Fathom/issues). Reports are public, so leave out private file names and check screenshots first.
"""#),
        HelpGuide(id: "privacy", title: "Privacy", symbol: "lock", body: #"""
- File names, the index and your search history stay on this Mac.
- Fathom makes no network connections, and has no accounts, tracking or ads. These guides are built in, so they work offline. Links open in your web browser.
- The index is stored in `~/Library/Application Support/Fathom`, readable only by your user account.
- To clear your search history, open **Settings** and click **Clear Search History**.
"""#),
    ]
}
