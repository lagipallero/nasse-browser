import Foundation

/// Compares a file or folder on the server with one on this Mac: names, sizes, contents (MD5) and
/// modified dates.
@MainActor
final class Comparison: ObservableObject {
    /// One file or folder on either side.
    struct Item: Equatable, Sendable {
        var isDir: Bool
        var size: Int64
        var modified: Date?
        /// As it's written there; for the server a path from the server's root.
        var path: String
    }

    struct Difference: Identifiable, Sendable {
        enum Kind: Int, CaseIterable, Sendable {
            case contents, size, kind, onlyServer, onlyMac, unknown
        }
        let kind: Kind
        /// Inside the compared folder.
        let path: String
        let isDir: Bool
        let detail: String
        var id: String { "\(kind.rawValue)/\(path)" }
    }

    struct DateDifference: Identifiable, Sendable {
        let path: String
        let server: Date
        let mac: Date
        var id: String { path }
    }

    /// What is compared (Settings → Compare & Verify). Files in folders are always matched by name.
    struct Methods: Equatable, Sendable {
        /// Of the compared file or folder itself.
        var names = true
        var sizes = true
        var contents = true
        var dates = true

        static func current(isDir: Bool) -> Methods {
            let d = UserDefaults.standard
            return Methods(names: d.bool(forKey: isDir ? PrefKey.compareFolderNames : PrefKey.compareNames), sizes: d.bool(forKey: PrefKey.compareSizes),
                           contents: d.bool(forKey: PrefKey.compareContents), dates: d.bool(forKey: PrefKey.compareDates))
        }
    }

    struct Report {
        var methods = Methods()
        var differences: [Difference] = []
        /// These don't make the items different: most servers set the date when a file is uploaded.
        var dates: [DateDifference] = []
        /// The items themselves have different names.
        var nameDiffers = false
        /// Files that are on both sides.
        var files = 0
        var bytes: Int64 = 0
        /// Why the contents weren't compared.
        var noChecksums: String?
        /// Symbolic links on this Mac, which aren't followed.
        var links: Set<String> = []
        // For a single file:
        var server: Item?
        var mac: Item?
        var serverMD5: String?
        var macMD5: String?
        // Everything on each side, for updating:
        var onServer: [String: Item] = [:]
        var onMac: [String: Item] = [:]
        var unreadable: Set<String> = []

        enum Verdict { case same, different, unsure }
        var verdict: Verdict {
            if nameDiffers || differences.contains(where: { $0.kind != .unknown }) { return .different }
            let nothing = mac != nil && !methods.names && !methods.sizes && !methods.contents
            return noChecksums != nil || !differences.isEmpty || nothing ? .unsure : .same
        }
    }

    enum State {
        case waiting
        case listing
        case comparing
        case done(Report)
        case failed(String)
    }

    /// Copying one difference in the background.
    enum Fix: Equatable {
        case copying, done
        case failed(String)
    }

    let path: String
    let name: String
    let isDir: Bool
    /// Closes the window.
    var close: () -> Void = {}
    @Published private(set) var local: URL?
    @Published private(set) var state = State.waiting
    @Published private(set) var filesDone = 0
    @Published private(set) var filesTotal = 0
    @Published private(set) var bytesDone: Int64 = 0
    @Published private(set) var bytesTotal: Int64 = 0
    /// Why what was dropped can't be used, or why nothing was updated.
    @Published var problem: String?
    /// Files whose contents were compared: not read again after an update, unless they have changed.
    private var known: [String: (server: Item, mac: Item, same: Bool)] = [:]
    /// What the buttons would do with the current report.
    private(set) var plans: [UpdatePlan.Direction: UpdatePlan] = [:]
    /// By the path of the difference.
    @Published private(set) var fixes: [String: Fix] = [:]
    private var task: Task<Void, Never>?
    private var recheckTask: Task<Void, Never>?
    /// Changes when something else is compared, or the window closes.
    private var generation = 0
    /// The files that aren't done yet.
    private var reading: [String: (size: Int64, progress: CheckProgress)] = [:]
    private var comparingSince = Date()
    private var lastFraction = 0.0
    /// When a file was last done, and how much was done then.
    private var lastDone: (time: Date, done: Double)?

    init(path: String, name: String, isDir: Bool) {
        self.path = path
        self.name = name
        self.isDir = isDir
    }

