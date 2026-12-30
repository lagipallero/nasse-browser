import AppKit
import SwiftUI

struct SearchResult: Identifiable {
    let path: String
    let name: String
    let isDir: Bool
    let size: Int64
    let modTime: Date?

    var id: String { path }
    var folder: String { RemotePath.display(RemotePath.parent(path)) }
    var sortDate: Date { modTime ?? .distantPast }
}

/// Searches the whole server by name. WebDAV has no server-side search, so this walks the folder
/// tree with rclone (several folders at a time) and streams matches in as they're found.
@MainActor
final class DeepSearch: ObservableObject {
    static let shared = DeepSearch()

    @Published private(set) var query = ""
    @Published private(set) var results: [SearchResult] = []
    @Published private(set) var isRunning = false
    @Published private(set) var foldersScanned = 0
    @Published private(set) var unreadableFolders = 0
    @Published private(set) var duration: TimeInterval?
    @Published private(set) var hitLimit = false

    static let resultLimit = 10_000
    private static let parallelListings = 8
    private var task: Task<Void, Never>?

    /// One directory entry, parsed inside the listing task (Sendable, unlike rclone's JSON).
    private struct Entry: Sendable {
        let name: String
        let isDir: Bool
        let size: Int64
        let modTime: Date?
    }

    func start(_ text: String) {
        stop()
        let q = text.trimmingCharacters(in: .whitespacesAndNewlines)
        query = q
        results = []
        foldersScanned = 0
        unreadableFolders = 0
        duration = nil
        hitLimit = false
        guard !q.isEmpty, let client = AppModel.shared.client, AppModel.shared.isConnected else { return }

        isRunning = true
        let started = Date()
        let hidden = HiddenItems.active
        let matcher = NameMatcher(q)

        task = Task { [weak self] in
            var pending: [String] = [""]
            var running = 0
            var buffer: [SearchResult] = []
            var lastFlush = Date()

            await withTaskGroup(of: (String, [Entry]?).self) { group in
                while !Task.isCancelled {
                    while running < Self.parallelListings, !pending.isEmpty {
                        let dir = pending.removeFirst()
                        running += 1
                        group.addTask {
                            guard let r = try? await client.call("operations/list", ["fs": RemotePath.rootFs, "remote": dir]),
                                  let list = r["list"] as? [[String: Any]] else { return (dir, nil) }
                            let entries = list.compactMap { e -> Entry? in
                                guard let name = e["Name"] as? String else { return nil }
                                let isDir = (e["IsDir"] as? Bool) ?? false
                                return Entry(name: name, isDir: isDir, size: isDir ? -1 : JSON.int64(e["Size"]),
                                             modTime: Fmt.parseDate(e["ModTime"] as? String))
                            }
                            return (dir, entries)
                        }
                    }
                    guard running > 0, let finished = await group.next() else { break }
                    let (dir, entries) = finished
                    running -= 1
                    guard let self, !Task.isCancelled else { break }

                    self.foldersScanned += 1
                    guard let entries else {
                        self.unreadableFolders += 1
                        continue
                    }
                    for e in entries {
                        let path = RemotePath.join(dir, e.name)
                        if hidden.contains(name: e.name, path: path, isDir: e.isDir) { continue }
                        if e.isDir { pending.append(path) }
                        if matcher.matches(e.name) {
                            buffer.append(SearchResult(path: path, name: e.name, isDir: e.isDir,
                                                       size: e.size, modTime: e.modTime))
                        }
                    }
                    // Publish in batches so the table doesn't redraw for every folder.
                    if Date().timeIntervalSince(lastFlush) > 0.3 {
                        self.results.append(contentsOf: buffer)
                        buffer.removeAll()
                        lastFlush = Date()
                    }
                    if self.results.count + buffer.count >= Self.resultLimit {
                        self.hitLimit = true
                        break
                    }
                }
                group.cancelAll()
            }
            guard let self else { return }
            self.results.append(contentsOf: buffer.prefix(max(0, Self.resultLimit - self.results.count)))
            self.duration = Date().timeIntervalSince(started)
            self.isRunning = false
            self.task = nil
        }
    }

    func stop() {
        guard let task else { return }
        task.cancel()
        self.task = nil
        isRunning = false
    }
}

struct DeepSearchView: View {
    @ObservedObject private var search = DeepSearch.shared
    @ObservedObject private var app = AppModel.shared
    @Environment(\.openWindow) private var openWindow
    @State private var text = ""
    @State private var selection: SearchResult.ID?
    @State private var sortOrder = [KeyPathComparator(\SearchResult.name, comparator: .localizedStandard)]
    @FocusState private var fieldFocused: Bool
    @AppStorage(PrefKey.deepSearchFolders) private var includeFolders = true
    @AppStorage(PrefKey.deepSearchFiles) private var includeFiles = true

