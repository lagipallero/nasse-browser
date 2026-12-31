import CryptoKit
import Foundation

/// Where a file or folder is.
enum Place: Hashable, Sendable {
    case mac(URL)
    /// The path on the server.
    case server(String)

    func inside(_ name: String) -> Place {
        switch self {
        case .mac(let url): .mac(url.appendingPathComponent(name))
        case .server(let path): .server(RemotePath.join(path, name))
        }
    }

    var display: String {
        switch self {
        case .mac(let url): (url.path as NSString).abbreviatingWithTildeInPath
        case .server(let path): RemotePath.display(path)
        }
    }
}

/// A file that was copied, to be compared with its original.
struct CopiedFile: Hashable, Sendable {
    /// Inside the copied folder, or the file's own name.
    let name: String
    let original: Place
    let copy: Place
    // Of the original. If these change, the file has to be checked again.
    let size: Int64
    let modified: Date

    // (Swift takes both ways of writing "ä" for the same, but they can be two files.)
    static func == (a: CopiedFile, b: CopiedFile) -> Bool {
        Spelling.same(a.name, b.name) && a.original == b.original && a.copy == b.copy && a.size == b.size && a.modified == b.modified
    }

    func hash(into hasher: inout Hasher) { hasher.combine(name) }
}

enum CopyCheck {
    enum Result: Sendable {
        case same
        /// `edited`: the file was changed on this Mac after the upload began.
        case different(edited: Bool)
        /// Can't tell for this file.
        case unknown(String)
        /// Can't tell for any file.
        case unavailable(String)
        /// The server can't be reached.
        case offline
        case stopped
    }

    /// Shows in the list and applies to this file only; other errors apply to every file.
    struct FileError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// The files in a folder on this Mac that an upload copies: the same ones as rclone does (no
    /// symbolic links, .DS_Store or "._" files).
    static func files(in local: URL, copiedTo copy: Place) -> [CopiedFile] {
        var out: [CopiedFile] = []
        guard let e = FileManager.default.enumerator(atPath: local.path) else { return [] }
        while let name = e.nextObject() as? String {
            guard let a = e.fileAttributes, a[.type] as? FileAttributeType == .typeRegular else { continue }
            let last = RemotePath.name(name)
            if last == ".DS_Store" || last.hasPrefix("._") { continue }
            out.append(CopiedFile(name: name, original: .mac(local.appendingPathComponent(name)), copy: copy.inside(name),
                                  size: (a[.size] as? NSNumber)?.int64Value ?? 0, modified: a[.modificationDate] as? Date ?? .distantPast))
        }
        return out
    }

    /// Everything in a folder on this Mac that rclone copies.
    static func items(in folder: String) -> [CopyPlan.Item] {
        guard let e = FileManager.default.enumerator(atPath: folder) else { return [] }
        var out: [CopyPlan.Item] = []
        while let name = e.nextObject() as? String {
            let type = e.fileAttributes?[.type] as? FileAttributeType
            if type == .typeDirectory || type == .typeRegular { out.append(.init(path: name, isDir: type == .typeDirectory)) }
        }
        return out
    }

    /// The files in a folder on the server.
    static func files(on client: RcClient, in path: String, copiedTo copy: Place) async throws -> [CopiedFile] {
        let r = try await client.call("operations/list", ["fs": RemotePath.rootFs, "remote": path,
                                                          "opt": ["recurse": true, "filesOnly": true, "noMimeType": true]])
        return (r["list"] as? [[String: Any]] ?? []).compactMap { e in
            guard let full = e["Path"] as? String else { return nil }
            let name = path.isEmpty ? full : String(full.dropFirst(path.count + 1))
            return CopiedFile(name: name, original: .server(full), copy: copy.inside(name),
                              size: JSON.int64(e["Size"]), modified: Fmt.parseDate(e["ModTime"] as? String) ?? .distantPast)
        }
    }

    static func symbolicLinks(in folder: URL) -> Int { symbolicLinkNames(in: folder).count }

    static func symbolicLinkNames(in folder: URL) -> [String] {
        guard let e = FileManager.default.enumerator(atPath: folder.path) else { return [] }
        var out: [String] = []
        while let name = e.nextObject() as? String {
            if e.fileAttributes?[.type] as? FileAttributeType == .typeSymbolicLink { out.append(name) }
        }
        return out
    }

    enum Checksums: Sendable {
        case both(String, String)
        /// The other cases are as in `Result`.
        case unknown(String), unavailable(String), offline, stopped
    }