    var isRunning: Bool {
        switch state {
        case .listing, .comparing: true
        default: false
        }
    }

    var isFixing: Bool { fixes.values.contains(.copying) }

    /// Returns false if they can't be compared with the item on the server.
    @discardableResult
    func use(_ urls: [URL]) -> Bool {
        let what = isDir ? "folder" : "file"
        guard urls.count == 1, let url = urls.first?.resolvingSymlinksInPath(), url.isFileURL else {
            problem = "Drag only one \(what) here."
            return false
        }
        var dir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) else {
            problem = "“\(url.lastPathComponent)” can’t be found."
            return false
        }
        guard dir.boolValue == isDir else {
            problem = "“\(url.lastPathComponent)” is a \(isDir ? "file" : "folder"). Drag a \(what) here."
            return false
        }
        problem = nil
        local = url
        known = [:]
        start()
        return true
    }

    func start() {
        guard let local else { return }
        task?.cancel()
        recheckTask?.cancel()
        generation += 1
        fixes = [:]
        filesDone = 0
        filesTotal = 0
        bytesDone = 0
        bytesTotal = 0
        reading = [:]
        lastFraction = 0
        lastDone = nil
        state = .listing
        AppLog.shared.add(.info, .app, "Comparing “\(RemotePath.display(path))” with “\(local.path)”")
        task = Task {
            do {
                let report = try await compare(with: local)
                guard !Task.isCancelled else { return }
                show(report)
                let result = switch report.verdict {
                case .same: "the same"
                case .different: "different"
                case .unsure: "nothing differs, but not everything could be compared"
                }
                let why = report.noChecksums ?? report.differences.first { $0.kind == .unknown }.map { "“\($0.path)”: \($0.detail)" }
                AppLog.shared.add(.info, .app, "Compared “\(RemotePath.display(path))” with “\(local.path)”: \(result)" + (why.map { " (\($0))" } ?? ""))
            } catch {
                guard !Task.isCancelled else { return }
                state = .failed(AppModel.describe(error))
                AppLog.shared.add(.warning, .app, "Can’t compare “\(RemotePath.display(path))”: \(error.localizedDescription)")
            }
        }
    }

    private func show(_ report: Report) {
        plans = Dictionary(uniqueKeysWithValues: UpdatePlan.Direction.allCases.map { ($0, UpdatePlan($0, report)) })
        state = .done(report)
    }

    func stop() {
        task?.cancel()
        if isRunning { state = .waiting }
    }

    /// The window has closed. What is being copied goes on in the Transfers window.
    func leave() {
        stop()
        recheckTask?.cancel()
        generation += 1
    }

    // MARK: Updating

    private struct Changed: LocalizedError {
        var errorDescription: String? { "Something changed after the comparison, so it wasn’t copied. This is a new comparison." }
    }

    /// Copies everything in the plan as transfers, and closes the window.
    func update(_ plan: UpdatePlan) {
        guard let local, case .done(let report) = state, !plan.isEmpty, !isFixing else { return }
        recheckTask?.cancel()
        problem = nil
        state = .listing
        task = Task {
            do {
                _ = try await begin(plan, local, report)
                state = .waiting
                close()
            } catch is Changed {
                guard !Task.isCancelled else { return }
                start()
                problem = Changed().localizedDescription
            } catch {
                guard !Task.isCancelled else { return }
                state = .failed(AppModel.describe(error))
                logProblem(error)
            }
        }
    }

    /// Copies one difference in the background; the window stays. When nothing is being copied any
    /// more, everything is compared again to see whether it worked.
    func fix(_ plan: UpdatePlan) {
        guard let local, case .done(let report) = state, let item = plan.item, !plan.isEmpty, fixes[item] != .copying else { return }
        recheckTask?.cancel()
        problem = nil
        fixes[item] = .copying
        let generation = generation
        // (Not cancelled when the window closes: this was asked for.)
        Task {
            var result: Fix? = .done
            do {
                let transfers = try await begin(plan, local, report, quietly: true)
                while transfers.contains(where: \.isActive) { try await Task.sleep(nanoseconds: 300_000_000) }
                for t in transfers {
                    if case .failed(let message) = t.status { result = .failed(message) }
                    if t.status == .cancelled { result = .failed("The copying was stopped.") }
                }
            } catch is Changed {
                result = nil
                if generation == self.generation { problem = Changed().localizedDescription }
            } catch {
                result = .failed(AppModel.describe(error))
                logProblem(error)
            }
            guard generation == self.generation else { return }
            fixes[item] = result
            if !isFixing { recheck(local) }
        }
    }

    /// Compares again without hiding the report. Files that were the same aren't read again.
    private func recheck(_ local: URL) {
        recheckTask = Task {
            guard let report = try? await compare(with: local, quietly: true), !Task.isCancelled, case .done = state else { return }
            fixes = fixes.filter { if case .failed = $0.value { true } else { false } }
            show(report)
        }
    }

    private func logProblem(_ error: Error) {
        AppLog.shared.add(.warning, .app, "Can’t update “\(RemotePath.display(path))” or its copy: \(error.localizedDescription)")
    }

    private func begin(_ plan: UpdatePlan, _ local: URL, _ report: Report, quietly: Bool = false) async throws -> [Transfer] {
        // The plan is as old as the comparison: don't replace anything that has changed since.
        let (server, _, here) = try await list(local)
        let unchanged = (plan.uploads + plan.downloads).allSatisfy {
            server[$0] == report.onServer[$0] && here.items[$0] == report.onMac[$0]
        }
        guard unchanged else { throw Changed() }
        if plan.changesServer && UserDefaults.standard.bool(forKey: PrefKey.readOnly) {
            throw RcError(message: "Read-only mode is on. Turn it off in Settings → Browser first.")
        }
        try await makeFolders(plan, local, report, server)
        try Task.checkCancellation()
        // (The copies can have the same size and date as what they replace.)
        for key in plan.uploads + plan.downloads { known[key] = nil }
        var transfers: [Transfer] = []
        if !plan.uploads.isEmpty { transfers += try copy(plan.uploads, toServer: true, local, report, quietly) }
        if !plan.downloads.isEmpty { transfers += try copy(plan.downloads, toServer: false, local, report, quietly) }
        return transfers
    }

    private func makeFolders(_ plan: UpdatePlan, _ local: URL, _ report: Report, _ onServer: [String: Item]) async throws {
        for folder in plan.foldersOnServer {
            guard let client = AppModel.shared.client else { throw RcError(message: "Not connected to the server.") }
            let new = Self.newPath(folder, Self.inside(local.path, report.onMac[folder]) ?? folder, in: path, onServer)
            _ = try await client.call("operations/mkdir", ["fs": RemotePath.rootFs, "remote": RemotePath.join(path, new)])
        }
        if !plan.foldersOnServer.isEmpty { BrowserController.shared.refreshAll() }
        for folder in plan.foldersOnMac {
            try FileManager.default.createDirectory(at: local.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
    }

    /// An item's path in the compared folder, as it's written there.
    private static func inside(_ root: String, _ item: Item?) -> String? {
        item.map { root.isEmpty ? $0.path : String($0.path.dropFirst(root.count + 1)) }
    }

    /// Where an item is copied to, in the compared folder: into the folders as they're written there, or
    /// there would be a second one that looks the same. What's new is written as in the source.
    /// `there`: what the other side has, in the folder `root`.
    private static func newPath(_ key: String, _ source: String, in root: String, _ there: [String: Item]) -> String {
        if key.isEmpty { return "" }
        if let path = inside(root, there[key]) { return path }
        return RemotePath.join(newPath(RemotePath.parent(key), RemotePath.parent(source), in: root, there), RemotePath.name(source))
    }

    /// Files that rclone can copy at once. It writes new files into folders named as in the source, so a folder
    /// with an "ä" that's written differently on the other side has to be copied by itself, from one to the other.
    struct Batch {
        /// The two folders in the compared ones; usually "", the compared folders themselves.
        var source = "", copy = ""
        /// In those folders: keys, and the names as they're written on both sides.
        var files: Set<String> = [], names: Set<Data> = []
    }

    static func batches(_ files: [String], from: (root: String, items: [String: Item]), to: (root: String, items: [String: Item])) -> [Batch] {
        var out: [[Data]: Batch] = [:]
        for key in files {
            let source = inside(from.root, from.items[key]) ?? key
            let copy = newPath(key, source, in: to.root, to.items)
            let a = source.split(separator: "/"), b = copy.split(separator: "/")
            // The deepest folder that's written differently. (As bytes: for Swift, both ways of writing "ä" are equal.)
            var n = min(a.count, b.count) - 1
            while n > 0, a[n - 1].utf8.elementsEqual(b[n - 1].utf8) { n -= 1 }
            let folders = (a[..<n].joined(separator: "/"), b[..<n].joined(separator: "/"))
            var batch = out[[Data(folders.0.utf8), Data(folders.1.utf8)]] ?? Batch(source: folders.0, copy: folders.1)
            batch.files.insert(key.split(separator: "/").dropFirst(n).joined(separator: "/"))
            // A file that's written differently is only found with both names.
            for path in [a, b] { batch.names.insert(Data(path[n...].joined(separator: "/").utf8)) }
            out[[Data(folders.0.utf8), Data(folders.1.utf8)]] = batch
        }
        return out.values.sorted { $0.copy < $1.copy }
    }

    /// Copies as normal transfers, so they can be seen, stopped and resumed like any other.
    private func copy(_ files: [String], toServer: Bool, _ local: URL, _ report: Report, _ quietly: Bool) throws -> [Transfer] {
        let manager = TransferManager.shared
        let mac = (local.path as NSString).abbreviatingWithTildeInPath
        // Files that differ can have the same size, and then rclone would skip them.
        let config = ["IgnoreTimes": true]
        // (Also if it stops halfway.)
        let refresh: (Bool, String?) -> Void = { _, _ in BrowserController.shared.refreshAll() }
        guard isDir else {
            if !toServer { return [manager.startFileDownload(remotePath: path, to: local, quietly: quietly)] }
            return [manager.startJob(kind: .upload, name: name, isFolder: false, source: mac,
                                    destination: RemotePath.display(RemotePath.parent(path)), method: "operations/copyfile",
                                    params: ["srcFs": local.deletingLastPathComponent().path, "srcRemote": local.lastPathComponent,
                                             "dstFs": RemotePath.rootFs, "dstRemote": path, "_config": config],
                                    copies: .init(original: .mac(local), copy: .server(path)), quietly: quietly, onFinish: refresh)]
        }
        let sides = (mac: (local.path, report.onMac), server: (path, report.onServer))
        let batches = Self.batches(files, from: toServer ? sides.mac : sides.server, to: toServer ? sides.server : sides.mac)
        return try batches.map { batch in
            let folders = (mac: toServer ? batch.source : batch.copy, server: toServer ? batch.copy : batch.source)
            let here = folders.mac.isEmpty ? local : local.appendingPathComponent(folders.mac)
            let there = folders.server.isEmpty ? path : RemotePath.join(path, folders.server)
            let places = (mac: Place.mac(here), server: Place.server(there))
            // Exactly these files.
            let list = FileManager.default.temporaryDirectory.appendingPathComponent("nasse-browser-files-\(UUID().uuidString).txt")
            try Data(batch.names.joined(separator: Data("\n".utf8))).write(to: list)      // stays, for Resume; macOS removes it later
            return manager.startJob(kind: toServer ? .upload : .download, name: batch.copy.isEmpty ? name : RemotePath.name(there), isFolder: true,
                                    source: toServer ? places.mac.display : places.server.display,
                                    destination: toServer ? RemotePath.display(RemotePath.parent(there)) : places.mac.display,
                                    localURL: toServer ? nil : here, method: "sync/copy",
                                    params: ["srcFs": toServer ? here.path : RemotePath.fs(there), "dstFs": toServer ? RemotePath.fs(there) : here.path,
                                             "_config": config, "_filter": ["FilesFromRaw": [list.path]]],
                                    copies: .init(original: toServer ? places.mac : places.server, copy: toServer ? places.server : places.mac,
                                                  only: batch.files),
                                    quietly: quietly, onFinish: toServer ? refresh : nil)
        }
    }

    // MARK: Progress

    struct Progress {
        /// Nil as long as it can't be told.
        var fraction: Double?
        var secondsLeft: Double?
        /// How far this Mac is with a single file (0...1).
        var mac: Double
        var elapsed: TimeInterval
        /// The file being compared. A few are at the same time: the one that began first.
        var file: String?
    }

    /// What a file takes besides reading it (requests to the server), as if it were that much larger.
    private static let extra = 6_000_000.0

    /// An estimate: the server only tells when it's done with a file, so how far it is comes from
    /// its speed with earlier files.
    func progress(at now: Date) -> Progress {
        let speed = CopyCheck.serverSpeed
        let elapsed = now.timeIntervalSince(comparingSince)
        let total = Double(bytesTotal) + Double(filesTotal) * Self.extra
        var done = Double(bytesDone) + Double(filesDone) * Self.extra
        var mac = 0.0
        var first: (file: String, since: Date)?
        for (key, (size, progress)) in reading {
            let (bytes, since) = progress.now
            guard let since else { continue }
            if first.map({ (since, key) < ($0.since, $0.file) }) ?? true { first = (key, since) }
            guard size > 0 else { continue }
            let here = min(1, Double(bytes) / Double(size))
            mac = max(mac, here)
            if let speed {
                let there = now.timeIntervalSince(since) * speed / (Double(size) + Self.extra)
                done += min(0.98, here, there) * (Double(size) + Self.extra)      // never complete before it is
            }
        }
        let file = isDir ? first?.file : name
        guard total > 0, done > 0 else { return Progress(fraction: nil, secondsLeft: nil, mac: mac, elapsed: elapsed, file: file) }
        lastFraction = max(lastFraction, min(1, done / total))        // never backwards
        var left: Double?
        if filesTotal == 1, let speed {
            left = total / speed - elapsed
        } else if let last = lastDone, elapsed > 2 {
            // Files finish several at a time: counts down from the last one instead of jumping about.
            let pace = last.done / max(0.1, last.time.timeIntervalSince(comparingSince))
            left = (total - last.done) / pace - now.timeIntervalSince(last.time)
        } else if elapsed > 2 {
            left = (total - done) / (done / elapsed)
        }
        // (Not above 0: it takes longer than expected, so there's nothing useful to say.)
        return Progress(fraction: lastFraction, secondsLeft: left.flatMap { $0 > 0 ? $0 : nil }, mac: mac, elapsed: elapsed, file: file)
    }

    // MARK: Comparing

    private func list(_ local: URL) async throws -> (server: [String: Item], twice: Set<String>, mac: MacList) {
        let isDir = isDir
        let listing = Task.detached { try Self.listMac(local, isDir: isDir) }
        async let there = listServer()
        let here = try await withTaskCancellationHandler { try await listing.value } onCancel: { listing.cancel() }
        let (server, twice) = try await there
        try Task.checkCancellation()
        return (server, twice, here)
    }

    /// `quietly`: without showing how far it is.
    private func compare(with local: URL, quietly: Bool = false) async throws -> Report {
        let (server, twice, listed) = try await list(local)
        var here = listed
        // (Links aren't followed, so what the server has there can't be compared.)
        // On a Mac, "Photos" and "photos" usually are the same.
        let links = Set(here.links.map { $0.lowercased() })
        for key in server.keys where links.contains(key.lowercased()) { here.unreadable[key] = "It’s a symbolic link on this Mac." }
        for key in twice { here.unreadable[key] = "The server has two items with this name. They look the same, but are stored differently." }

        var r = Report()
        let methods = Methods.current(isDir: isDir)
        r.methods = methods
        r.onServer = server
        r.onMac = here.items
        r.unreadable = Set(here.unreadable.keys)
        r.nameDiffers = methods.names && Self.key(name) != Self.key(local.lastPathComponent)
        r.links = here.links
        if !isDir {
            r.server = server[""]
            r.mac = here.items[""]
        }

        func differentContents(_ key: String) -> Difference {
            .init(kind: .contents, path: key, isDir: false, detail: "same size, but the MD5 checksums differ")
        }
        var same: [(key: String, server: Item, mac: Item)] = []
        for (key, s) in server {
            guard let m = here.items[key] else { continue }
            guard s.isDir == m.isDir else {
                r.differences.append(.init(kind: .kind, path: key, isDir: false,
                                           detail: s.isDir ? "folder on the server, file on this Mac" : "file on the server, folder on this Mac"))
                continue
            }
            if s.isDir { continue }
            r.files += 1
            r.bytes += m.size
            // (WebDAV has whole seconds, and some disks count in steps of two.)
            if methods.dates, let a = s.modified, let b = m.modified, abs(a.timeIntervalSince(b)) > 2 {
                r.dates.append(.init(path: key, server: a, mac: b))
            }
            if s.size != m.size {
                // (Then the contents differ too, without reading them.)
                guard methods.sizes || methods.contents else { continue }
                r.differences.append(.init(kind: methods.sizes ? .size : .contents, path: key, isDir: false,
                                           detail: "\(Self.size(s.size, m.size)) on the server, \(Self.size(m.size, s.size)) on this Mac"))
            } else if !methods.contents {
                continue
            } else if isDir, let k = known[key], k.server == s, k.mac == m {
                if !k.same { r.differences.append(differentContents(key)) }
            } else {
                same.append((key, s, m))
            }
        }
        r.differences += Self.only(.onlyServer, server, than: here.items, unreadable: here.unreadable)
        r.differences += Self.only(.onlyMac, here.items, than: server, unreadable: [:])
        for (key, reason) in here.unreadable {
            r.differences.append(.init(kind: .unknown, path: key, isDir: true, detail: reason))
        }

        // Only files of the same size need a closer look.
        same.sort { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
        let files = Dictionary(uniqueKeysWithValues: same.map { ($0.key, (size: $0.mac.size, progress: CheckProgress())) })
        if !quietly {
            filesTotal = same.count
            bytesTotal = same.reduce(0) { $0 + $1.mac.size }
            reading = files
            comparingSince = Date()
            state = .comparing
        }
        var offline = false
        await withTaskGroup(of: (String, Item, CopyCheck.Checksums).self) { group in
            var next = same.makeIterator()
            func add() {
                guard !Task.isCancelled, r.noChecksums == nil, !offline, let (key, s, m) = next.next() else { return }
                let progress = files[key]?.progress
                group.addTask {
                    (key, m, await CopyCheck.checksums(.mac(URL(fileURLWithPath: m.path)), .server(s.path), size: m.size, progress: progress))
                }
            }
            for _ in 0..<3 { add() }
            for await (key, m, result) in group {
                guard !Task.isCancelled else { break }
                switch result {
                case .both(let mac, let server):
                    if !isDir { (r.macMD5, r.serverMD5) = (mac, server) }
                    if mac != server { r.differences.append(differentContents(key)) }
                    if let s = r.onServer[key] { known[key] = (s, m, mac == server) }
                case .unknown(let reason):
                    r.differences.append(.init(kind: .unknown, path: key, isDir: false, detail: reason))
                case .unavailable(let reason):
                    if r.noChecksums == nil { r.noChecksums = reason }
                    group.cancelAll()
                case .offline: offline = true
                case .stopped: break
                }
                if !quietly {
                    reading[key] = nil
                    filesDone += 1
                    bytesDone += m.size
                    lastDone = (Date(), Double(bytesDone) + Double(filesDone) * Self.extra)
                }
                add()
            }
        }
        try Task.checkCancellation()
        if offline { throw RcError(message: "The connection to the server was lost.") }
        r.differences.sort {
            $0.kind != $1.kind ? $0.kind.rawValue < $1.kind.rawValue : $0.path.localizedStandardCompare($1.path) == .orderedAscending
        }
        r.dates.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return r
    }

    /// Items that the other side doesn't have. Of a folder that's missing altogether, only the folder.
    private static func only(_ kind: Difference.Kind, _ items: [String: Item], than other: [String: Item],
                             unreadable: [String: String]) -> [Difference] {
        let missing = items.filter { other[$0.key] == nil }
        func isInside(_ key: String, where matches: (String) -> Bool) -> Bool {
            var parent = RemotePath.parent(key)
            while !parent.isEmpty {
                if matches(parent) { return true }
                parent = RemotePath.parent(parent)
            }
            return unreadable[""] != nil
        }
        var filesInside: [String: Int] = [:]
        for (key, item) in missing where !item.isDir {
            var parent = RemotePath.parent(key)
            while !parent.isEmpty {
                filesInside[parent, default: 0] += 1
                parent = RemotePath.parent(parent)
            }
        }
        return missing.compactMap { key, item in
            // (Under a file/folder mix-up, or in a folder that can't be read, it's already reported.)
            if unreadable[key] != nil || isInside(key, where: { missing[$0] != nil || unreadable[$0] != nil || other[$0]?.isDir == false }) { return nil }
            let n = filesInside[key] ?? 0
            return .init(kind: kind, path: key, isDir: item.isDir,
                         detail: item.isDir ? (n == 0 ? "empty folder" : "folder with \(n) file\(n == 1 ? "" : "s")") : Fmt.bytes(item.size))
        }
    }

    /// "1.2 MB", or exact bytes if the rounded sizes would look the same.
    private static func size(_ n: Int64, _ other: Int64) -> String {
        Fmt.bytes(n) == Fmt.bytes(other) ? "\(n.formatted()) bytes" : Fmt.bytes(n)
    }

    // MARK: Listing

    /// "ä" can be written in two ways, which look the same.
    nonisolated private static func key(_ path: String) -> String { path.precomposedStringWithCanonicalMapping }

    /// What macOS and DSM add to folders by themselves.
    nonisolated private static func isIgnored(_ name: String) -> Bool {
        name == ".DS_Store" || name.hasPrefix("._") || name == "@eaDir"
    }

    /// By the path inside the compared folder; "" is a compared file itself.
    private func listServer() async throws -> (items: [String: Item], twice: Set<String>) {
        guard let client = AppModel.shared.client, AppModel.shared.isConnected else { throw RcError(message: "Not connected to the server.") }
        func item(_ e: [String: Any], _ path: String) -> Item {
            let dir = (e["IsDir"] as? Bool) ?? false
            return Item(isDir: dir, size: dir ? 0 : JSON.int64(e["Size"]), modified: Fmt.parseDate(e["ModTime"] as? String), path: path)
        }
        guard isDir else {
            let r = try await client.call("operations/stat", ["fs": RemotePath.rootFs, "remote": path])
            guard let e = r["item"] as? [String: Any] else { throw RcError(message: "“\(name)” isn’t on the server any more.") }
            return (["": item(e, path)], [])
        }
        let r = try await client.call("operations/list", ["fs": RemotePath.rootFs, "remote": path,
                                                          "opt": ["recurse": true, "noMimeType": true]])
        return Self.byKey((r["list"] as? [[String: Any]] ?? []).compactMap { e in (e["Path"] as? String).map { item(e, $0) } }, in: path)
    }

    /// `twice`: names that the server has in both ways of writing "ä".
    static func byKey(_ items: [Item], in path: String) -> (items: [String: Item], twice: Set<String>) {
        var out: [String: Item] = [:], twice: Set<String> = []
        for i in items {
            let inside = path.isEmpty ? i.path : String(i.path.dropFirst(path.count + 1))
            if inside.split(separator: "/").contains(where: { isIgnored(String($0)) }) { continue }
            if out.updateValue(i, forKey: key(inside)) != nil { twice.insert(key(inside)) }
        }
        return (out, twice)
    }

    private struct MacList: Sendable {
        var items: [String: Item] = [:]
        /// Folders that can't be read, and why.
        var unreadable: [String: String] = [:]
        var links: Set<String> = []
    }

    nonisolated private static func listMac(_ url: URL, isDir: Bool) throws -> MacList {
        let fm = FileManager.default
        var out = MacList()
        func item(_ path: String, _ a: [FileAttributeKey: Any]) -> Item {
            let dir = a[.type] as? FileAttributeType == .typeDirectory
            return Item(isDir: dir, size: dir ? 0 : (a[.size] as? NSNumber)?.int64Value ?? 0,
                        modified: a[.modificationDate] as? Date, path: path)
        }
        func list(_ folder: String, _ inside: String) throws {
            try Task.checkCancellation()
            let names: [String]
            do {
                names = try fm.contentsOfDirectory(atPath: folder)
            } catch {
                out.unreadable[key(inside)] = "This Mac can’t read the folder: \(error.localizedDescription)"
                return
            }
            for name in names where !isIgnored(name) {
                let path = folder + "/" + name
                guard let a = try? fm.attributesOfItem(atPath: path) else { continue }      // just deleted
                switch a[.type] as? FileAttributeType {
                case .typeSymbolicLink?: out.links.insert(key(RemotePath.join(inside, name)))
                case .typeDirectory?, .typeRegular?:
                    let i = item(path, a), at = RemotePath.join(inside, name)
                    out.items[key(at)] = i
                    if i.isDir { try list(path, at) }
                default: continue           // sockets and the like
                }
            }
        }
        if isDir {
            try list(url.path, "")
        } else {
            out.items[""] = item(url.path, try fm.attributesOfItem(atPath: url.path))
        }
        return out
    }
}
