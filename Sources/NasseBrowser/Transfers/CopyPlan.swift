import Foundation

/// "ä" can be stored in two ways that look the same: as one character, which is what Windows, Linux and
/// Synology's apps write, or as "a" and two dots, which is common on a Mac. Macs take them for the same
/// name, but on most servers they're two different ones. (Swift takes them for equal too: hence the bytes.)
enum Spelling {
    /// With one character, where there is one. New items on the server are always named so.
    static func standard(_ s: String) -> String { s.precomposedStringWithCanonicalMapping }

    /// How a new item is written on the server. `all`: the names that are copied at once. If two of them look
    /// the same, they stay two.
    static func new(_ name: String, among all: [String]) -> String {
        all.contains { $0 == name && !same($0, name) } ? name : standard(name)
    }

    static func same(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

    /// For sets and dictionaries that have to tell them apart.
    static func id(_ s: String) -> Data { Data(s.utf8) }

    static func isPlain(_ s: String) -> Bool { s.utf8.allSatisfy { $0 < 128 } }

    /// The ways a path can be written that a copy can have.
    static func variants(_ path: String) -> [String] {
        if isPlain(path) { return [path] }
        let folder = RemotePath.parent(path), name = RemotePath.name(path)
        var out: [String] = []
        for f in [folder, standard(folder)] {
            for n in [name, standard(name), name.decomposedStringWithCanonicalMapping] {
                let p = RemotePath.join(f, n)
                if !out.contains(where: { same($0, p) }) { out.append(p) }
            }
        }
        return out
    }
}

/// The names in a folder and its subfolders, exactly as they're stored.
struct NameTree: Sendable {
    /// By the folder's path (as bytes), and then by name: names that look the same are together.
    private var folders: [Data: [String: [String]]] = [:]
    /// Some folder has two names that look the same.
    private(set) var hasLookalikes = false

    init(_ paths: some Sequence<String>) {
        for path in paths {
            add(path)
        }
    }

    private mutating func add(_ path: String) {
        var path = path
        while !path.isEmpty {       // (also the folders it's in, if they aren't in the list)
            let folder = Data(RemotePath.parent(path).utf8), name = RemotePath.name(path)
            var names = folders[folder, default: [:]][name, default: []]
            guard !names.contains(where: { Spelling.same($0, name) }) else { return }
            names.append(name)
            if names.count > 1 {
                hasLookalikes = true
                // The standard one first. Otherwise always in the same order.
                names.sort { a, b in
                    let (x, y) = (Spelling.same(a, Spelling.standard(a)), Spelling.same(b, Spelling.standard(b)))
                    return x == y ? a.utf8.lexicographicallyPrecedes(b.utf8) : x
                }
            }
            folders[folder, default: [:]][name] = names
            path = RemotePath.parent(path)
        }
    }

    /// Those that look like `name`, the standard one first.
    func named(_ name: String, in folder: String) -> [String] { folders[Data(folder.utf8)]?[name] ?? [] }

    /// How a path is written here. What isn't here stays as it is.
    func resolve(_ path: String, preferStandard: Bool) -> String {
        path.split(separator: "/").reduce("") { folder, part in
            let name = String(part), there = named(name, in: folder)
            let first = preferStandard ? Spelling.standard(name) : name
            return RemotePath.join(folder, there.first { Spelling.same($0, first) } ?? there.first ?? name)
        }
    }
}

/// How a folder is copied, so that everything ends up in the folders that are there already.
///
/// rclone finds a folder that's written differently in the copy, but puts new files into one named as in the
/// source: on most servers a second folder, which looks the same. And if a folder has two such names, it
/// copies only one of them, without a word. So these parts are copied by themselves, from one folder to the other.
struct CopyPlan: Sendable {
    struct Item: Sendable {
        let path: String
        let isDir: Bool
    }

