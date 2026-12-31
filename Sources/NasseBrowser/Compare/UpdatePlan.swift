import Foundation

/// What "All to server", "Sync Both" or "All to local" would copy. Nothing is ever deleted.
struct UpdatePlan {
    enum Direction: CaseIterable { case server, both, mac }

    let direction: Direction
    // Files and folders by their path inside the compared folder ("" is a compared file itself).
    private(set) var uploads: [String] = []
    private(set) var downloads: [String] = []
    /// Folders without files in them, which copying files doesn't create.
    private(set) var foldersOnServer: [String] = []
    private(set) var foldersOnMac: [String] = []
    private(set) var replacedOnServer: [String] = []
    private(set) var replacedOnMac: [String] = []
    private(set) var skipped = 0
    private(set) var bytes: Int64 = 0
    /// Files of the same size may differ, but it couldn't be told.
    private(set) var contentsUnknown = false
    /// Everything that is copied, and the folders it's in.
    private var touched: Set<String> = []
    /// Only this difference: a file, or a folder with all that's in it.
    private(set) var item: String?

    var files: Int { uploads.count + downloads.count }
    var isEmpty: Bool { files == 0 && foldersOnServer.isEmpty && foldersOnMac.isEmpty }
    var changesServer: Bool { !uploads.isEmpty || !foldersOnServer.isEmpty }

    init(_ direction: Direction, _ report: Comparison.Report) {
        self.direction = direction
        let server = report.onServer, mac = report.onMac

        for d in report.differences {
            switch d.kind {
            case .contents, .size:
                guard let s = server[d.path], let m = mac[d.path] else { continue }
                if Self.isUnlistable(d.path) || isBlocked(d.path) {
                    skipped += 1
                    continue
                }
                var toServer = direction == .server
                if direction == .both {
                    // The newer one wins. If the dates don't tell, neither does.
                    guard let a = s.modified, let b = m.modified, abs(a.timeIntervalSince(b)) > 2 else {
                        skipped += 1
                        continue
                    }
                    toServer = b > a
                }
                if toServer {
                    uploads.append(d.path)
                    replacedOnServer.append(d.path)
                } else {
                    downloads.append(d.path)
                    replacedOnMac.append(d.path)
                }
            case .kind, .unknown: skipped += 1
            case .onlyServer, .onlyMac: break
            }
        }

        /// In a place that's a file on one side and a folder on the other, or that couldn't be read:
        /// already counted above.
        func isBlocked(_ key: String) -> Bool {
            var k = key
            while true {
                if report.unreadable.contains(k) { return true }
                if let s = server[k], let m = mac[k], s.isDir != m.isDir { return true }
                if k.isEmpty { return false }
                k = RemotePath.parent(k)
            }
        }
        func missing(_ items: [String: Comparison.Item], in other: [String: Comparison.Item],
                     canAdd: (String) -> Bool) -> (files: [String], folders: [String]) {
            var files: [String] = [], folders: [String] = []
            for key in items.keys.sorted() where other[key] == nil && !isBlocked(key) {
                if Self.isUnlistable(key) || !canAdd(key) {
                    skipped += 1
                } else if items[key]!.isDir {
                    folders.append(key)
                } else {
                    files.append(key)
                }
            }
            var filled: Set<String> = []
            for f in files {
                var parent = RemotePath.parent(f)
                while !parent.isEmpty && filled.insert(parent).inserted { parent = RemotePath.parent(parent) }
            }
            return (files, folders.filter { !filled.contains($0) })
        }
        if direction != .mac {
            let m = missing(mac, in: server) { _ in true }
            uploads += m.files
            foldersOnServer = m.folders
        }
        if direction != .server {
            // On a Mac "Photo.JPG" usually is the same file as "photo.jpg": don't overwrite that one,
            // and don't look for a folder "Data" where there's a file or link "data".
            var taken = Set(mac.keys.map { $0.lowercased() } + report.links.map { $0.lowercased() })
            let notFolders = Set(mac.filter { !$0.value.isDir }.keys.map { $0.lowercased() } + report.links.map { $0.lowercased() })
            let m = missing(server, in: mac) { key in
                var parent = RemotePath.parent(key)
                while !parent.isEmpty {
                    if notFolders.contains(parent.lowercased()) { return false }
                    parent = RemotePath.parent(parent)
                }
                return taken.insert(key.lowercased()).inserted
            }
            downloads += m.files
            foldersOnMac = m.folders
        }
        contentsUnknown = (report.noChecksums != nil || !report.methods.contents) && report.files > 0
addUp(report)
    }

