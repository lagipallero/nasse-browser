import AppKit
import UniformTypeIdentifiers

/// Drives the Finder-style outline view: lazy folder loading, sorting, drag & drop,
/// rename, delete, new folder, upload and download.
@MainActor
final class BrowserController: NSObject, ObservableObject {
    static let shared = BrowserController()

    let outlineView = RemoteOutlineView()
    let scrollView = NSScrollView()

    @Published private(set) var statusText = ""
    @Published private(set) var errorText: String?
    @Published private(set) var selectionCount = 0
    /// Exactly one item is selected, and it's a folder.
    @Published private(set) var isFolderSelected = false
    @Published private(set) var isLoading = false

    /// Text of the search field in the toolbar: filters the opened folders by name.
    @Published var searchText = "" {
        didSet { if searchText != oldValue { applyFilters() } }
    }
    /// True while the list is filtered.
    var isSearching: Bool { !query.isEmpty }
    /// The toolbar's search field (set by the field itself), for moving keyboard focus to it.
    weak var searchField: NSSearchField?

    private var root = RemoteItem.makeRoot()
    private var hidden = HiddenItems.current
    private var showsHidden = HiddenItems.isShowing
    private var query: String { searchText.trimmingCharacters(in: .whitespaces) }
    private var matchCount = 0
    /// While true, expand/collapse done by the app (search, restoring) isn't recorded as the user's choice.
    private var suppressExpansionTracking = false
    private var loadingCount = 0 { didSet { isLoading = loadingCount > 0 } }
    private var contextItems: [RemoteItem] = []
    /// For the items that are dragged next.
    private var drag = DragOut()
    /// The last question about a folder that was dragged out of the window.
    private var asking: Task<Void, Never>?
    private var namesEditable = true
    private var showsLinkSymbols = UserDefaults.standard.bool(forKey: PrefKey.showLinkSymbols)

    private enum Column {
        static let name = NSUserInterfaceItemIdentifier("name")
        static let date = NSUserInterfaceItemIdentifier("date")
        static let size = NSUserInterfaceItemIdentifier("size")
        static let kind = NSUserInterfaceItemIdentifier("kind")
    }

    var hasSelection: Bool { selectionCount > 0 }
    private var app: AppModel { .shared }