    /// Results after the "Search folders / Search files" checkboxes (they filter live).
    private var visible: [SearchResult] {
        search.results.filter { $0.isDir ? includeFolders : includeFiles }
    }
    private var sorted: [SearchResult] { visible.sorted(using: sortOrder) }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Deep search: the whole server by name", text: $text)
                    .textFieldStyle(.roundedBorder)
                    .focused($fieldFocused)
                    .onSubmit(run)
                Toggle("Search folders", isOn: $includeFolders)
                    .toggleStyle(.checkbox)
                Toggle("Search files", isOn: $includeFiles)
                    .toggleStyle(.checkbox)
                if search.isRunning {
                    Button("Stop") { search.stop() }
                } else {
                    Button("Search", action: run)
                        .keyboardShortcut(.defaultAction)
                        .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty || !app.isConnected
                                  || (!includeFolders && !includeFiles))
                }
            }
            .padding(10)
            Divider()

            Table(sorted, selection: $selection, sortOrder: $sortOrder) {
                TableColumn("Name", value: \.name, comparator: .localizedStandard) { r in
                    HStack(spacing: 6) {
                        Image(nsImage: FileTypeInfo.icon(name: r.name, isDir: r.isDir))
                        Text(r.name).lineLimit(1).truncationMode(.middle)
                    }
                    .help(RemotePath.display(r.path))
                }
                .width(min: 160, ideal: 260)
                TableColumn("Folder", value: \.folder, comparator: .localizedStandard) { r in
                    Text(r.folder).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
                .width(min: 120, ideal: 240)
                TableColumn("Size", value: \.size) { r in
                    Text(r.isDir ? "--" : Fmt.bytes(r.size)).foregroundStyle(.secondary).monospacedDigit()
                }
                .width(min: 60, ideal: 80)
                TableColumn("Date Modified", value: \.sortDate) { r in
                    Text(r.modTime.map { Fmt.date.string(from: $0) } ?? "--").foregroundStyle(.secondary)
                }
                .width(min: 100, ideal: 160)
            }
            .contextMenu(forSelectionType: SearchResult.ID.self) { _ in
            } primaryAction: { ids in
                if let id = ids.first { reveal(id, activateBrowser: true) }
            }
            .onChange(of: selection) { _, id in
                if let id { reveal(id, activateBrowser: false) }
                PreviewController.shared.selectionChanged(to: previewFile(id), in: .deepSearch)
            }
            .onKeyPress(.space, phases: .down) { _ in
                let window = NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("search") == true }
                PreviewController.shared.toggle(previewFile(selection), from: .deepSearch, list: window?.firstResponder as? NSView)
                return .handled
            }
            .overlay {
                if !includeFolders && !includeFiles {
                    ContentUnavailableView("Nothing to Search For", systemImage: "checklist.unchecked",
                                           description: Text("Turn on “Search folders”, “Search files”, or both."))
                } else if visible.isEmpty && !search.isRunning && search.duration != nil {
                    ContentUnavailableView.search(text: search.query)
                }
            }

            Divider()
            HStack(spacing: 8) {
                if search.isRunning { ProgressView().controlSize(.small) }
                Text(statusText).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                if selection != nil {
                    Text("Click a result to show it in the browser; double-click to switch to it. Space previews a file.")
                        .foregroundStyle(.tertiary)
                }
            }
            .font(.callout)
            .padding(.horizontal, 10)
            .frame(height: 28)
        }
        .frame(minWidth: 560, minHeight: 300)
        .onAppear {
            text = search.query
            if text.isEmpty { fieldFocused = true }
        }
        .onChange(of: search.query) { _, q in text = q }
    }

    private var statusText: String {
        let n = visible.count
        let found = "\(n) result\(n == 1 ? "" : "s")"
        let folders = "\(search.foldersScanned) folder\(search.foldersScanned == 1 ? "" : "s")"
        var s: String
        if search.isRunning {
            s = "Searching… \(found) in \(folders)"
        } else if let d = search.duration {
            s = "\(found) in \(folders) · \(Fmt.durationFixed(d))"
            if search.hitLimit { s += " · stopped at \(DeepSearch.resultLimit) results" }
        } else if !search.query.isEmpty {
            s = "Stopped · \(found) in \(folders)"
        } else {
            s = "Searches every folder on the server. Hidden items are skipped, unless they’re shown (View → Show Hidden Items)."
        }
        if search.unreadableFolders > 0 { s += " · \(search.unreadableFolders) folders couldn’t be read" }
        return s
    }

    private func run() {
        let q = text.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        selection = nil
        search.start(q)
    }

    private func previewFile(_ id: SearchResult.ID?) -> PreviewFile? {
        guard let r = search.results.first(where: { $0.id == id }) else { return nil }
        return PreviewFile(path: r.path, name: r.name, isDir: r.isDir, size: r.size, modTime: r.modTime)
    }

    private func reveal(_ id: SearchResult.ID, activateBrowser: Bool) {
        if BrowserController.shared.outlineView.window?.isVisible != true {
            openWindow(id: "browser")
        }
        Task { await BrowserController.shared.reveal(path: id, activate: activateBrowser) }
    }
}

/// Deep Search name matching: "contains", ignoring case and accents. A space in the query
/// matches any one character, so "you can" finds "you can", "you.can" and "you_can".
struct NameMatcher: Sendable {
    private let plain: String
    private let pattern: NSRegularExpression?

    init(_ query: String) {
        let parts = query.split(whereSeparator: \.isWhitespace).map { Self.fold(String($0)) }
        plain = parts.joined()
        pattern = parts.count > 1
            ? try? NSRegularExpression(pattern: parts.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "."),
                                       options: [.dotMatchesLineSeparators])
            : nil
    }

    func matches(_ name: String) -> Bool {
        let n = Self.fold(name)
        guard let pattern else { return n.contains(plain) }
        return pattern.firstMatch(in: n, range: NSRange(n.startIndex..., in: n)) != nil
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}