    /// Whether this copies the file, or anything in the folder.
    func includes(_ path: String) -> Bool { touched.contains(path) }

    /// The part of the plan for one difference.
    func only(_ path: String, _ report: Comparison.Report) -> UpdatePlan {
        func inside(_ keys: [String]) -> [String] { keys.filter { RemotePath.isWithin($0, path) } }
        var p = self
        p.item = path
        p.uploads = inside(uploads)
        p.downloads = inside(downloads)
        p.foldersOnServer = inside(foldersOnServer)
        p.foldersOnMac = inside(foldersOnMac)
        p.replacedOnServer = inside(replacedOnServer)
        p.replacedOnMac = inside(replacedOnMac)
        p.skipped = 0
        p.contentsUnknown = false
        p.addUp(report)
        return p
    }

    private mutating func addUp(_ report: Comparison.Report) {
        bytes = uploads.reduce(0) { $0 + (report.onMac[$1]?.size ?? 0) } + downloads.reduce(0) { $0 + (report.onServer[$1]?.size ?? 0) }
        touched = []
        for key in uploads + downloads + foldersOnServer + foldersOnMac {
            var k = key
            while touched.insert(k).inserted && !k.isEmpty { k = RemotePath.parent(k) }
        }
    }

    /// The list of files for rclone has one on each line: a line break in a name would make it two others.
    private static func isUnlistable(_ key: String) -> Bool { key.unicodeScalars.contains { $0 == "\n" || $0 == "\r" } }

    // MARK: Texts

    static func title(_ direction: Direction) -> String {
        switch direction {
        case .server: "All to server"
        case .both: "Sync Both"
        case .mac: "All to local"
        }
    }

    var question: String {
        if let item {
            let name = RemotePath.name(item)
            return direction == .server ? "Replace “\(name)” on the server?" : "Replace “\(name)” on this Mac?"
        }
        return switch direction {
        case .server: "Update the server from this Mac?"
        case .both: "Sync the server and this Mac?"
        case .mac: "Update this Mac from the server?"
        }
    }

    /// `name`: of a compared file.
    func explanation(name: String) -> String {
        func count(_ n: Int, _ what: String = "file") -> String { "\(n.formatted()) \(what)\(n == 1 ? "" : "s")" }
        func names(_ keys: [String]) -> String {
            let shown = keys.prefix(3).map { "“\($0.isEmpty ? name : $0)”" }.joined(separator: ", ")
            return keys.count > 3 ? "\(shown) and \((keys.count - 3).formatted()) more" : shown
        }
        var lines: [String] = []
        if !uploads.isEmpty { lines.append("Copies \(count(uploads.count)) to the server.") }
        if !downloads.isEmpty { lines.append("Copies \(count(downloads.count)) to this Mac.") }
        let folders = foldersOnServer.count + foldersOnMac.count
        if folders > 0 { lines.append("Creates \(count(folders, "empty folder")).") }
        if files > 0 { lines.append("In all \(Fmt.bytes(bytes)).") }
        var out = [lines.joined(separator: " ")]
        if !replacedOnServer.isEmpty { out.append("Replaces \(count(replacedOnServer.count)) on the server: \(names(replacedOnServer)).") }
        if !replacedOnMac.isEmpty { out.append("Replaces \(count(replacedOnMac.count)) on this Mac: \(names(replacedOnMac)).") }
        if !replacedOnServer.isEmpty || !replacedOnMac.isEmpty {
            if direction == .both {
                out.append("The newer version is kept. On the server, a file’s date is usually when it was uploaded, so check that these are right.")
            }
            out.append("nasse-browser can’t bring replaced versions back.")
        }
        if skipped > 0 {
            out.append("Skips \(count(skipped, "item")) that can’t be copied safely" + (direction == .both ? " or where the dates don’t tell which one is newer." : "."))
        }
        if contentsUnknown { out.append("Files that are on both sides and look the same aren’t copied: their contents weren’t compared.") }
        out.append("Nothing is deleted on either side.")
        return out.joined(separator: "\n\n")
    }
}