    override private init() {
        super.init()
        namesEditable = !readOnly
        setUpOutline()
        NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if !self.searchEnabled && self.isSearching { self.endSearch() }
                let hidden = HiddenItems.current, showsHidden = HiddenItems.isShowing
                if hidden != self.hidden || showsHidden != self.showsHidden {
                    self.hidden = hidden
                    self.showsHidden = showsHidden
                    self.applyFilters()
                }
                if self.namesEditable == self.readOnly { self.updateNameEditing() }
                let symbols = UserDefaults.standard.bool(forKey: PrefKey.showLinkSymbols)
                if symbols != self.showsLinkSymbols {
                    self.showsLinkSymbols = symbols
                    self.updateSharedMarks()
                }
            }
        }
        FolderSizes.shared.onChange = { [weak self] in self?.folderSizesChanged() }
        FolderSizes.shared.onProblem = { [weak self] path, error in
            self?.showError("Could not calculate the size of “\(RemotePath.name(path))”", error)
        }
        NotificationCenter.default.addObserver(forName: .nasseConnectionRestored, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshAll() }
        }
    }

    private func setUpOutline() {
        let ov = outlineView
        ov.controller = self
        ov.headerView = NSTableHeaderView()
        ov.style = .fullWidth
        ov.usesAlternatingRowBackgroundColors = true
        ov.allowsMultipleSelection = true
        ov.allowsColumnReordering = true
        ov.allowsColumnResizing = true
        ov.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        ov.rowSizeStyle = .default
        ov.indentationPerLevel = 14
        ov.autoresizesOutlineColumn = false

        let specs: [(NSUserInterfaceItemIdentifier, String, CGFloat, CGFloat, String)] = [
            (Column.name, "Name", 340, 140, "name"),
            (Column.date, "Date Modified", 180, 90, "date"),
            (Column.size, "Size", 90, 60, "size"),
            (Column.kind, "Kind", 150, 60, "kind"),
        ]
        for (id, title, width, minWidth, key) in specs {
            let col = NSTableColumn(identifier: id)
            col.title = title
            col.width = width
            col.minWidth = minWidth
            col.sortDescriptorPrototype = NSSortDescriptor(key: key, ascending: true)
            if id == Column.size { col.headerCell.alignment = .right }
            ov.addTableColumn(col)
            if id == Column.name { ov.outlineTableColumn = col }
        }
        ov.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
        ov.autosaveName = "RemoteOutline"
        ov.autosaveTableColumns = true

        ov.dataSource = self
        ov.delegate = self
        ov.target = self
        ov.doubleAction = #selector(doubleClicked(_:))

        ov.registerForDraggedTypes([.fileURL, .nasseRemoteItem])
        ov.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        ov.setDraggingSourceOperationMask(.copy, forLocal: false)
        ov.draggingDestinationFeedbackStyle = .regular

        let menu = NSMenu()
        menu.delegate = self
        ov.menu = menu

        scrollView.documentView = ov
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
    }

    // MARK: - Loading

    /// Throws away the tree and loads the server root again (after connecting).
    func resetAndLoad() {
        root = RemoteItem.makeRoot()
        outlineView.reloadData()
        errorText = nil
        updateStatus()
        guard app.isConnected else { return }
        Task { await load(root) }
    }

    func clear() {
        root = RemoteItem.makeRoot()
        outlineView.reloadData()
        updateStatus()
    }

    /// Lists a folder on the server and merges the result into the tree, keeping
    /// expansion and selection of items that still exist.
    @discardableResult
    func load(_ item: RemoteItem) async -> Bool {
        guard let client = app.client, app.isConnected else { return false }
        item.loadToken += 1
        let token = item.loadToken
        loadingCount += 1
        defer { loadingCount -= 1 }

        do {
            let r = try await client.call("operations/list", ["fs": RemotePath.rootFs, "remote": item.path])
            guard token == item.loadToken else { return false }
            let entries = r["list"] as? [[String: Any]] ?? []

            // (By the bytes: "ä" can be stored in two ways, and those are two items.)
            var existing: [Data: RemoteItem] = [:]
            for c in item.children ?? [] { existing[Spelling.id(c.name)] = c }

            var kids: [RemoteItem] = []
            kids.reserveCapacity(entries.count)
            for e in entries {
                guard let name = e["Name"] as? String else { continue }
                let isDir = (e["IsDir"] as? Bool) ?? false
                let size = isDir ? -1 : JSON.int64(e["Size"])
                let mod = Fmt.parseDate(e["ModTime"] as? String)
                if let old = existing[Spelling.id(name)], old.isDir == isDir {
                    old.size = size
                    old.modTime = mod
                    old.path = RemotePath.join(item.path, name)
                    kids.append(old)
                } else {
                    kids.append(RemoteItem(name: name, path: RemotePath.join(item.path, name), isDir: isDir,
                                           size: size, modTime: mod, parent: item))
                }
            }
            sort(&kids)

            item.children = kids
            if item.isRoot { errorText = nil }
            childrenChanged(of: item)
            SynologySharing.shared.refreshSharedItems()
            return true
        } catch {
            guard token == item.loadToken else { return false }
            if (error as? RcError)?.isNotFound == true, let parent = item.parent {
                // The folder vanished on the server: refresh its parent instead.
                await load(parent)
                return false
            }
            if item.children == nil {
                item.children = []
                childrenChanged(of: item)
            }
            errorText = "Could not list \(RemotePath.display(item.path)): \(AppModel.describe(error))"
            AppLog.shared.add(.error, .app, errorText ?? "")
            updateStatus()
            return false
        }
    }

    /// Re-lists a folder if it is currently part of the loaded tree. `subfolders`: also those in it, e.g.
    /// after merging into it.
    func refresh(path: String, subfolders: Bool = false) {
        guard let item = findItem(path), item.isDir, item.children != nil || item.isExpanded else { return }
        if subfolders { refreshTree(item) } else { Task { await load(item) } }
    }

    /// Reloads the root and every expanded folder; collapsed folders reload when next opened.
    func refreshAll() {
        guard app.isConnected else { return }
        refreshTree(root)
    }

    /// Re-lists a folder and the open ones in it. The closed ones are listed again when they're opened.
    private func refreshTree(_ top: RemoteItem) {
        var toLoad: [RemoteItem] = []
        var stale: [RemoteItem] = []
        func add(_ item: RemoteItem) {
            if item.isRoot || item.isExpanded {
                toLoad.append(item)
                for c in item.children ?? [] where c.isDir && (c.children != nil || c.isExpanded) { add(c) }
            } else {
                stale.append(item)
            }
        }
        add(top)
        for c in stale {
            c.loadToken += 1        // (a listing that isn't done yet is too old)
            c.children = nil
            c.shown = nil
            outlineView.reloadItem(c, reloadChildren: true)
        }
        for item in toLoad { Task { await load(item) } }
    }

    /// Loads the tree if we're connected but nothing has been listed yet (e.g. the window opened late).
    func loadIfNeeded() {
        guard app.isConnected, root.children == nil else { return }
        Task { await load(root) }
    }

    private func findItem(_ path: String) -> RemoteItem? {
        if path.isEmpty { return root }
        var cur = root
        for comp in path.split(separator: "/") {
            let alike = cur.children?.filter { $0.name == comp } ?? []
            guard let next = alike.first(where: { Spelling.same($0.name, String(comp)) }) ?? alike.first else { return nil }
            cur = next
        }
        return cur
    }

    // MARK: - Filtering (hidden names + search)

    private func isHidden(_ item: RemoteItem) -> Bool {
        hidden.contains(name: item.name, path: item.path, isDir: item.isDir)
    }

    /// Recomputes which children are shown. A folder is shown if its name matches the search,
    /// or if something inside it (among loaded folders) matches. Everything inside a matching folder is shown.
    private func computeShown(_ item: RemoteItem, showAll: Bool) {
        guard let kids = item.children else {
            item.shown = nil
            return
        }
        let q = query
        var out: [RemoteItem] = []
        for c in kids where showsHidden || !isHidden(c) {
            let nameMatches = !q.isEmpty && c.name.localizedStandardContains(q)
            if nameMatches { matchCount += 1 }
            let visible = q.isEmpty || showAll || nameMatches
            if c.isDir { computeShown(c, showAll: showAll || nameMatches) }
            if visible || (c.isDir && !(c.shown ?? []).isEmpty) { out.append(c) }
        }
        item.shown = out
    }

    /// Call after `item.children` changed: updates the outline while keeping expansion and selection.
    private func childrenChanged(of item: RemoteItem) {
        if query.isEmpty {
            let selected = selectedPaths()
            computeShown(item, showAll: false)
            if item.isRoot {
                outlineView.reloadData()
            } else {
                outlineView.reloadItem(item, reloadChildren: true)
            }
            restoreExpansion(under: item)
            restoreSelection(selected)
            updateStatus()
        } else {
            applyFilters()
        }
    }

    /// Re-filters the whole loaded tree (search text or hide patterns changed).
    func applyFilters() {
        let selected = selectedPaths()
        matchCount = 0
        computeShown(root, showAll: false)
        suppressExpansionTracking = true
        outlineView.reloadData()
        if query.isEmpty {
            outlineView.collapseItem(nil, collapseChildren: true)
            restoreExpansion(under: root)
        } else {
            expandMatches(under: root)
        }
        suppressExpansionTracking = false
        restoreSelection(selected)
        updateStatus()
    }

    /// Opens every folder that contains search matches.
    private func expandMatches(under item: RemoteItem) {
        for c in item.shown ?? [] where c.isDir && !(c.shown ?? []).isEmpty {
            if !c.name.localizedStandardContains(query) || c.isExpanded {
                outlineView.expandItem(c)
                expandMatches(under: c)
            }
        }
    }

    // MARK: - Reveal (from deep search)

    /// Opens the folders leading to `path`, then selects and scrolls to the item.
    /// `activate` also makes the browser the key window; otherwise it is only brought forward.
    func reveal(path: String, activate: Bool) async {
        guard app.isConnected else { return }
        if isSearching { endSearch() }              // the list filter could hide the item
        let comps = path.split(separator: "/").map(String.init)
        guard !comps.isEmpty else { return }

        if root.children == nil { await load(root) }
        var folder = root
        for name in comps.dropLast() {
            var next = folder.children?.first { $0.isDir && $0.name == name }
            if next == nil {                        // created since we last listed this folder
                await load(folder)
                next = folder.children?.first { $0.isDir && $0.name == name }
            }
            guard let next else { return }
            if next.children == nil { await load(next) }
            outlineView.expandItem(next)
            folder = next
        }
        var item = folder.children?.first { $0.name == comps.last }
        if item == nil {
            await load(folder)
            item = folder.children?.first { $0.name == comps.last }
        }
        guard let item else { return }
        let row = outlineView.row(forItem: item)
        guard row >= 0 else { return }               // e.g. hidden by the name filter
        outlineView.selectRowIndexes([row], byExtendingSelection: false)
        outlineView.scrollRowToVisible(row)

        guard let browser = outlineView.window else { return }
        if activate {
            browser.makeKeyAndOrderFront(nil)
            browser.makeFirstResponder(outlineView)
        } else {
            // Bring the browser forward but keep the window the user is working in on top.
            // (With a preview open, that's the main window; the preview itself is the key window.)
            let current = [NSApp.mainWindow, NSApp.keyWindow]
            browser.orderFront(nil)
            for case let window? in current where window !== browser { window.orderFront(nil) }
        }
    }

    // MARK: - Expand / collapse

    /// Bumped by collapseTree so a running expandTree stops.
    private var expandGeneration = 0
    private static let expandFolderLimit = 500

    /// Expands a folder and every folder inside it (nil = the whole tree), listing folders that
    /// haven't been opened yet. Works level by level, a few folders at a time, and stops after
    /// `expandFolderLimit` folders so a huge server isn't crawled by accident.
    func expandTree(_ item: RemoteItem?) {
        guard app.isConnected else { return }
        expandGeneration += 1
        let generation = expandGeneration
        let start = item ?? root
        Task {
            var level: [RemoteItem] = [start]
            var listed = 0
            var stoppedEarly = false
            loadingCount += 1
            defer { loadingCount -= 1 }

            while !level.isEmpty, generation == expandGeneration {
                // List the folders on this level that haven't been loaded yet, 4 at a time.
                var unloaded = level.filter { $0.children == nil }
                if listed + unloaded.count > Self.expandFolderLimit {
                    unloaded = Array(unloaded.prefix(max(0, Self.expandFolderLimit - listed)))
                    stoppedEarly = true
                }
                for chunk in stride(from: 0, to: unloaded.count, by: 4) {
                    guard generation == expandGeneration else { return }
                    let batch = unloaded[chunk..<min(chunk + 4, unloaded.count)]
                    await withTaskGroup(of: Void.self) { group in
                        for folder in batch {
                            group.addTask { await self.load(folder) }
                        }
                    }
                }
                listed += unloaded.count
                guard generation == expandGeneration else { return }

                for folder in level where !folder.isRoot && folder.children != nil {
                    outlineView.expandItem(folder)
                }
                if stoppedEarly { break }
                level = level.flatMap { ($0.shown ?? []).filter(\.isDir) }
            }

            if stoppedEarly && generation == expandGeneration {
                let alert = NSAlert()
                alert.messageText = "Stopped after opening \(Self.expandFolderLimit) folders"
                alert.informativeText = "This folder tree is large. Expand deeper folders one at a time, or choose Expand again to continue from here."
                _ = await present(alert)
            }
        }
    }

    /// Collapses a folder and every folder inside it (nil = the whole tree).
    func collapseTree(_ item: RemoteItem?) {
        expandGeneration += 1   // stop any expansion in progress
        func forget(_ i: RemoteItem) {
            for c in i.children ?? [] where c.isDir {
                c.isExpanded = false
                forget(c)
            }
        }
        let target = item ?? root
        if !target.isRoot { target.isExpanded = false }
        forget(target)
        suppressExpansionTracking = true
        outlineView.collapseItem(item, collapseChildren: true)
        suppressExpansionTracking = false
        if let item {
            let row = outlineView.row(forItem: item)
            if row >= 0 { outlineView.scrollRowToVisible(row) }
        }
        updateStatus()
    }

    func expandSelectedFolder() {
        if isFolderSelected, let folder = selectedItems.first { expandTree(folder) }
    }

    func collapseSelectedFolder() {
        if isFolderSelected, let folder = selectedItems.first { collapseTree(folder) }
    }

    // MARK: - Search

    var searchEnabled: Bool { UserDefaults.standard.bool(forKey: PrefKey.searchEnabled) }

    /// Typing in the list: the characters go to the search field, which takes the focus.
    func beginSearch(with text: String) {
        guard searchEnabled else { return }
        searchText += text
        focusSearchField(selectAll: false)
    }

    /// ⌘F: focus the search field with its text selected.
    func toggleSearch() {
        focusSearchField(selectAll: true)
    }

    /// Clears the filter and gives the focus back to the list.
    func endSearch() {
        searchText = ""
        searchField?.stringValue = ""
        outlineView.window?.makeFirstResponder(outlineView)
    }

    private func focusSearchField(selectAll: Bool) {
        guard let field = searchField, let window = field.window else { return }
        field.stringValue = searchText
        window.makeFirstResponder(field)
        // Focusing selects all the text; when typing, put the cursor after it so the next key adds to it.
        if !selectAll, let editor = field.currentEditor() {
            editor.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
        }
    }

    /// Moves keyboard focus from the search box to the list, selecting the first match.
    func focusOutline(selectFirstMatch: Bool) {
        outlineView.window?.makeFirstResponder(outlineView)
        guard selectFirstMatch, outlineView.selectedRowIndexes.isEmpty else { return }
        let q = query
        for row in 0..<outlineView.numberOfRows {
            if let item = outlineView.item(atRow: row) as? RemoteItem,
               q.isEmpty || item.name.localizedStandardContains(q) {
                outlineView.selectRowIndexes([row], byExtendingSelection: false)
                outlineView.scrollRowToVisible(row)
                break
            }
        }
    }

    private func restoreExpansion(under item: RemoteItem) {
        guard item.isRoot || outlineView.isItemExpanded(item) else { return }
        for c in item.shown ?? [] where c.isDir && c.isExpanded {
            outlineView.expandItem(c)
            restoreExpansion(under: c)
        }
    }

    private func selectedPaths() -> [String] { selectedItems.map(\.path) }

    private func restoreSelection(_ paths: [String]) {
        let rows = IndexSet(paths.compactMap { p in
            findItem(p).map { outlineView.row(forItem: $0) }
        }.filter { $0 >= 0 })
        if rows != outlineView.selectedRowIndexes {
            outlineView.selectRowIndexes(rows, byExtendingSelection: false)
        }
    }

    // MARK: - Sorting

    private func sort(_ items: inout [RemoteItem]) {
        let d = outlineView.sortDescriptors.first ?? NSSortDescriptor(key: "name", ascending: true)
        let key = d.key ?? "name"
        items.sort { a, b in
            var r: ComparisonResult
            switch key {
            case "size":
                let sa = knownSize(a) ?? -1, sb = knownSize(b) ?? -1
                r = sa == sb ? .orderedSame : (sa < sb ? .orderedAscending : .orderedDescending)
            case "date":
                let da = a.modTime ?? .distantPast, db = b.modTime ?? .distantPast
                r = da.compare(db)
            case "kind":
                r = FileTypeInfo.kind(name: a.name, isDir: a.isDir)
                    .localizedStandardCompare(FileTypeInfo.kind(name: b.name, isDir: b.isDir))
            default:
                r = a.name.localizedStandardCompare(b.name)
            }
            if r == .orderedSame { r = a.name.localizedStandardCompare(b.name) }
            return d.ascending ? r == .orderedAscending : r == .orderedDescending
        }
    }

    /// Of a folder, if it was calculated.
    private func knownSize(_ item: RemoteItem) -> Int64? {
        item.isDir ? FolderSizes.shared.size(of: item.path)?.bytes : item.size
    }

    private func folderSizesChanged() {
        if outlineView.sortDescriptors.first?.key == "size" {
            resortAll(root)
            applyFilters()
        } else {
            let col = outlineView.column(withIdentifier: Column.size)
            if col >= 0 { outlineView.reloadData(forRowIndexes: IndexSet(0..<outlineView.numberOfRows), columnIndexes: [col]) }
        }
        updateStatus()
    }

    private func resortAll(_ item: RemoteItem) {
        guard var kids = item.children else { return }
        sort(&kids)
        item.children = kids
        kids.forEach(resortAll)
    }

    // MARK: - Selection & status

    var selectedItems: [RemoteItem] {
        outlineView.selectedRowIndexes.compactMap { outlineView.item(atRow: $0) as? RemoteItem }
    }

    /// Drops items whose ancestor is also in the list (so a folder and its contents aren't processed twice).
    private func topLevel(_ items: [RemoteItem]) -> [RemoteItem] {
        let dirs = items.filter(\.isDir).map(\.path)
        return items.filter { item in
            !dirs.contains { $0 != item.path && RemotePath.isWithin(item.path, $0) }
        }
    }

    /// The folder new items go into: the selected folder, the selected file's folder, or the root.
    private var targetFolder: RemoteItem {
        guard selectedItems.count == 1, let item = selectedItems.first else { return root }
        if item.isDir { return item }
        return item.parent ?? root
    }

    private func updateStatus() {
        let sel = selectedItems
        selectionCount = sel.count
        isFolderSelected = sel.count == 1 && sel[0].isDir
        guard app.isConnected else { statusText = ""; return }
        if !query.isEmpty && sel.isEmpty {
            statusText = "\(matchCount) match\(matchCount == 1 ? "" : "es") for “\(query)” in opened folders"
            return
        }
        switch sel.count {
        case 0:
            let n = root.shown?.count ?? 0
            statusText = "\(n) item\(n == 1 ? "" : "s") in \(app.settings.url)"
        case 1:
            let item = sel[0]
            var parts = [item.name, FileTypeInfo.kind(name: item.name, isDir: item.isDir)]
            if item.isDir {
                if let c = item.shown?.count { parts.append("\(c) item\(c == 1 ? "" : "s")") }
                if let s = FolderSizes.shared.size(of: item.path) { parts.append("\(Fmt.bytes(s.bytes)) in \(s.files.formatted()) file\(s.files == 1 ? "" : "s")") }
            } else {
                parts.append(Fmt.bytes(item.size))
            }
            if let d = item.modTime { parts.append("Modified " + Fmt.date.string(from: d)) }
            statusText = parts.joined(separator: "  ·  ")
        default:
            let files = sel.filter { !$0.isDir }
            let total = files.reduce(Int64(0)) { $0 + max(0, $1.size) }
            var s = "\(sel.count) items selected"
            if !files.isEmpty { s += "  ·  \(Fmt.bytes(total)) in \(files.count) file\(files.count == 1 ? "" : "s")" }
            statusText = s
        }
    }

    // MARK: - Actions

    @objc private func doubleClicked(_ sender: Any?) {
        let row = outlineView.clickedRow
        guard row >= 0, let item = outlineView.item(atRow: row) as? RemoteItem else { return }
        if item.isDir {
            if outlineView.isItemExpanded(item) { outlineView.collapseItem(item) } else { outlineView.expandItem(item) }
        } else {
            download([item], to: app.downloadFolder)
        }
    }

    /// Folders toggle open; files download to the download folder.
    func openSelection() {
        let items = selectedItems
        let dirs = items.filter(\.isDir)
        dirs.forEach { outlineView.expandItem($0) }
        let files = items.filter { !$0.isDir }
        if !files.isEmpty { download(files, to: app.downloadFolder) }
    }

    func downloadSelection() { download(topLevel(selectedItems), to: app.downloadFolder) }

    func downloadSelectionTo() { chooseFolderAndDownload(topLevel(selectedItems)) }

    func deleteSelection() { delete(topLevel(selectedItems)) }

    func chooseAndUpload() { chooseAndUpload(into: targetFolder) }

    func beginRename() {
        guard selectedItems.count == 1, let item = selectedItems.first else { return }
        beginRename(item)
    }

    private func beginRename(_ item: RemoteItem) {
        guard changesAllowed() else { return }
        let row = outlineView.row(forItem: item)
        guard row >= 0 else { return }
        outlineView.scrollRowToVisible(row)
        let col = outlineView.column(withIdentifier: Column.name)
        outlineView.editColumn(col, row: row, with: nil, select: false)
        guard let cell = outlineView.view(atColumn: col, row: row, makeIfNecessary: false) as? NSTableCellView,
              let tf = cell.textField else { return }
        if outlineView.window?.firstResponder !== tf.currentEditor() {
            outlineView.window?.makeFirstResponder(tf)
        }
        // Select the name without its extension, like Finder.
        let base = item.isDir ? item.name : (item.name as NSString).deletingPathExtension
        tf.currentEditor()?.selectedRange = NSRange(location: 0, length: (base as NSString).length)
    }

    func newFolder() {
        guard app.isConnected, let client = app.client, changesAllowed() else { return }
        endSearch()
        let parent = targetFolder
        Task {
            if parent.children == nil { await load(parent) }
            let names = Set((parent.children ?? []).map(\.name))
            var name = "untitled folder"
            var n = 2
            while names.contains(name) { name = "untitled folder \(n)"; n += 1 }
            let path = RemotePath.join(parent.path, name)
            do {
                try await client.call("operations/mkdir", ["fs": RemotePath.rootFs, "remote": path])
            } catch {
                showError("Could not create folder", error)
                return
            }
            if !parent.isRoot { outlineView.expandItem(parent) }
            await load(parent)
            if let item = findItem(path) {
                let row = outlineView.row(forItem: item)
                if row >= 0 {
                    outlineView.selectRowIndexes([row], byExtendingSelection: false)
                    beginRename(item)
                }
            }
        }
    }

    func copyPath(_ item: RemoteItem) {
        let encoded = item.path.split(separator: "/").map {
            String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0)
        }.joined(separator: "/")
        copyToPasteboard(app.settings.url + "/" + encoded)
    }

    // MARK: - Public links (Synology Drive)

    /// What the link symbol shows: nil for none (not shared, or hidden in the View menu).
    private func sharedMark(_ item: RemoteItem) -> Bool? {
        showsLinkSymbols ? SynologySharing.shared.sharedState(of: item.path) : nil
    }

    /// The shared items or the View menu's option changed: shows or hides the link symbols.
    func updateSharedMarks() {
        let col = outlineView.column(withIdentifier: Column.name)
        guard col >= 0 else { return }
        outlineView.enumerateAvailableRowViews { rowView, row in
            if let cell = rowView.view(atColumn: col) as? NameCellView, let item = self.outlineView.item(atRow: row) as? RemoteItem {
                cell.setShared(self.sharedMark(item), target: self, action: #selector(self.linkSymbolClicked(_:)))
            }
        }
    }

    @objc private func linkSymbolClicked(_ sender: NSButton) {
        let row = outlineView.row(for: sender)
        if row >= 0, let item = outlineView.item(atRow: row) as? RemoteItem { copyPublicLink(item) }
    }

    /// Copies the link as it is on the NAS right now, and shows a checkmark in the list.
    private func copyPublicLink(_ item: RemoteItem) {
        let sharing = SynologySharing.shared
        Task {
            do {
                let drivePath = try sharing.drivePath(for: item.path)
                guard let link = try await whileLoading({ try await sharing.existingLink(drivePath) }) else {
                    throw DSMError.message("It no longer has a public link. To make a new one, choose “Share…”.")
                }
                copyToPasteboard(link.url)
                let row = outlineView.row(forItem: item), col = outlineView.column(withIdentifier: Column.name)
                if row >= 0, col >= 0 {
                    (outlineView.view(atColumn: col, row: row, makeIfNecessary: false) as? NameCellView)?.showCopied()
                }
                // Not silently if the link wouldn't work for others.
                if Self.isPrivate(link), await present(linkAlert(link, name: item.name, isNew: false, copied: true)) == .alertThirdButtonReturn {
                    try await stopSharing(link, item, drivePath)
                }
            } catch is CancellationError {
                // The 2-factor code prompt was cancelled.
            } catch {
                showShareError("Could not copy the public link to “\(item.name)”", error)
            }
        }
    }

    private func stopSharing(_ link: DriveLink, _ item: RemoteItem, _ drivePath: String) async throws {
        let path = RemotePath.display(item.path)
        try await whileLoading { try await SynologySharing.shared.removeLink(link, drivePath) }
        AppLog.shared.add(.info, .app, "Removed the public link to \(path)")
    }

    private static func isPrivate(_ link: DriveLink) -> Bool {
        URLComponents(string: link.url)?.host.map(SynologyAddress.isPrivate(host:)) ?? false
    }

    /// If the item has to be set up in DSM first, the message has a button that opens DSM.
    private func showShareError(_ title: String, _ error: Error) {
        let dsm = (error as? DSMError)?.unknownItem == true ? SynologySharing.shared.dsmURL : nil
        showError(title, error, open: dsm.map { ("Open DSM in Browser", $0) })
    }

    func shareSelection() {
        guard selectedItems.count == 1, let item = selectedItems.first else { return }
        sharePublicLink(item)
    }

    /// Shows the item's public link, making one first (after confirming) if it has none.
    /// Works in read-only mode too: the files themselves don't change.
    private func sharePublicLink(_ item: RemoteItem) {
        let sharing = SynologySharing.shared
        let name = item.name, path = RemotePath.display(item.path), isDir = item.isDir
        Task {
            do {
                let drivePath = try sharing.drivePath(for: item.path)
                var link = try await whileLoading { try await sharing.existingLink(drivePath) }
                let isNew = link == nil
                if isNew {
                    let ask = NSAlert()
                    ask.messageText = "Share “\(name)” with a public link?"
                    ask.informativeText = "Anyone who has the link can view and download \(isDir ? "everything in this folder" : "this file"), without logging in. You can stop sharing at any time."
                    ask.addButton(withTitle: "Create Link")
                    ask.addButton(withTitle: "Cancel")
                    guard await present(ask) == .alertFirstButtonReturn else { return }
                    link = try await whileLoading { try await sharing.createLink(drivePath) }
                    AppLog.shared.add(.info, .app, "Created a public link to \(path)")
                }
                guard let link else { return }
                if isNew { copyToPasteboard(link.url) }

                switch await present(linkAlert(link, name: name, isNew: isNew)) {
                case .alertFirstButtonReturn:
                    copyToPasteboard(link.url)
                case .alertThirdButtonReturn:
                    try await stopSharing(link, item, drivePath)
                default: break
                }
            } catch is CancellationError {
                // The 2-factor code prompt was cancelled.
            } catch {
                showShareError("Could not share “\(name)”", error)
            }
        }
    }

    private func linkAlert(_ link: DriveLink, name: String, isNew: Bool, copied: Bool = false) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = isNew ? "“\(name)” is now shared" : "“\(name)” is shared with a public link"
        var info = [isNew || copied ? "The link has been copied." : nil,
                    ["editor", "organizer"].contains(link.role) ? "Anyone who has the link can also edit it." : nil,
                    link.hasPassword ? "The link is protected with a password." : nil,
                    link.expires.map { "The link \($0 < Date() ? "expired" : "expires"): \(Fmt.date.string(from: $0))." }]
            .compactMap { $0 }.joined(separator: " ")
        if Self.isPrivate(link) {
            alert.alertStyle = .warning
            info += (info.isEmpty ? "" : "\n\n") + "This link only works in your own network or VPN, because it uses the server’s private address. Set the public address of your NAS in Settings → Sharing."
        }
        alert.informativeText = info
        let field = NSTextField(string: link.url)
        field.isEditable = false
        field.isSelectable = true
        field.lineBreakMode = .byTruncatingMiddle
        field.usesSingleLineMode = true
        field.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Copy Link")
        alert.addButton(withTitle: "Done").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Stop Sharing").hasDestructiveAction = true
        return alert
    }

    private func whileLoading<T>(_ work: () async throws -> T) async throws -> T {
        loadingCount += 1
        defer { loadingCount -= 1 }
        return try await work()
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: - Opening files

    /// Opens files in the favourite app (VLC unless changed in Settings). The app gets a stream URL
    /// from rclone's local HTTP server, so videos play and seek without downloading first. The
    /// Transfers window shows the stream, and can end or reset it.
    /// If Settings says "system default app", this downloads and opens instead.
    func openInFavoriteApp(_ items: [RemoteItem]) {
        let files = items.filter { !$0.isDir }
        guard !files.isEmpty else { return }
        if OpenWith.usesSystemDefault {
            openWithDefaultApp(files)
            return
        }
        guard let appURL = OpenWith.appURL else {
            let alert = NSAlert()
            alert.messageText = "VLC is not installed"
            alert.informativeText = "Install VLC media player from videolan.org, or choose another app in Settings → Browser."
            alert.addButton(withTitle: "Open videolan.org")
            alert.addButton(withTitle: "Cancel")
            Task {
                if await present(alert) == .alertFirstButtonReturn {
                    NSWorkspace.shared.open(URL(string: "https://www.videolan.org/vlc/")!)
                }
            }
            return
        }
        Task {
            do {
                try await TransferManager.shared.stream(files.map(\.path), in: appURL)
            } catch {
                showError("Could not open in \(OpenWith.displayName(of: appURL))", error)
            }
        }
    }

    /// Downloads each file to a temporary folder, then opens it with the app macOS uses for its type.
    /// (Most apps can't open a stream URL.) Changes made in that app are not sent back to the server.
    func openWithDefaultApp(_ items: [RemoteItem]) {
        for f in items where !f.isDir {
            let dir = OpenWith.tempFolder.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent(f.name)
            TransferManager.shared.startFileDownload(remotePath: f.path, to: dest) { ok, _ in
                if ok { NSWorkspace.shared.open(dest) }
            }
        }
    }

    /// Space: previews the selected file (the last clicked one, if several are selected).
    func previewSelection() {
        PreviewController.shared.toggle(previewFile, from: .browser, list: outlineView)
    }

    private var previewFile: PreviewFile? {
        guard let i = outlineView.item(atRow: outlineView.selectedRow) as? RemoteItem else { return nil }
        return PreviewFile(path: i.path, name: i.name, isDir: i.isDir, size: i.size, modTime: i.modTime)
    }

    // MARK: - Transfers

    private func chooseAndUpload(into folder: RemoteItem) {
        guard app.isConnected else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = LocalFiles.followsLinks
        panel.prompt = "Upload"
        panel.message = "Choose files or folders to upload to \(RemotePath.display(folder.path))"
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard resp == .OK else { return }
            self?.upload(LocalFiles.chosen(panel), to: folder.path)
        }
        if let w = outlineView.window { panel.beginSheetModal(for: w, completionHandler: handler) } else { handler(panel.runModal()) }
    }

    private func chooseFolderAndDownload(_ items: [RemoteItem]) {
        guard !items.isEmpty else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = app.downloadFolder
        panel.prompt = "Download Here"
        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard resp == .OK, let url = panel.url else { return }
            self?.download(items, to: url)
        }
        if let w = outlineView.window { panel.beginSheetModal(for: w, completionHandler: handler) } else { handler(panel.runModal()) }
    }

    /// What to do with a folder that's on this Mac already. Nothing is ever deleted.
    enum ExistingFolder {
        /// Only add the files that aren't there yet.
        case merge
        /// Also overwrite the others.
        case replace
        case keepBoth
    }

    private func localFolder(_ name: String, in folder: URL) -> URL? {
        var dir: ObjCBool = false
        let url = folder.appendingPathComponent(name)
        if !LocalFiles.followsLinks && LocalFiles.isLink(url) { return nil }
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) && dir.boolValue ? url : nil
    }

    /// Nil: stop.
    private func askAboutExisting(_ name: String, in folder: URL, several: Bool) async -> (choice: ExistingFolder, forAll: Bool)? {
        let alert = NSAlert()
        alert.messageText = "A folder named “\(name)” already exists in “\(folder.lastPathComponent)” on this Mac."
        alert.informativeText = "Merge copies only the files that aren’t there yet, and then checks that all of them are there. Replace also overwrites the files that are there. Keep Both downloads it as a new folder. Nothing is deleted."
        for title in ["Merge", "Replace", "Keep Both", "Stop"] { alert.addButton(withTitle: title) }
        if several {
            alert.showsSuppressionButton = true
            alert.suppressionButton?.title = "Apply to all"
        }
        let choice: ExistingFolder
        switch await present(alert) {
        case .alertFirstButtonReturn: choice = .merge
        case .alertSecondButtonReturn: choice = .replace
        case .alertThirdButtonReturn: choice = .keepBoth
        default: return nil
        }
        return (choice, alert.suppressionButton?.state == .on)
    }

    /// Downloads items into a local folder, picking "name 2" etc. instead of overwriting. Folders that
    /// are there already can be merged or replaced.
    func download(_ items: [RemoteItem], to folder: URL) {
        func existing(_ item: RemoteItem) -> URL? { item.isDir ? localFolder(item.name, in: folder) : nil }
        Task {
            let conflicts = items.filter { existing($0) != nil }
            var forAll: ExistingFolder?
            var choices: [Data: ExistingFolder] = [:]
            for item in conflicts {
                var choice = forAll
                if choice == nil {
                    guard let answer = await askAboutExisting(item.name, in: folder, several: conflicts.count > 1) else { return }
                    choice = answer.choice
                    if answer.forAll { forAll = choice }
                }
                choices[Spelling.id(item.path)] = choice
            }
            // (Of two folders with the same name, only the first one goes into the one that's there.)
            var used: Set<String> = []
            for item in items {
                if let choice = choices[Spelling.id(item.path)], choice != .keepBoth, let dest = existing(item),
                   used.insert(dest.path.lowercased()).inserted {
                    startDownload(path: item.path, isDir: true, to: dest, existing: choice, completion: nil)
                } else {
                    let dest = LocalFiles.uniqueURL(in: folder, name: item.name) { TransferManager.shared.isTaken($0, by: item.path) }
                    startDownload(path: item.path, isDir: item.isDir, to: dest, completion: nil)
                }
            }
        }
    }

    /// Something was dragged out of the window, e.g. to Finder, which wants it at `url`. If the name is taken
    /// there, Finder has picked another one already, like "name 2".
    fileprivate func downloadDragged(path: String, name: String, isDir: Bool, drag: DragOut, to url: URL,
                                     completion: @escaping (Error?) -> Void) {
        func start() {
            var called = false
            startDownload(path: path, isDir: isDir, to: url) { ok, message in
                guard !called else { return }
                called = true
                completion(ok ? nil : RcError(message: message ?? "Download failed."))
            }
        }
        let nothing = CocoaError(.userCancelled)        // Finder needn't wait: nothing comes to `url`
        let folder = url.deletingLastPathComponent()
        guard !drag.isStopped else { return completion(nothing) }
        guard isDir, url.lastPathComponent != name, let there = localFolder(name, in: folder) else { return start() }
        // One question at a time.
        let previous = asking
        asking = Task {
            await previous?.value
            if drag.choice == nil && !drag.isStopped {
                NSApp.activate(ignoringOtherApps: true)
                let answer = await askAboutExisting(name, in: folder, several: drag.folders > 1)
                if answer == nil { drag.isStopped = true }
                if let answer, !answer.forAll { return go(answer.choice) }
                drag.choice = answer?.choice
            }
            go(drag.isStopped ? nil : drag.choice)
        }
        func go(_ choice: ExistingFolder?) {
            if choice == .keepBoth { return start() }
            completion(nothing)
            if let choice { startDownload(path: path, isDir: true, to: there, existing: choice, completion: nil) }
        }
    }

    /// Downloads one remote item to exactly `dest` (file or folder URL).
    /// Files stream through rclone's local HTTP server so an interrupted download can continue
    /// byte by byte; folders use an rclone sync job (a resumed job skips finished files).
    func startDownload(path: String, isDir: Bool, to dest: URL, existing: ExistingFolder? = nil, completion: ((Bool, String?) -> Void)?) {
        guard isDir else {
            TransferManager.shared.startFileDownload(remotePath: path, to: dest, onFinish: completion)
            return
        }
        try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        var params: [String: Any] = ["srcFs": RemotePath.fs(path), "dstFs": dest.path, "createEmptySrcDirs": true]
        if let existing {
            params["_config"] = [existing == .merge ? "IgnoreExisting" : "IgnoreTimes": true]
            // rclone doesn't see what's behind symbolic links on this Mac, and would write through them.
            params["_filter"] = LocalLinks.filter(for: dest)
        }
        TransferManager.shared.startJob(kind: .download, name: RemotePath.name(path), isFolder: true,
                                        source: RemotePath.display(path),
                                        destination: (dest.path as NSString).abbreviatingWithTildeInPath,
                                        localURL: dest, method: "sync/copy",
                                        params: params,
                                        copies: .init(original: .server(path), copy: .mac(dest)), onFinish: completion)
    }

    /// Uploads local files/folders into a remote folder, asking before replacing existing items.
    /// In read-only mode it asks before any upload, and only adds: existing items are never replaced.
    func upload(_ urls: [URL], to dirPath: String) {
        guard !urls.isEmpty else { return }
        /// Uploads only `rest`, if the user agrees.
        func leaveOut(_ left: [URL], _ rest: [URL], _ title: String, _ text: String) {
            let alert = NSAlert()
            alert.messageText = title
            alert.informativeText = text + "\n\n"
                + left.prefix(6).map { "• " + ($0.path as NSString).abbreviatingWithTildeInPath }.joined(separator: "\n")
                + (left.count > 6 ? "\n• … and \(left.count - 6) more" : "")
            if !rest.isEmpty {
                alert.addButton(withTitle: "Upload the Others")
                alert.addButton(withTitle: "Cancel")
            }
            Task { if await present(alert) == .alertFirstButtonReturn { upload(rest, to: dirPath) } }
        }
        if !LocalFiles.followsLinks {
            let links = urls.filter(LocalFiles.isLink)
            guard links.isEmpty else {
                leaveOut(links, urls.filter { !links.contains($0) }, "Symbolic links aren’t uploaded",
                         "Following them is turned off in Settings → Transfers. These won’t be uploaded:")
                return
            }
        }
        // From different folders on this Mac: one would replace the other.
        var names: Set<String> = []
        let first = urls.filter { names.insert($0.lastPathComponent).inserted }
        guard first.count == urls.count else {
            leaveOut(urls.filter { !first.contains($0) }, first, "Some items have the same name",
                     "Only the first one of each name will be uploaded. These won’t:")
            return
        }
        Task {
            /// What a link points to. (rclone doesn't follow links to files.)
            func followed(_ url: URL) -> URL { LocalFiles.isLink(url) ? url.resolvingSymlinksInPath() : url }
            func isFolder(_ url: URL) -> Bool { (try? followed(url).resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false }
            let allowed: [Data: UploadPlace]
            if readOnly {
                guard let new = await confirmReadOnlyUpload(urls.map(\.lastPathComponent), to: dirPath) else { return }
                allowed = Dictionary(new.map { (Spelling.id($0), UploadPlace(name: Spelling.new($0, among: new))) }, uniquingKeysWith: { a, _ in a })
            } else {
                guard let a = await resolveConflicts(urls.map { ($0.lastPathComponent, isFolder($0)) }, in: dirPath, canMerge: true, standardNames: true) else { return }
                allowed = a
            }
            for url in urls {
                guard let place = allowed[Spelling.id(url.lastPathComponent)] else { continue }
                let isDir = isFolder(url), source = followed(url)
                let dest = RemotePath.join(dirPath, place.name)
                let method: String
                var params: [String: Any]
                if isDir {
                    method = "sync/copy"
                    params = ["srcFs": source.path, "dstFs": RemotePath.fs(dest), "createEmptySrcDirs": true,
                              "_filter": ["ExcludeRule": [".DS_Store", "._*"]]]
                } else {
                    method = "operations/copyfile"
                    params = ["srcFs": source.deletingLastPathComponent().path, "srcRemote": source.lastPathComponent,
                              "dstFs": RemotePath.rootFs, "dstRemote": dest]
                }
                params["_config"] = place.config
                TransferManager.shared.startJob(kind: .upload, name: url.lastPathComponent, isFolder: isDir,
                                             source: (url.path as NSString).abbreviatingWithTildeInPath,
                                             destination: RemotePath.display(dirPath),
                                             method: method, params: params, copies: .init(original: .mac(source), copy: .server(dest))) { [weak self] _, _ in
                    self?.refresh(path: dirPath)
                    self?.refresh(path: dest, subfolders: true)
                }
            }
        }
    }

    /// Moves or copies remote items into another remote folder (server-side when the server supports it).
    func transferRemote(_ items: [(path: String, isDir: Bool)], to dirPath: String, copy: Bool) {
        var items = items.filter { RemotePath.parent($0.path) != dirPath }
        guard !items.isEmpty, changesAllowed() else { return }
        Task {
            // From different folders: one would replace the other.
            var names: Set<Data> = [], left: [String] = []
            items = items.filter { item in
                let isFirst = names.insert(Spelling.id(RemotePath.name(item.path))).inserted
                if !isFirst { left.append(RemotePath.display(item.path)) }
                return isFirst
            }
            if !left.isEmpty {
                let alert = NSAlert()
                alert.messageText = "Some items have the same name"
                alert.informativeText = "Only the first one of each name will be \(copy ? "copied" : "moved"). These won’t:\n\n"
                    + left.prefix(6).map { "• " + $0 }.joined(separator: "\n") + (left.count > 6 ? "\n• … and \(left.count - 6) more" : "")
                alert.addButton(withTitle: copy ? "Copy the Others" : "Move the Others")
                alert.addButton(withTitle: "Cancel")
                guard await present(alert) == .alertFirstButtonReturn else { return }
            }
            guard let allowed = await resolveConflicts(items.map { (RemotePath.name($0.path), $0.isDir) }, in: dirPath, canMerge: copy) else { return }
            for item in items {
                guard let place = allowed[Spelling.id(RemotePath.name(item.path))] else { continue }
                moveOrCopy(path: item.path, isDir: item.isDir, to: RemotePath.join(dirPath, place.name), copy: copy, config: place.config)
            }
        }
    }

    private func moveOrCopy(path: String, isDir: Bool, to dest: String, copy: Bool, config: [String: Any]? = nil) {
        let method: String
        var params: [String: Any]
        if isDir {
            method = copy ? "sync/copy" : "sync/move"
            params = ["srcFs": RemotePath.fs(path), "dstFs": RemotePath.fs(dest), "createEmptySrcDirs": true]
            if !copy { params["deleteEmptySrcDirs"] = true }
        } else {
            method = copy ? "operations/copyfile" : "operations/movefile"
            params = ["srcFs": RemotePath.rootFs, "srcRemote": path, "dstFs": RemotePath.rootFs, "dstRemote": dest]
        }
        params["_config"] = config
        let srcDir = RemotePath.parent(path), dstDir = RemotePath.parent(dest)
        TransferManager.shared.startJob(kind: copy ? .copy : .move, name: RemotePath.name(path), isFolder: isDir,
                                     source: RemotePath.display(path), destination: RemotePath.display(dest),
                                     method: method, params: params,
                                     copies: copy ? .init(original: .server(path), copy: .server(dest)) : nil) { [weak self] ok, _ in
            if ok && isDir && !copy {
                HiddenItems.moved(path, to: dest)
                FolderSizes.shared.moved(path, to: dest)
            }
            self?.refresh(path: srcDir)
            if dstDir != srcDir { self?.refresh(path: dstDir) }
            if isDir { self?.refresh(path: dest, subfolders: true) }
        }
    }

    private func rename(_ item: RemoteItem, to newName: String) {
        guard changesAllowed() else {
            outlineView.reloadItem(item)        // put the old name back in the list
            return
        }
        guard let client = app.client else { return }
        let folder = RemotePath.parent(item.path)
        Task {
            do {
                // Always ask the server: the list on screen may be out of date, and the other item would be overwritten.
                let list = try await client.call("operations/list", ["fs": RemotePath.rootFs, "remote": folder])["list"] as? [[String: Any]] ?? []
                guard !list.contains(where: { ($0["Name"] as? String).map { $0 == newName && !Spelling.same($0, item.name) } ?? false }) else {
                    throw RcError(message: "Another item has that name now. Please choose a different one.")
                }
                moveOrCopy(path: item.path, isDir: item.isDir, to: RemotePath.join(folder, Spelling.standard(newName)), copy: false)
            } catch {
                showError("Could not rename “\(item.name)”", error)
                refresh(path: folder)
            }
        }
    }

    private func delete(_ items: [RemoteItem]) {
        guard !items.isEmpty, let client = app.client, changesAllowed() else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = items.count == 1
            ? "Delete “\(items[0].name)” from the server?"
            : "Delete \(items.count) items from the server?"
        alert.informativeText = "This can’t be undone." + (items.contains(where: \.isDir) ? " Folders are deleted with all their contents." : "")
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        Task {
            guard await present(alert) == .alertFirstButtonReturn else { return }
            var parents = Set<String>()
            loadingCount += 1
            for item in items {
                do {
                    if item.isDir {
                        try await client.call("operations/purge", ["fs": RemotePath.rootFs, "remote": item.path])
                        HiddenItems.deleted(item.path)
                        FolderSizes.shared.deleted(item.path)
                    } else {
                        try await client.call("operations/deletefile", ["fs": RemotePath.rootFs, "remote": item.path])
                    }
                } catch {
                    showError("Could not delete “\(item.name)”", error)
                }
                parents.insert(RemotePath.parent(item.path))
            }
            loadingCount -= 1
            FolderSizes.shared.touched(items.map(\.path))
            parents.forEach { refresh(path: $0) }
        }
    }

    // MARK: - Read-only mode

    var readOnly: Bool { UserDefaults.standard.bool(forKey: PrefKey.readOnly) }

    /// Read-only mode blocks every change except adding files (see `upload`). Beeps if it's on.
    private func changesAllowed() -> Bool {
        if readOnly { NSSound.beep() }
        return !readOnly
    }

    /// Names in the list can be edited (to rename) only when read-only mode is off.
    private func updateNameEditing() {
        namesEditable = !readOnly
        let col = outlineView.column(withIdentifier: Column.name)
        guard col >= 0 else { return }
        outlineView.enumerateAvailableRowViews { rowView, _ in
            if let tf = (rowView.view(atColumn: col) as? NSTableCellView)?.textField { self.setEditable(tf) }
        }
    }

    private func setEditable(_ nameField: NSTextField) {
        nameField.isSelectable = namesEditable      // first: turning this off also turns off editing
        nameField.isEditable = namesEditable
    }

    /// Read-only mode: asks before adding files. Items that already exist on the server are left out,
    /// so nothing is replaced. Returns the names to upload, or nil for none. Cancel is the default
    /// button, so pressing Return or Esc never writes.
    private func confirmReadOnlyUpload(_ names: [String], to dirPath: String) async -> [String]? {
        guard let client = app.client else { return nil }
        // Always ask the server: the list on screen may be out of date.
        let existing: Set<String>
        do {
            let r = try await client.call("operations/list", ["fs": RemotePath.rootFs, "remote": dirPath])
            existing = Set((r["list"] as? [[String: Any]] ?? []).compactMap { $0["Name"] as? String })
        } catch {
            showError("Could not check what’s already in the folder", error)
            return nil
        }
        let new = names.filter { !existing.contains($0) }
        let skipped = names.filter(existing.contains)

        func list(_ names: [String]) -> String {
            let more = names.count > 6 ? "\n• … and \(names.count - 6) more" : ""
            return names.prefix(6).map { "• \($0)" }.joined(separator: "\n") + more
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.icon = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: "Read-only")
        let note = "\n\nRead-only mode is on (Settings → Browser)."
        guard !new.isEmpty else {
            alert.messageText = "Nothing to upload"
            alert.informativeText = "Already in \(folderLabel(dirPath)), and read-only mode doesn’t replace existing items:\n\n\(list(skipped))" + note
            _ = await present(alert)
            return nil
        }
        alert.messageText = "Read-only mode: add \(new.count == 1 ? "this item" : "these \(new.count) items") to the server?"
        alert.informativeText = "Upload to \(folderLabel(dirPath)):\n\n\(list(new))"
            + (skipped.isEmpty ? "" : "\n\nAlready there, so not uploaded:\n\n\(list(skipped))") + note
        alert.addButton(withTitle: "Cancel")                    // default (Return)
        alert.addButton(withTitle: "Upload")
        return await present(alert) == .alertSecondButtonReturn ? new : nil
    }

    private func folderLabel(_ dirPath: String) -> String {
        dirPath.isEmpty ? "the top folder" : "“\(RemotePath.display(dirPath))”"
    }

    // MARK: - Conflicts & alerts

    /// The names in a folder on the server, and whether they are folders.
    private func existingItems(in dirPath: String) async -> [String: [(name: String, isDir: Bool)]] {
        var found: [(name: String, isDir: Bool)] = []
        // Always ask the server: the list on screen may be out of date.
        if let client = app.client,
           let r = try? await client.call("operations/list", ["fs": RemotePath.rootFs, "remote": dirPath]),
           let list = r["list"] as? [[String: Any]] {
            found = list.compactMap { e in (e["Name"] as? String).map { ($0, e["IsDir"] as? Bool ?? false) } }
        } else if let kids = findItem(dirPath)?.children {
            found = kids.map { ($0.name, $0.isDir) }
        }
        return Dictionary(grouping: found, by: \.name)      // (more than one, if names look the same)
    }

    /// What to do with an item that is copied into a folder on the server.
    private struct UploadPlace {
        /// As it's written on the server, if it's there already: "ä" can be stored in two ways, and a
        /// folder with the other one would be a second folder.
        var name: String
        /// Only add the files that aren't there yet.
        var merge = false
        /// Overwrite what's there.
        var replace = false

        /// (rclone would skip files that have the same size, and when moving, delete the original.)
        var config: [String: Any]? { merge ? ["IgnoreExisting": true] : replace ? ["IgnoreTimes": true] : nil }
    }

    /// Asks what to do with names that already exist. Returns the items to go ahead with, or nil to stop.
    private func resolveConflicts(_ items: [(name: String, isDir: Bool)], in dirPath: String, canMerge: Bool,
                                  standardNames: Bool = false) async -> [Data: UploadPlace]? {
        enum Choice { case merge, replace, skip, stop }
        let existing = await existingItems(in: dirPath)
        var seen: Set<Data> = []
        let items = items.filter { seen.insert(Spelling.id($0.name)).inserted }
        func newName(_ name: String) -> String { standardNames ? Spelling.new(name, among: items.map(\.name)) : name }
        /// What an item would replace.
        func existingItem(_ item: (name: String, isDir: Bool)) -> (name: String, isDir: Bool)? {
            let alike = existing[item.name] ?? [], new = newName(item.name)
            let exact = alike.first { Spelling.same($0.name, new) }
            // (If both ways of writing "ä" are copied at once, they stay two items.)
            return exact ?? (items.filter { $0.name == item.name }.count > 1 ? nil : alike.first)
        }
        let conflicts = items.filter { existingItem($0) != nil }
        var allowed: [Data: UploadPlace] = [:]
        for item in items where existingItem(item) == nil {
            allowed[Spelling.id(item.name)] = UploadPlace(name: newName(item.name))
        }
        // (Separate, so that replacing all files doesn't replace folders that should be merged.)
        var forFolders: Choice?, forOthers: Choice?
        let folderName = dirPath.isEmpty ? "the server’s top folder" : "“\(RemotePath.name(dirPath))”"
        for item in conflicts {
            let there = existingItem(item)!
            let merges = canMerge && item.isDir && there.isDir
            var choice = merges ? forFolders : forOthers
            if choice == nil {
                let alert = NSAlert()
                alert.messageText = "\(merges ? "A folder" : "An item") named “\(item.name)” already exists in \(folderName)."
                alert.informativeText = merges
                    ? "Merge copies only the files that aren’t there yet, and then checks that all of them are there. Replace also overwrites the files that are there. Nothing is deleted."
                    : "Replacing it overwrites the existing file. Folders are merged, replacing files with the same name."
                let buttons: [(String, Choice)] = (merges ? [("Merge", .merge)] : []) + [("Replace", .replace), ("Skip", .skip), ("Stop", .stop)]
                for b in buttons { alert.addButton(withTitle: b.0) }
                if conflicts.count > 1 {
                    alert.showsSuppressionButton = true
                    alert.suppressionButton?.title = "Apply to all"
                }
                let i = await present(alert).rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                choice = buttons.indices.contains(i) ? buttons[i].1 : .stop
                if alert.suppressionButton?.state == .on {
                    if merges { forFolders = choice } else { forOthers = choice }
                    if choice != .merge {
                        forFolders = forFolders ?? choice
                        forOthers = forOthers ?? choice
                    }
                }
            }
            switch choice {
            case .merge: allowed[Spelling.id(item.name)] = UploadPlace(name: there.name, merge: true)
            case .replace: allowed[Spelling.id(item.name)] = UploadPlace(name: there.name, replace: true)
            case .skip: continue
            default: return nil
            }
        }
        return allowed
    }

    private func present(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        if let w = outlineView.window, w.attachedSheet == nil {
            return await alert.beginSheetModal(for: w)
        }
        return alert.runModal()
    }

    /// `open`: a button that opens a web page.
    private func showError(_ title: String, _ error: Error, open: (title: String, url: URL)? = nil) {
        AppLog.shared.add(.error, .app, "\(title): \(error.localizedDescription)")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = AppModel.describe(error)
        if let open {
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: open.title)
        }
        Task {
            if await present(alert) == .alertSecondButtonReturn, let open { NSWorkspace.shared.open(open.url) }
        }
    }

    // MARK: - Context menu actions

    @objc private func menuDownload(_ sender: Any?) { download(topLevel(contextItems), to: app.downloadFolder) }
    @objc private func menuDownloadTo(_ sender: Any?) { chooseFolderAndDownload(topLevel(contextItems)) }
    @objc private func menuCompare(_ sender: Any?) { if let i = contextItems.first { CompareWindow.open(i) } }
    @objc private func menuFolderSize(_ sender: Any?) { FolderSizes.shared.calculate(contextItems.map(\.path)) }
    @objc private func menuStopFolderSize(_ sender: Any?) { FolderSizes.shared.stop(contextItems.map(\.path)) }
    @objc private func menuDelete(_ sender: Any?) { delete(topLevel(contextItems)) }
    @objc private func menuRename(_ sender: Any?) { if let i = contextItems.first { beginRename(i) } }
    @objc private func menuCopyPath(_ sender: Any?) { if let i = contextItems.first { copyPath(i) } }
    @objc private func menuCopyPublicLink(_ sender: Any?) { if let i = contextItems.first { copyPublicLink(i) } }
    @objc private func menuShareLink(_ sender: Any?) { if let i = contextItems.first { sharePublicLink(i) } }
    @objc private func menuHide(_ sender: Any?) { HiddenItems.setHidden(true, contextItems.map(\.path)) }
    @objc private func menuUnhide(_ sender: Any?) { HiddenItems.setHidden(false, contextItems.map(\.path)) }
    @objc private func menuNewFolder(_ sender: Any?) {
        if let i = contextItems.first {
            outlineView.selectRowIndexes([outlineView.row(forItem: i)], byExtendingSelection: false)
        }
        newFolder()
    }
    @objc private func menuUpload(_ sender: Any?) {
        let folder: RemoteItem
        if contextItems.count == 1, let i = contextItems.first { folder = i.isDir ? i : (i.parent ?? root) } else { folder = root }
        chooseAndUpload(into: folder)
    }
    @objc private func menuOpenInFavorite(_ sender: Any?) { openInFavoriteApp(contextItems) }
    @objc private func menuOpenWithDefault(_ sender: Any?) { openWithDefaultApp(contextItems) }
}