    /// One run of rclone. The paths are in the copied folder, as they're written on each side.
    struct Part: Sendable {
        var source = "", copy = ""
        /// The folder may not be there yet. (rclone makes it only when there's something to put in.)
        var isNew = false
        /// Not these, inside this part: other parts have them. Folders end with "/".
        var excluded: [String] = []
        /// Only these files, inside this part.
        var only: [String] = []
        /// Only the files that this file lists.
        var list: String?
    }

    /// The last one is the folder itself: when moving, it's removed when it's empty.
    var parts = [Part()]
    /// Write new names in the standard way.
    var standardNames = false
    /// The source has names that look the same. All of them are copied, except to a Mac:
    var hasLookalikes = false
    /// ...where only one of them can be.
    var leftOut: [String] = []

    /// - Parameters:
    ///   - source: everything in the folder.
    ///   - there: what the copy has already: at least the folders.
    ///   - toMac: "ä" is the same there in both ways.
    static func make(source: [Item], there: NameTree, standardNames: Bool, toMac: Bool) -> CopyPlan {
        let names = NameTree(source.map(\.path))
        var plan = CopyPlan(standardNames: standardNames && !names.hasLookalikes, hasLookalikes: names.hasLookalikes)
        var parts = [Part()], later: [[Int]: Part] = [:]
        // By a folder's path in the source: where it's copied to, and in which part.
        var target = [Data(): ""], partOf = [Data(): 0]

        func exclude(_ path: String, _ part: Int, isDir: Bool) {
            parts[part].excluded.append(inside(parts[part].source, path) + (isDir ? "/" : ""))
        }
        func depth(_ s: String) -> Int { s.utf8.reduce(0) { $1 == UInt8(ascii: "/") ? $0 + 1 : $0 } }

        for folder in source.filter(\.isDir).map({ ($0.path, depth($0.path)) }).sorted(by: { $0.1 < $1.1 }).map(\.0) {
            let up = RemotePath.parent(folder), name = RemotePath.name(folder)
            guard let into = target[Data(up.utf8)], let part = partOf[Data(up.utf8)] else { continue }
            let alike = names.named(name, in: up), found = toMac ? [] : there.named(name, in: into)
            let new = plan.standardNames ? Spelling.standard(name) : name
            var actual = toMac ? alike[0] : found.first { Spelling.same($0, new) }
            if actual == nil {
                if alike.count == 1 {
                    actual = found.first
                } else if Spelling.same(name, alike[0]) {       // the others stay apart
                    actual = found.first { f in !alike.contains { Spelling.same($0, f) } }
                }
            }
            let to = RemotePath.join(into, actual ?? new)
            target[Data(folder.utf8)] = to
            // (All of those that look the same: rclone's filters are for both sides, so excluding just one
            // could hide the folder that is there.)
            let own = alike.count > 1 || found.count > 1 || actual.map { !Spelling.same($0, new) } ?? false
            if own {
                exclude(folder, part, isDir: true)
                partOf[Data(folder.utf8)] = parts.count
                parts.append(Part(source: folder, copy: to, isNew: toMac || actual == nil))
            } else {
                partOf[Data(folder.utf8)] = part
            }
        }

        if names.hasLookalikes {
            /// Among names that look the same: the one that is there, or the standard one, is first.
            func rank(_ file: String) -> Int {
                let up = RemotePath.parent(file), name = RemotePath.name(file)
                var alike = names.named(name, in: up)
                if toMac, alike.count > 1, let i = alike.firstIndex(where: { a in
                    there.named(name, in: there.resolve(target[Data(up.utf8)] ?? up, preferStandard: false)).contains { Spelling.same($0, a) }
                }) { alike.insert(alike.remove(at: i), at: 0) }
                return alike.firstIndex { Spelling.same($0, name) } ?? 0
            }
            var taken: Set<String> = []
            for (file, n) in source.filter({ !$0.isDir }).map({ ($0.path, rank($0.path)) }).sorted(by: { $0.1 < $1.1 }) {
                let up = RemotePath.parent(file)
                guard let part = partOf[Data(up.utf8)] else { continue }
                if toMac {
                    if !taken.insert(RemotePath.join(target[Data(up.utf8)] ?? up, RemotePath.name(file))).inserted {
                        exclude(file, part, isDir: false)
                        plan.leftOut.append(file)
                    }
                } else if n > 0 {
                    exclude(file, part, isDir: false)
                    later[[part, n], default: Part(source: parts[part].source, copy: parts[part].copy)].only.append(inside(parts[part].source, file))
                }
            }
        }
        plan.parts = Array(parts.dropFirst().reversed()) + later.sorted { $0.key.lexicographicallyPrecedes($1.key) }.map(\.value) + [parts[0]]
        return plan
    }

