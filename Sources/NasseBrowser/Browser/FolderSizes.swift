import Foundation

/// Sizes of folders on the server that were asked for ("Get Folder Size"). They are kept in a file on
/// this Mac, and calculated again after every transfer or change in the app that involves the folder.
/// (Changes that others make on the server aren't noticed.)
@MainActor
final class FolderSizes {
    static let shared = FolderSizes()

    struct Size: Codable, Equatable {
        var bytes: Int64
        var files: Int
        var date: Date
        /// Something changed since, and it hasn't been calculated again yet.
        var outdated = false
    }

    /// The sizes, or what is being calculated, changed.
    var onChange: () -> Void = {}
    /// A size that was asked for couldn't be calculated.
    var onProblem: (_ path: String, Error) -> Void = { _, _ in }

    /// By server, then by path.
    private var all: [String: [String: Size]] = [:]
    /// Still to do; the first one is being calculated.
    private var queue: [String] = []
    /// Those in the queue that the user asked for.
    private var asked: Set<String> = []
    private var changedMeanwhile = false
    private var stopped = false
    private var worker: Task<Void, Never>?
    private var updateTask: Task<Void, Never>?

    private var server: String { AppModel.shared.settings.username + "@" + AppModel.shared.settings.url }
    private var known: [String: Size] {
        get { all[server] ?? [:] }
        set { all[server] = newValue.isEmpty ? nil : newValue }
    }

    static let file: URL = {
        if let test = ProcessInfo.processInfo.environment["NASSE_SIZES_FILE"] { return URL(fileURLWithPath: test) }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("nasse-browser/folder-sizes.json")
    }()

    private init() {
        guard let data = try? Data(contentsOf: Self.file) else { return }
        do {
            all = try JSONDecoder().decode([String: [String: Size]].self, from: data)
        } catch {
            AppLog.shared.add(.warning, .app, "The saved folder sizes can’t be read: \(error.localizedDescription)")
        }
    }

    private func save() {
        do {
            try FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            try encoder.encode(all).write(to: Self.file, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.file.path)
        } catch {
            AppLog.shared.add(.warning, .app, "The folder sizes can’t be saved: \(error.localizedDescription)")
        }
    }

    // MARK: For the browser

    func size(of path: String) -> Size? { known[path] }

    /// The user is waiting for it (not when it's only being updated in the background).
    func isCalculating(_ path: String) -> Bool { asked.contains(path) }

    func calculate(_ paths: [String]) {
        for p in paths where !asked.contains(p) {
            asked.insert(p)
            // Before those that are only updated, but the first one is already going on.
            if let i = queue.firstIndex(of: p) {
                if i == 0 { continue }
                queue.remove(at: i)
            }
            queue.insert(p, at: queue.firstIndex { !asked.contains($0) && $0 != queue.first } ?? queue.count)
        }
        onChange()
        work()
    }

    func stop(_ paths: [String]) {
        for p in paths where asked.remove(p) != nil {
            if queue.first == p { stopped = true } else { queue.removeAll { $0 == p } }
        }
        onChange()
    }

    // MARK: Changes on the server

    /// Something was copied to or from these places, or deleted there.
    func touched(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        func isAffected(_ folder: String) -> Bool {
            paths.contains { RemotePath.isWithin($0, folder) || RemotePath.isWithin(folder, $0) }
        }
        if let current = queue.first, isAffected(current) { changedMeanwhile = true }
        var sizes = known
        for (path, size) in sizes where !size.outdated && isAffected(path) { sizes[path]!.outdated = true }
        if sizes != known {
            known = sizes
            save()
            onChange()
        }
        update()
    }

    func moved(_ path: String, to dest: String) {
        guard known.keys.contains(where: { RemotePath.isWithin($0, path) }) else { return }
        known = Dictionary(known.map { (RemotePath.isWithin($0, path) ? dest + $0.dropFirst(path.count) : $0, $1) }, uniquingKeysWith: { a, _ in a })
        save()
        onChange()
    }

    func deleted(_ path: String) {
        known = known.filter { !RemotePath.isWithin($0.key, path) }
        save()
        onChange()
    }

    /// Calculates the outdated ones again, a moment after the last change.
    func update() {
        updateTask?.cancel()
        updateTask = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            // Deepest first: those are done soonest.
            let paths = known.filter { $0.value.outdated }.keys.sorted { $0.count > $1.count }
            queue += paths.filter { !queue.contains($0) }
            work()
        }
    }

    // MARK: Calculating

    private func work() {
        guard worker == nil else { return }
        worker = Task {
            while let path = queue.first {
                let server = server
                changedMeanwhile = false
                stopped = false
                do {
                    let (bytes, files) = try await calculate(path)
                    // (Not if it was deleted or moved meanwhile, or this is another server by now.)
                    if server == self.server, asked.contains(path) || known[path] != nil {
                        known[path] = Size(bytes: bytes, files: files, date: Date(), outdated: changedMeanwhile)
                        save()
                        AppLog.shared.add(.info, .app, "Size of “\(RemotePath.display(path))”: \(Fmt.bytes(bytes)) in \(files) files")
                        if changedMeanwhile { update() }
                    }
                } catch is CancellationError {
                    // Stopped.
                } catch {
                    AppLog.shared.add(.warning, .app, "Can’t calculate the size of “\(RemotePath.display(path))”: \(error.localizedDescription)")
                    if server == self.server, error.localizedDescription.contains("directory not found") {
                        known[path] = nil
                        save()
                    }
                    if asked.contains(path) { onProblem(path, error) }
                    if !AppModel.shared.isConnected {
                        // The outdated ones stay marked; update() is called once connected again.
                        queue = []
                        asked = []
                    }
                }
                asked.remove(path)
                if queue.first == path { queue.removeFirst() }
                onChange()
            }
            worker = nil
        }
    }

    private func calculate(_ path: String) async throws -> (bytes: Int64, files: Int) {
        guard let client = AppModel.shared.client, AppModel.shared.isConnected else { throw RcError(message: "Not connected to the server.") }
        let start = try await client.call("operations/size", ["fs": RemotePath.fs(path), "_async": true])
        guard let id = (start["jobid"] as? NSNumber)?.intValue else { throw RcError(message: "rclone did not return a job id.") }
        var wait: UInt64 = 100_000_000
        while true {
            try await Task.sleep(nanoseconds: wait)
            if stopped {
                _ = try? await client.call("job/stop", ["jobid": id], quiet: true)
                throw CancellationError()
            }
            wait = min(1_000_000_000, wait * 3 / 2)
            let status = try await client.call("job/status", ["jobid": id])
            guard (status["finished"] as? Bool) == true else { continue }
            _ = try? await client.call("core/stats-delete", ["group": "job/\(id)"], quiet: true)
            guard (status["success"] as? Bool) == true, let out = status["output"] as? [String: Any] else {
                throw RcError(message: RcClient.tidy(status["error"] as? String ?? "Unknown error"))
            }
            return (JSON.int64(out["bytes"]), Int(JSON.int64(out["count"])))
        }
    }
}