    private static let slots = CheckSlots(3)

    /// The MD5 checksums of two files. For those on the server, the server calculates them.
    /// `progress`: of the one on this Mac.
    @MainActor static func checksums(_ a: Place, _ b: Place, size: Int64, progress: CheckProgress? = nil) async -> Checksums {
        await slots.take()
        let result = await calculate(a, b, size, progress)
        await slots.give()
        return result
    }

    @MainActor private static func calculate(_ a: Place, _ b: Place, _ size: Int64, _ progress: CheckProgress?) async -> Checksums {
        // (Two files at a time on the server would say little about its speed.)
        let measures = if case .server = a, case .server = b { false } else { true }
        @Sendable func md5(_ place: Place) async throws -> String {
            switch place {
            case .mac(let url): try await Self.md5(of: url, progress: progress)
            case .server(let path): try await serverMD5(path, size: measures ? size : 0)
            }
        }
        var tries = 0
        while !Task.isCancelled {
            do {
                async let first = md5(a)
                async let second = md5(b)
                return .both(try await first, try await second)
            } catch let error as FileError {
                return .unknown(error.message)
            } catch let error where error is URLError || error is CancellationError {
                // (Cancelled, but not by us: another request's login failed, or the app was reconnecting.)
                if Task.isCancelled { break }
                guard await AppModel.shared.probeServer() != nil else { return Task.isCancelled ? .stopped : .offline }
                tries += 1
                if tries > 3 { return .unavailable("DSM isn’t answering.") }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            } catch {
                return .unavailable(error.localizedDescription)
            }
        }
        return .stopped
    }

    @MainActor private static func serverMD5(_ path: String, size: Int64) async throws -> String {
        let started = Date()
        let md5 = try await SynologySharing.shared.md5(of: path)
        // Small files say more about the connection than about the server's speed.
        if size >= 100_000_000 {
            let speed = Double(size) / max(0.1, Date().timeIntervalSince(started))
            UserDefaults.standard.set(serverSpeed.map { ($0 + speed) / 2 } ?? speed, forKey: PrefKey.checksumSpeed)
        }
        return md5
    }

    /// How many bytes per second the server gets through, as measured earlier. (It doesn't tell how
    /// far it is with a file, only when it's done.)
    static var serverSpeed: Double? {
        let v = UserDefaults.standard.double(forKey: PrefKey.checksumSpeed)
        return v > 0 ? v : nil
    }

    static func modified(_ url: URL) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)[.modificationDate] as? Date
    }

    static func size(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.resolvingSymlinksInPath().path)[.size] as? NSNumber)?.int64Value
    }

    static func md5(of url: URL, progress: CheckProgress? = nil) async throws -> String {
        progress?.start()
        let work = Task.detached(priority: .utility) {
            do {
                let h = try FileHandle(forReadingFrom: url)
                defer { try? h.close() }
                var md5 = Insecure.MD5()
                while try autoreleasepool(invoking: {
                    guard let d = try h.read(upToCount: 4 << 20), !d.isEmpty else { return false }
                    md5.update(data: d)
                    progress?.add(d.count)
                    return true
                }) { try Task.checkCancellation() }
                return md5.finalize().map { String(format: "%02x", $0) }.joined()
            } catch let error where !(error is CancellationError) {
                throw FileError(message: "The file on this Mac can’t be read: \(error.localizedDescription)")
            }
        }
        return try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
    }

    /// An rclone filter rule for exactly this file.
    static func filterRule(for name: String) -> String {
        "/" + name.map { #"\*?[]{}"#.contains($0) ? "\\\($0)" : String($0) }.joined()
    }
}

/// How far this Mac is with reading a file, and since when it and the server have been at it.
final class CheckProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: Int64 = 0
    private var since: Date?

    func start() { lock.withLock { bytes = 0; since = Date() } }
    func add(_ n: Int) { lock.withLock { bytes += Int64(n) } }
    /// `since` is nil while the file waits for its turn.
    var now: (bytes: Int64, since: Date?) { lock.withLock { (bytes, since) } }
}

/// Lets a few checks run at a time, over all transfers: each one keeps the server's disks busy.
actor CheckSlots {
    private var free: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(_ count: Int) { free = count }

    func take() async {
        if free > 0 { free -= 1 } else { await withCheckedContinuation { waiting.append($0) } }
    }

    func give() {
        if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() }
    }
}