    /// (By bytes: `hasPrefix` would take both ways of writing "ä".)
    static func inside(_ folder: String, _ path: String) -> String {
        folder.isEmpty ? path : String(decoding: path.utf8.dropFirst(folder.utf8.count + 1), as: UTF8.self)
    }

    private static func contains(_ folder: String, _ path: String) -> Bool {
        folder.isEmpty || path.utf8.starts(with: (folder + "/").utf8)
    }

    /// The parameters of each run of rclone, made from those for the whole folder.
    /// `files`: only these.
    func runs(_ params: [String: Any], files: [String] = []) -> [(part: Part, params: [String: Any])] {
        func path(_ fs: Any?, _ inside: String) -> Any? {
            guard let fs = fs as? String, !inside.isEmpty else { return fs }
            return fs.hasSuffix(":") || fs.hasSuffix("/") ? fs + inside : fs + "/" + inside
        }
        let excluded = (params["_filter"] as? [String: [String]])?["ExcludeRule"] ?? []
        var left = files
        return parts.compactMap { part in
            // Rules that begin with "/" are for the whole folder.
            let root = part.copy.isEmpty ? "/" : CopyCheck.filterRule(for: part.copy) + "/"
            // (Behind a symbolic link that's left out.)
            if !part.copy.isEmpty, excluded.contains(where: { $0.hasPrefix("/") && $0.hasSuffix("/**") && root.hasPrefix($0.dropLast(2)) }) {
                return nil
            }
            var p = params
            p["srcFs"] = path(params["srcFs"], part.source)
            p["dstFs"] = path(params["dstFs"], part.copy)
            if !files.isEmpty {
                // (The deepest folders come first, and the whole one last.)
                func isMine(_ f: String) -> Bool {
                    guard Self.contains(part.source, f) else { return false }
                    let f = Self.inside(part.source, f)
                    return part.only.isEmpty ? !part.excluded.contains { Spelling.same($0, f) } : part.only.contains { Spelling.same($0, f) }
                }
                let mine = left.filter(isMine)
                guard !mine.isEmpty else { return nil }
                left.removeAll(where: isMine)
                p["_filter"] = ["IncludeRule": mine.map { Self.inside(part.source, $0) }
                    .flatMap { hasLookalikes ? [$0] : Spelling.variants($0) }.map(CopyCheck.filterRule)]
            } else if let list = part.list {
                p["_filter"] = ["FilesFromRaw": [list]]
            } else if !part.only.isEmpty {
                p["_filter"] = ["IncludeRule": part.only.map(CopyCheck.filterRule)]
                p["createEmptySrcDirs"] = nil
            } else {
                let rules = excluded.compactMap { r in
                    !r.hasPrefix("/") ? r : r.hasPrefix(root) ? "/" + r.dropFirst(root.count) : nil
                } + part.excluded.map { $0.hasSuffix("/") ? CopyCheck.filterRule(for: $0) + "**" : CopyCheck.filterRule(for: $0) }
                p["_filter"] = rules.isEmpty ? nil : ["ExcludeRule": rules]
            }
            return (part, p)
        }
    }
}