// MARK: - NSMenuDelegate

extension BrowserController: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard app.isConnected else { return }
        let clicked = outlineView.clickedRow
        if clicked >= 0, let item = outlineView.item(atRow: clicked) as? RemoteItem {
            contextItems = outlineView.selectedRowIndexes.contains(clicked) ? selectedItems : [item]
        } else {
            contextItems = []
        }

        // An item without an action is grayed out.
        func add(_ title: String, _ action: Selector, symbol: String? = nil, enabled: Bool = true) {
            let mi = NSMenuItem(title: title, action: enabled ? action : nil, keyEquivalent: "")
            mi.target = self
            if let symbol { mi.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            menu.addItem(mi)
        }

        if !contextItems.isEmpty {
            if contextItems.contains(where: { !$0.isDir }) {
                if !OpenWith.usesSystemDefault {
                    add("Open in \(OpenWith.appName)", #selector(menuOpenInFavorite(_:)), symbol: "play.rectangle")
                }
                add("Open with Default App", #selector(menuOpenWithDefault(_:)), symbol: "arrow.up.forward.app")
                menu.addItem(.separator())
            }
            add("Download", #selector(menuDownload(_:)), symbol: "arrow.down.circle")
            add("Download To…", #selector(menuDownloadTo(_:)), symbol: "folder")
            if contextItems.count == 1 {
                add("Compare & Verify…", #selector(menuCompare(_:)), symbol: "arrow.left.arrow.right")
            }
            if contextItems.allSatisfy(\.isDir) {
                let sizes = FolderSizes.shared, s = contextItems.count == 1 ? "" : "s"
                if contextItems.allSatisfy({ sizes.isCalculating($0.path) }) {
                    add("Stop Calculating Size\(s)", #selector(menuStopFolderSize(_:)), symbol: "stop.circle")
                } else {
                    add((contextItems.allSatisfy { sizes.size(of: $0.path) != nil } ? "Update" : "Get") + " Folder Size\(s)",
                        #selector(menuFolderSize(_:)), symbol: "sum")
                }
            }
            menu.addItem(.separator())
            if contextItems.count == 1 {
                add("Copy Local Link", #selector(menuCopyPath(_:)), symbol: "link")
                if SynologySharing.shared.sharedState(of: contextItems[0].path) == true {
                    add("Copy Public Link", #selector(menuCopyPublicLink(_:)), symbol: "globe")
                }
                if SynologySharing.shared.isSynology {
                    add("Share…", #selector(menuShareLink(_:)), symbol: "person.crop.circle.badge.plus")
                }
                menu.addItem(.separator())
                add("Rename", #selector(menuRename(_:)), symbol: "pencil", enabled: !readOnly)
            }
            if contextItems.allSatisfy(\.isDir) {
                let folders = contextItems.count == 1 ? "Folder" : "\(contextItems.count) Folders"
                if contextItems.allSatisfy({ hidden.folders.contains($0.path) }) {
                    add("Unhide \(folders)", #selector(menuUnhide(_:)), symbol: "eye")
                } else {
                    add("Hide \(folders)", #selector(menuHide(_:)), symbol: "eye.slash")
                }
            }
            add(contextItems.count == 1 ? "Delete…" : "Delete \(contextItems.count) Items…",
                #selector(menuDelete(_:)), symbol: "trash", enabled: !readOnly)
            menu.addItem(.separator())
        }
        add("New Folder", #selector(menuNewFolder(_:)), symbol: "folder.badge.plus", enabled: !readOnly)
        add("Upload Files…", #selector(menuUpload(_:)), symbol: "arrow.up.circle")
    }
}

// MARK: - NSOutlineViewDataSource

extension BrowserController: NSOutlineViewDataSource {
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        ((item as? RemoteItem) ?? root).shown?.count ?? 0
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        ((item as? RemoteItem) ?? root).shown![index]
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        (item as? RemoteItem)?.isDir ?? false
    }

    func outlineView(_ outlineView: NSOutlineView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        resortAll(root)
        applyFilters()
    }

    // Drag source

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let item = item as? RemoteItem else { return nil }
        let type = FileTypeInfo.utType(name: item.name, isDir: item.isDir)
        let provider = RemoteFilePromiseProvider(fileType: type.identifier, delegate: self)
        provider.remotePath = item.path
        provider.itemName = item.name
        provider.isDir = item.isDir
        provider.drag = drag
        if item.isDir { drag.folders += 1 }
        return provider
    }

    func outlineView(_ outlineView: NSOutlineView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint,
                     forItems draggedItems: [Any]) {
        drag = DragOut()        // for the next one
    }

    // Drop target

    private func internalItems(_ info: NSDraggingInfo) -> [(path: String, isDir: Bool)]? {
        guard (info.draggingSource as AnyObject?) === outlineView else { return nil }
        let items = info.draggingPasteboard.pasteboardItems ?? []
        return items.compactMap { pi in
            guard let d = pi.propertyList(forType: .nasseRemoteItem) as? [String: Any],
                  let p = d["path"] as? String else { return nil }
            return (p, (d["dir"] as? Bool) ?? false)
        }
    }

    private func fileURLs(_ info: NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                            options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo,
                     proposedItem item: Any?, proposedChildIndex index: Int) -> NSDragOperation {
        guard app.isConnected else { return [] }

        // Always drop *onto* a folder: a file or the gap between rows means "into the enclosing folder".
        var target = item as? RemoteItem
        if let t = target, !t.isDir { target = t.parent }
        if let t = target, t.isRoot { target = nil }
        outlineView.setDropItem(target, dropChildIndex: NSOutlineViewDropOnItemIndex)
        let targetPath = target?.path ?? ""

        if let dragged = internalItems(info) {
            guard !dragged.isEmpty, !readOnly else { return [] }
            // Can't drop a folder into itself or its own subfolder.
            if dragged.contains(where: { $0.isDir && RemotePath.isWithin(targetPath, $0.path) }) { return [] }
            // Nothing to do if everything already lives in the target folder.
            if dragged.allSatisfy({ RemotePath.parent($0.path) == targetPath }) { return [] }
            return info.draggingSourceOperationMask.contains(.move) ? .move : .copy
        }
        return fileURLs(info).isEmpty ? [] : .copy
    }

    func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo,
                     item: Any?, childIndex index: Int) -> Bool {
        let targetPath = (item as? RemoteItem)?.path ?? ""
        if let dragged = internalItems(info) {
            let copy = !info.draggingSourceOperationMask.contains(.move)
            transferRemote(dragged, to: targetPath, copy: copy)
            return true
        }
        let urls = fileURLs(info)
        guard !urls.isEmpty else { return false }
        upload(urls, to: targetPath)
        return true
    }
}

// MARK: - NSOutlineViewDelegate

extension BrowserController: NSOutlineViewDelegate {
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let item = item as? RemoteItem, let id = tableColumn?.identifier else { return nil }
        let cell = (outlineView.makeView(withIdentifier: id, owner: self) as? NSTableCellView) ?? makeCell(id)
        let tf = cell.textField!
        cell.alphaValue = showsHidden && isHidden(item) ? 0.45 : 1
        switch id {
        case Column.name:
            tf.stringValue = item.name
            setEditable(tf)
            cell.imageView?.image = FileTypeInfo.icon(name: item.name, isDir: item.isDir)
            (cell as? NameCellView)?.setShared(sharedMark(item), target: self, action: #selector(linkSymbolClicked(_:)))
        case Column.date:
            tf.stringValue = item.modTime.map { Fmt.date.string(from: $0) } ?? "--"
        case Column.size:
            let known = item.isDir ? FolderSizes.shared.size(of: item.path) : nil
            tf.stringValue = item.isDir && FolderSizes.shared.isCalculating(item.path) ? "Calculating…"
                : knownSize(item).map(Fmt.bytes) ?? "--"
            cell.toolTip = known.map {
                "\($0.files.formatted()) file\($0.files == 1 ? "" : "s"), calculated \(Fmt.date.string(from: $0.date))"
                    + ($0.outdated ? ". Something changed since; it will be updated." : "")
            }
        case Column.kind:
            tf.stringValue = FileTypeInfo.kind(name: item.name, isDir: item.isDir)
        default:
            break
        }
        return cell
    }

    private func makeCell(_ id: NSUserInterfaceItemIdentifier) -> NSTableCellView {
        let cell = id == Column.name ? NameCellView() : NSTableCellView()
        cell.identifier = id
        let tf = NSTextField(labelWithString: "")
        tf.translatesAutoresizingMaskIntoConstraints = false
        tf.lineBreakMode = .byTruncatingMiddle
        tf.cell?.truncatesLastVisibleLine = true
        cell.addSubview(tf)
        cell.textField = tf

        if id == Column.name {
            tf.isEditable = true
            tf.delegate = self
            let iv = NSImageView()
            iv.translatesAutoresizingMaskIntoConstraints = false
            iv.imageScaling = .scaleProportionallyDown
            cell.addSubview(iv)
            cell.imageView = iv
            NSLayoutConstraint.activate([
                iv.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                iv.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                iv.widthAnchor.constraint(equalToConstant: 16),
                iv.heightAnchor.constraint(equalToConstant: 16),
                tf.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 5),
            ])
        } else {
            tf.textColor = .secondaryLabelColor
            tf.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2).isActive = true
            if id == Column.size { tf.alignment = .right }
        }
        let trailing = tf.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2)
        NSLayoutConstraint.activate([trailing, tf.centerYAnchor.constraint(equalTo: cell.centerYAnchor)])
        (cell as? NameCellView)?.nameTrailing = trailing
        return cell
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        guard let item = notification.userInfo?["NSObject"] as? RemoteItem else { return }
        if item.children == nil { Task { await load(item) } }
    }

    func outlineViewItemDidExpand(_ notification: Notification) {
        guard !suppressExpansionTracking, query.isEmpty else { return }
        (notification.userInfo?["NSObject"] as? RemoteItem)?.isExpanded = true
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        guard !suppressExpansionTracking, query.isEmpty else { return }
        (notification.userInfo?["NSObject"] as? RemoteItem)?.isExpanded = false
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        updateStatus()
        PreviewController.shared.selectionChanged(to: previewFile, in: .browser)
    }
}

// MARK: - Inline rename

extension BrowserController: NSTextFieldDelegate {
    private func item(for textField: NSTextField) -> RemoteItem? {
        let row = outlineView.row(for: textField)
        return row >= 0 ? outlineView.item(atRow: row) as? RemoteItem : nil
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)), let tf = control as? NSTextField, let item = item(for: tf) {
            tf.stringValue = item.name
            outlineView.window?.makeFirstResponder(outlineView)
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        guard let tf = obj.object as? NSTextField, let item = item(for: tf) else { return }
        let newName = tf.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, newName != item.name else {
            tf.stringValue = item.name
            return
        }
        if newName.contains("/") || newName == "." || newName == ".." {
            tf.stringValue = item.name
            showError("Invalid name", RcError(message: "Names can’t contain “/”."))
            return
        }
        if item.parent?.children?.contains(where: { $0 !== item && $0.name == newName }) == true {
            tf.stringValue = item.name
            showError("The name “\(newName)” is already taken", RcError(message: "Please choose a different name."))
            return
        }
        rename(item, to: newName)
    }
}

// MARK: - File promises (drag to Finder downloads the item)

extension BrowserController: NSFilePromiseProviderDelegate {
    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        (filePromiseProvider as? RemoteFilePromiseProvider)?.itemName ?? "Download"
    }

    nonisolated func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                                         completionHandler: @escaping (Error?) -> Void) {
        guard let p = filePromiseProvider as? RemoteFilePromiseProvider else {
            completionHandler(nil)
            return
        }
        let path = p.remotePath, name = p.itemName, isDir = p.isDir, drag = p.drag
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                BrowserController.shared.downloadDragged(path: path, name: name, isDir: isDir, drag: drag, to: url, completion: completionHandler)
            }
        }
    }
}
