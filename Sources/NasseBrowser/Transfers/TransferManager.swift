import AppKit
import Foundation

@MainActor
final class Transfer: ObservableObject, Identifiable {
    enum Kind {
        case upload, download, move, copy
        /// A file playing in a media player. It has no end of its own: it runs while the player reads.
        case stream

        var symbol: String {
            switch self {
            case .upload: "arrow.up.circle.fill"
            case .download: "arrow.down.circle.fill"
            case .move: "arrow.right.circle.fill"
            case .copy: "plus.circle.fill"
            case .stream: "play.circle.fill"
            }
        }
    }

    /// How the transfer is carried out, kept so it can be run again to resume.
    enum Engine {
        /// An rclone rc job. Re-running it resumes: rclone skips files that are already complete.
        case job(method: String, params: [String: Any])
        /// A single-file download over rclone's local HTTP server, resumable byte by byte.
        case http(remotePath: String)
        /// A file read by a media player through a `StreamRelay`.
        case stream(remotePath: String, app: URL)
    }

    enum Status: Equatable {
        case running
        /// The connection was lost; resumes automatically when the server is reachable again.
        case waiting
        /// Copied; the copy is being compared with the original.
        case verifying
        case completed, cancelled
        case failed(String)
    }

    let id = UUID()
    let kind: Kind
    let name: String
    let isFolder: Bool
    let source: String
    let destination: String
    /// For downloads: where the result lands locally (for "Show in Finder").
    let localURL: URL?
    let engine: Engine
    /// Downloaded to a temporary folder for a space-bar preview.
    let isPreview: Bool
    /// Removed from the list as soon as it has stopped.
    fileprivate var removeWhenStopped = false
    private(set) var started = Date()

    fileprivate(set) var jobID: Int?
    fileprivate var http: HTTPDownload?
    fileprivate var cancelRequested = false
    /// Set by a manual resume of a running transfer: stop it, then start it again right away.
    fileprivate var restartRequested = false
    /// Stopped by the app because the server went offline: goes to "waiting" and resumes later.
    fileprivate var pausedForConnection = false
    /// Last time any bytes moved (to tell a stalled transfer from a slow one).
    fileprivate var lastProgress = Date()
    fileprivate var pollFailures = 0
    fileprivate var autoRetries = 0
    /// Streams: passes the data to the player. It stays open after the stream goes idle, so
    /// pressing play again in the player just works.
    fileprivate var relay: StreamRelay?
    /// Shared by everyone who opens the stream while the relay is still starting.
    fileprivate var relayPort: Task<Int, Error>?
    /// Streams: when the player closed its last connection, and how long it may stay away.
    fileprivate var idleSince = Date()
    fileprivate var idleLimit: TimeInterval = Transfer.connectLimit
    /// Starting a player, or reconnecting after a reset (players first use up what they have buffered).
    fileprivate static let connectLimit: TimeInterval = 120
    /// After the player closed the file. Some players pause between requests.
    fileprivate static let closedLimit: TimeInterval = 10
    fileprivate var completions: [(Bool, String?) -> Void] = []
    private var sample: (time: Date, bytes: Int64)?

    /// What is copied and where to, for comparing the two afterwards. (Nil for moves: then the original is gone.)
    struct Copies {
        let original: Place
        let copy: Place
        /// Only these files of the folder.
        var only: Set<String>?
    }
    fileprivate var copies: Copies?
    fileprivate var runStarted = Date()
    /// When everything was copied (nil: it has to be done, or done again).
    @Published fileprivate(set) var copied: Date?
    fileprivate var verifyTask: Task<Void, Never>?
    /// The completions have run already, before verifying.
    fileprivate var announced = false
    /// Folders: comparing which files are there.
    @Published fileprivate(set) var checkingList = false
    /// Folders: all files are there, with the right size.
    @Published fileprivate(set) var isComplete = false
    /// Symbolic links in an uploaded folder; those are never copied. When a download is merged: those
    /// that were on this Mac, which it doesn't look behind.
    @Published fileprivate(set) var skippedLinks = 0
    /// Already compared, and the same.
    fileprivate var verified: Set<CopiedFile> = []
    /// Not the same: only these are copied again.
    fileprivate var different: [String] = []
    @Published fileprivate(set) var verifiedFiles = 0
    @Published fileprivate(set) var filesToVerify = 0
    @Published fileprivate(set) var verifiedBytes: Int64 = 0
    @Published fileprivate(set) var bytesToVerify: Int64 = 0
    /// Compared, and all the same.
    @Published fileprivate(set) var isVerified = false
    /// Copied, but why it couldn't be compared.
    @Published fileprivate(set) var notVerified: String?

    @Published fileprivate(set) var status: Status = .running
    @Published fileprivate(set) var bytes: Int64 = 0
    @Published fileprivate(set) var totalBytes: Int64 = 0
    @Published fileprivate(set) var speed: Double = 0
    @Published fileprivate(set) var eta: Int?
    @Published fileprivate(set) var filesDone = 0
    @Published fileprivate(set) var filesTotal = 0
    @Published fileprivate(set) var currentFile: String?
    @Published fileprivate(set) var finished: Date?
    @Published fileprivate(set) var attempts = 1
    @Published fileprivate(set) var lastError: String?
    /// Streams: the player's open connections.
    @Published fileprivate(set) var connections = 0
    /// Streams: the server can't be reached at the moment.
    @Published fileprivate(set) var interrupted = false

    init(kind: Kind, name: String, isFolder: Bool, source: String, destination: String,
         localURL: URL?, engine: Engine, isPreview: Bool = false) {
        self.kind = kind
        self.name = name
        self.isFolder = isFolder
        self.source = source
        self.destination = destination
        self.localURL = localURL
        self.engine = engine
        self.isPreview = isPreview
    }

    var isRunning: Bool { status == .running }

    /// "Upload “a.txt” → /Photos" for log messages.
    var logDescription: String {
        let verb: String
        switch kind {
        case .upload: verb = "Upload"
        case .download: verb = "Download"
        case .move: verb = "Move"
        case .copy: verb = "Copy"
        case .stream: verb = "Stream"
        }
        return "\(verb) “\(name)” → \(destination)"
    }
    var isActive: Bool { status == .running || status == .waiting || status == .verifying }

    var canResume: Bool {
        switch status {
        case .failed, .cancelled: true
        case .completed: isStream      // the player closed it: can be opened again
        default: false
        }
    }

    var isStream: Bool { kind == .stream }

    /// A folder that is copied: afterwards the original is still there to compare with (not so for moves).
    fileprivate var isFolderCopy: Bool { isFolder && [.upload, .download, .copy].contains(kind) }

    /// Only adds files that aren't there yet ("Merge"). Those that are may differ.
    var addsOnly: Bool {
        guard case .job(_, let params) = engine else { return false }
        return (params["_config"] as? [String: Any])?["IgnoreExisting"] as? Bool == true
    }

    /// Overwrites the files of a folder that is there ("Replace"), also those with the same size, which
    /// rclone would skip.
    fileprivate var replaces: Bool {
        guard isFolderCopy, givenPlan == nil, case .job(_, let params) = engine else { return false }
        return (params["_config"] as? [String: Any])?["IgnoreTimes"] as? Bool == true
    }

    /// An upload that replaces what's there: not in read-only mode.
    fileprivate var overwritesOnServer: Bool {
        guard kind == .upload, case .job(_, let params) = engine else { return false }
        return (params["_config"] as? [String: Any])?["IgnoreTimes"] as? Bool == true
    }

    /// Replacing: when the files were modified that were there before. Resuming skips those that aren't
    /// the same ones any more. (Nil: not known yet.)
    fileprivate var before: [Data: String]?

    /// Merging: the files that weren't there before, which are the ones it copies. (Nil: not known yet.)
    fileprivate var added: Set<Data>?
    @Published fileprivate(set) var lookingForMissing = false
    /// Merging: files that were there before and aren't the same. They are left alone.
    @Published fileprivate(set) var existingDiffer: [String] = []
    /// Changes with every run.
    fileprivate var runNumber = 0
    /// Done, but there's something to look at.
    var needsAttention: Bool { notVerified != nil || !existingDiffer.isEmpty || !leftOut.isEmpty }
    /// Folders: which parts are copied by themselves. (Nil: not known yet.)
    fileprivate var plan: CopyPlan?
    fileprivate var givenPlan: CopyPlan?
    /// Folder downloads: files that a Mac can't have, because another one's name looks the same.
    @Published fileprivate(set) var leftOut: [String] = []

    /// What it copies to or from on the server.
    fileprivate var serverPaths: [String] {
        switch engine {
        case .http(let path): return isPreview ? [] : [path]
        case .stream: return []
        case .job(_, let params):
            func path(_ side: String) -> String? {
                guard let fs = params[side + "Fs"] as? String, fs.hasPrefix(RemotePath.rootFs) else { return nil }
                let folder = String(fs.dropFirst(RemotePath.rootFs.count))
                return (params[side + "Remote"] as? String).map { RemotePath.join(folder, $0) } ?? folder
            }
            return [kind == .copy ? nil : path("src"), path("dst")].compactMap { $0 }
        }
    }

    var isHTTP: Bool {
        if case .http = engine { return true }
        return false
    }

    var fraction: Double? {
        if status == .verifying {       // how far a single file is, the server doesn't tell
            return filesToVerify > 1 && bytesToVerify > 0 ? min(1, Double(verifiedBytes) / Double(bytesToVerify)) : nil
        }
        guard totalBytes > 0 else { return nil }
        return min(1, Double(bytes) / Double(totalBytes))
    }

    fileprivate func prepareRun() {
        status = .running
        runNumber += 1
        lookingForMissing = false
        existingDiffer = []
        leftOut = []
        jobID = nil
        http = nil
        cancelRequested = false
        restartRequested = false
        pausedForConnection = false
        lastProgress = Date()
        pollFailures = 0
        speed = 0
        eta = nil
        currentFile = nil
        finished = nil
        sample = nil
        runStarted = Date()
        copied = nil
        announced = false
        isVerified = false
        isComplete = false
        notVerified = nil
        if !isHTTP {
            // A re-run rclone job reports only the work that is left.
            bytes = 0
            totalBytes = 0
            filesDone = 0
            filesTotal = 0
        }
    }

    fileprivate func apply(stats: [String: Any]) {
        let newBytes = JSON.int64(stats["bytes"])
        if newBytes != bytes { lastProgress = Date() }
        bytes = newBytes
        totalBytes = max(JSON.int64(stats["totalBytes"]), bytes)
        filesDone = JSON.int(stats["transfers"]) + JSON.int(stats["serverSideMoves"]) + JSON.int(stats["serverSideCopies"])
        filesTotal = max(JSON.int(stats["totalTransfers"]), filesDone)
        let transferring = stats["transferring"] as? [[String: Any]] ?? []
        speed = transferring.reduce(0) { $0 + JSON.double($1["speed"]) }
        eta = (stats["eta"] as? NSNumber)?.intValue
        currentFile = transferring.first?["name"] as? String
    }

    fileprivate func applyHTTP(received: Int64, total: Int64) {
        guard isRunning else { return }
        let now = Date()
        if let s = sample, now.timeIntervalSince(s.time) >= 0.2 {
            let instant = Double(received - s.bytes) / now.timeIntervalSince(s.time)
            speed = speed == 0 ? instant : speed * 0.7 + instant * 0.3
            sample = (now, received)
        } else if sample == nil {
            sample = (now, received)
        }
        if received != bytes { lastProgress = Date() }
        bytes = received
        totalBytes = max(total, received)
        eta = (speed > 0 && total > 0) ? Int(Double(total - received) / speed) : nil
        filesTotal = 1
    }

    /// Streams: adds what the player has read since the last call, `interval` seconds ago.
    fileprivate func applyStream(received: Int64, interval: TimeInterval) {
        if received > 0 { lastProgress = Date() }
        bytes += received
        let average = speed * 0.7 + Double(received) / interval * 0.3
        speed = average < 1000 ? 0 : average       // fades out while the player has enough buffered
    }
}

/// Starts transfers, follows their progress for the Transfers window, and resumes
/// them after a lost connection.
@MainActor
final class TransferManager: ObservableObject {
    static let shared = TransferManager()

    @Published private(set) var transfers: [Transfer] = []
    /// Running or waiting transfers. Streams are counted separately: nothing is lost by quitting.
    @Published private(set) var activeCount = 0
    @Published private(set) var streamCount = 0
    @Published private(set) var totalSpeed: Double = 0
    @Published private(set) var transferringData = false
    @Published private(set) var waitingForConnection = false
    /// Nothing is moving any more: copies are only being compared.
    @Published private(set) var onlyVerifying = false

    private var pollTask: Task<Void, Never>?
    private var monitorTask: Task<Void, Never>?

    private init() {
        NotificationCenter.default.addObserver(forName: .nasseServerUnreachable, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.pauseStalledTransfers() }
        }
    }

    /// The server stopped answering: transfers that have also stopped moving data wait for the
    /// connection now (and resume by themselves), instead of hanging until their long timeouts.
    private func pauseStalledTransfers() {
        for t in transfers where t.isRunning && !t.isStream && !t.cancelRequested && !t.restartRequested
            && !t.pausedForConnection && Date().timeIntervalSince(t.lastProgress) > 8 {
            t.pausedForConnection = true
            AppLog.shared.add(.warning, .app, "\(t.logDescription): no data and the server isn't answering. Waiting for the connection…")
            t.http?.cancel()
            if let id = t.jobID, let client = AppModel.shared.client {
                Task { _ = try? await client.call("job/stop", ["jobid": id], quiet: true) }
            }
            if t.http == nil && t.jobID == nil { enterWaiting(t, "Connection lost") }
        }
        for t in transfers where t.status == .verifying && t.checkingList {
            t.verifyTask?.cancel()
            enterWaiting(t, "Connection lost")
        }
    }

    private func enterWaiting(_ t: Transfer, _ message: String) {
        guard t.isRunning || t.status == .verifying else { return }
        t.status = .waiting
        t.lastError = message
        t.speed = 0
        t.eta = nil
        recomputeTotals()
        startConnectionMonitor()
    }
    private var totalsTask: Task<Void, Never>?

    // MARK: Starting

    /// Runs an rclone rc method as an async job. `copies`: what to compare afterwards.
    /// `plan`: how to copy the folder, if that's known already.
    /// `quietly`: doesn't open the Transfers window.
    @discardableResult
    func startJob(kind: Transfer.Kind, name: String, isFolder: Bool, source: String, destination: String,
                  localURL: URL? = nil, method: String, params: [String: Any],
                  copies: Transfer.Copies? = nil, plan: CopyPlan? = nil, quietly: Bool = false,
                  onFinish: ((Bool, String?) -> Void)? = nil) -> Transfer {
        let t = Transfer(kind: kind, name: name, isFolder: isFolder, source: source, destination: destination,
                         localURL: localURL, engine: .job(method: method, params: params))
        t.copies = copies
        t.givenPlan = plan
        return add(t, quietly: quietly, onFinish: onFinish)
    }

    /// Downloads a single file to exactly `dest`, resumable after interruptions.
    @discardableResult
    func startFileDownload(remotePath: String, to dest: URL, quietly: Bool = false,
                           onFinish: ((Bool, String?) -> Void)? = nil) -> Transfer {
        let t = Transfer(kind: .download, name: RemotePath.name(remotePath), isFolder: false,
                         source: RemotePath.display(remotePath),
                         destination: (dest.path as NSString).abbreviatingWithTildeInPath,
                         localURL: dest, engine: .http(remotePath: remotePath))
        t.copies = .init(original: .server(remotePath), copy: .mac(dest))
        return add(t, quietly: quietly, onFinish: onFinish)
    }

    /// Whether another download uses this name: it's only there when it's complete. One that was stopped keeps its
    /// name too, unless it's the same file: then the new one continues it.
    func isTaken(_ dest: URL, by remotePath: String) -> Bool {
        transfers.contains { t in
            guard t.kind == .download, let url = t.localURL, url.path.compare(dest.path, options: .caseInsensitive) == .orderedSame else { return false }
            return t.isActive || (t.canResume && !Spelling.same(t.source, RemotePath.display(remotePath)))
        }
    }

    /// Downloads a file for a preview. The Transfers window lists it but doesn't open by itself:
    /// it would take the keyboard away from the list.
    func startPreviewDownload(remotePath: String, to dest: URL, onFinish: @escaping (Bool, String?) -> Void) -> Transfer {
        add(Transfer(kind: .download, name: RemotePath.name(remotePath), isFolder: false,
                     source: RemotePath.display(remotePath), destination: "Preview",
                     localURL: dest, engine: .http(remotePath: remotePath), isPreview: true), onFinish: onFinish)
    }

    /// For previews that aren't wanted any more.
    func cancelAndRemove(_ t: Transfer) {
        t.removeWhenStopped = true
        cancel(t)
    }

    private func add(_ t: Transfer, quietly: Bool = false, onFinish: ((Bool, String?) -> Void)?) -> Transfer {
        if let onFinish { t.completions.append(onFinish) }
        transfers.insert(t, at: 0)
        AppLog.shared.add(.info, .app, "\(t.logDescription): started")
        if UserDefaults.standard.bool(forKey: PrefKey.autoShowTransfers) && t.kind != .move && !t.isPreview && !quietly {
            NotificationCenter.default.post(name: .nasseShowTransfers, object: nil)
        }
        run(t)
        return t
    }

    /// Opens files in a media player and lists them as streams. Files that are already listed
    /// are used again and move to the top.
    func stream(_ remotePaths: [String], in app: URL) async throws {
        var streams: [Transfer] = []
        for path in remotePaths.reversed() {       // so the first file, which plays first, ends up on top
            let t: Transfer
            if let i = transfers.firstIndex(where: {
                if case .stream(path, app) = $0.engine { true } else { false }
            }) {
                t = transfers.remove(at: i)
            } else {
                t = Transfer(kind: .stream, name: RemotePath.name(path), isFolder: false,
                             source: RemotePath.display(path), destination: OpenWith.displayName(of: app),
                             localURL: nil, engine: .stream(remotePath: path, app: app))
            }
            transfers.insert(t, at: 0)
            streams.insert(t, at: 0)
        }
        if UserDefaults.standard.bool(forKey: PrefKey.autoShowTransfers) {
            NotificationCenter.default.post(name: .nasseShowTransfers, object: nil)
        }
        try await openStreams(streams, in: app)
    }

    private func openStreams(_ streams: [Transfer], in app: URL) async throws {
        let hadRelay = Set(streams.filter { $0.relay != nil }.map(\.id))
        for t in streams {
            t.prepareRun()
            t.lastError = nil
            t.idleSince = Date()
            t.idleLimit = Transfer.connectLimit
            AppLog.shared.add(.info, .app, "\(t.logDescription): started")
        }
        scheduleTotals()
        do {
            var urls: [URL] = []
            for t in streams {
                do {
                    let url = try await playerURL(t)
                    if t.isRunning { urls.append(url) }
                } catch is CancellationError {
                    continue                              // ended before it had started
                }
            }
            guard !urls.isEmpty else { return }
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            _ = try await NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: cfg)
        } catch {
            // A file that was opened before may still be playing: leave its connection alone.
            for t in streams where t.isRunning && t.connections == 0 {
                if !hadRelay.contains(t.id) { closeRelay(t) }
                finish(t, .failed(error.localizedDescription))
            }
            throw error
        }
    }

    /// The URL the player gets: rclone's stream URL, but through the app's own relay.
    private func playerURL(_ t: Transfer) async throws -> URL {
        guard case .stream(let path, _) = t.engine else { throw RcError(message: "Not a stream.") }
        let direct = try await AppModel.shared.streamURL(for: path)
        if t.relay == nil {
            // The relay and the transfer keep each other alive until closeRelay(), also when the
            // row is removed from the list: the player may still come back to the file.
            let relay = StreamRelay(
                upstream: { try await AppModel.shared.streamURL(for: path) },
                onConnections: { count in
                    MainActor.assumeIsolated { TransferManager.shared.playerConnections(t, count) }
                })
            t.relay = relay
            t.relayPort = Task { try await relay.start() }
        }
        guard let port = try await t.relayPort?.value else { throw CancellationError() }
        var parts = URLComponents(url: direct, resolvingAgainstBaseURL: true)
        parts?.port = port
        guard let url = parts?.url else { throw RcError(message: "Could not make a stream address for “\(t.name)”.") }
        return url
    }

    private func closeRelay(_ t: Transfer) {
        t.relay?.stop()
        t.relay = nil
        t.relayPort = nil
        t.connections = 0
    }

    private func playerConnections(_ t: Transfer, _ count: Int) {
        guard t.relay != nil else { return }
        if count < t.connections && count == 0 { t.idleSince = Date() }
        if count > t.connections {
            t.idleLimit = Transfer.closedLimit
            if !t.isRunning {                       // played again after it went idle
                t.status = .running
                t.lastError = nil
                t.finished = nil
                if !transfers.contains(where: { $0.id == t.id }) { transfers.insert(t, at: 0) }
                scheduleTotals()
            }
        }
        t.connections = count
    }

    /// Updates the running streams, and marks those the player has closed as done.
    private func updateStreams(interval: TimeInterval) {
        let app = AppModel.shared
        let online = app.isConnected && app.serverReachable
        for t in transfers where t.isStream && t.isRunning {
            if let relay = t.relay { t.applyStream(received: relay.takeReceived(), interval: interval) }
            if t.interrupted == online { t.interrupted = !online }
            guard t.connections == 0 else { continue }
            if !online {
                // Interrupted, not finished: the player gets time to come back once the server does.
                t.idleSince = Date()
                t.idleLimit = Transfer.connectLimit
            } else if Date().timeIntervalSince(t.idleSince) > t.idleLimit,
                      let checked = app.lastHealthCheck, checked > t.idleSince {
                // (The server has answered since the player left, so it wasn't a lost connection.)
                finish(t, .completed)
            }
        }
    }

    private func run(_ t: Transfer) {
        if case .stream(_, let app) = t.engine {
            Task { try? await openStreams([t], in: app) }      // a failure shows in the list
            return
        }
        if t.copied != nil {               // only the comparison was interrupted
            startVerifying(t)
            return
        }
        t.prepareRun()
        recomputeTotals()
        switch t.engine {
        case .job(let method, let params):
            Task {
                guard let client = AppModel.shared.client else {
                    handleFailure(t, "Not connected to rclone.")
                    return
                }
                let run = t.runNumber
                let isStopped = { t.runNumber != run || !t.isRunning || t.cancelRequested || t.restartRequested || t.pausedForConnection }
                var plan = CopyPlan()
                var notReplaced: [String]?
                do {
                    if t.isFolder {
                        t.lookingForMissing = t.addsOnly && t.added == nil
                        if let given = t.givenPlan { plan = given } else { plan = try await makePlan(t, method, params, client, isStopped: isStopped) }
                        guard t.runNumber == run, t.isRunning else { return }
                        if isStopped() { throw CancellationError() }
                        t.plan = plan
                        t.leftOut = plan.leftOut
                    }
                    if t.addsOnly && t.added == nil {
                        let missing = try await listDifferences(plan, params, client, isStopped: isStopped).missing
                        guard t.runNumber == run, t.isRunning else { return }
                        t.added = Set(missing.map(Spelling.id))
                    }
                    if t.replaces && t.different.isEmpty {
                        let now = try await modificationDates(params, client, isStopped: isStopped)
                        if let before = t.before {
                            let sameSize = try await listDifferences(plan, params, client, matching: true, isStopped: isStopped).same
                            notReplaced = sameSize.filter { !Self.isReplaced($0, before: before, now: now) }
                        }
                        guard t.runNumber == run, t.isRunning else { return }
                        if isStopped() { throw CancellationError() }
                        t.before = t.before ?? now
                    }
                } catch {
                    guard t.runNumber == run, t.isRunning else { return }
                    if t.restartRequested && !t.cancelRequested { rerun(t) } else { handleFailure(t, error.localizedDescription) }
                    return
                }
                t.lookingForMissing = false
                var p = params
                // Damaged copies can have the right size, and then rclone would skip them.
                var config = t.different.isEmpty ? params["_config"] as? [String: Any] ?? [:] : ["IgnoreTimes": true]
                if plan.standardNames { config["NameTransform"] = ["all,nfc"] }
                if !config.isEmpty { p["_config"] = config }
                var runs = t.isFolder ? plan.runs(p, files: t.different) : [(.init(), p)]
                if let notReplaced {
                    // First the files that aren't there or have another size, and then the rest of the others.
                    let others = notReplaced.isEmpty ? [] : plan.runs(p, files: notReplaced)
                    config["IgnoreTimes"] = nil
                    p["_config"] = config
                    runs = plan.runs(p) + others
                }
                guard !runs.isEmpty else {
                    finish(t, .failed("What’s left to copy is behind symbolic links on this Mac. They aren’t followed."))
                    return
                }
                do {
                    let r = try await start(method, runs, client)
                    guard let id = (r["jobid"] as? NSNumber)?.intValue else {
                        finish(t, .failed("rclone did not return a job id."))
                        return
                    }
                    t.jobID = id
                    if t.cancelRequested || t.restartRequested {
                        _ = try? await client.call("job/stop", ["jobid": id], quiet: true)
                    }
                    ensurePolling()
                } catch {
                    handleFailure(t, error.localizedDescription)
                }
            }

        case .stream:
            break       // handled above

        case .http(let remotePath):
            guard let dest = t.localURL else { return }
            Task {
                do {
                    let url = try await AppModel.shared.streamURL(for: remotePath)
                    guard t.isRunning else { return }
                    let d = HTTPDownload(source: url, destination: dest)
                    d.onProgress = { [weak t] received, total in
                        MainActor.assumeIsolated { t?.applyHTTP(received: received, total: total) }
                    }
                    d.onFinish = { [weak self, weak t] error in
                        MainActor.assumeIsolated {
                            guard let self, let t, t.http === d else { return }
                            self.httpFinished(t, error)
                        }
                    }
                    t.http = d
                    d.start()
                    if t.cancelRequested || t.restartRequested { d.cancel() }
                    scheduleTotals()
                } catch {
                    handleFailure(t, error.localizedDescription)
                }
            }
        }
    }

    /// One job, also for several runs of rclone. Those go one after the other, as each one copies
    /// several files at a time.
    private func start(_ method: String, _ runs: [(part: CopyPlan.Part, params: [String: Any])], _ client: RcClient) async throws -> [String: Any] {
        if runs.count == 1 { return try await client.call(method, runs[0].params.merging(["_async": true]) { $1 }) }
        let folders = method == "operations/check" ? [] : runs.filter(\.part.isNew).map {
            ["_path": "operations/mkdir", "fs": $0.params["dstFs"] ?? "", "remote": ""] as [String: Any]
        }
        do {
            return try await client.call("job/batch", ["_async": true, "concurrency": 1,
                                                       "inputs": folders + runs.map { $0.params.merging(["_path": method]) { $1 } }])
        } catch let e as RcError where e.isNotFound {
            throw RcError(message: "This folder has to be copied in several parts, e.g. because it has names with letters like “ä” stored in different ways. That needs a newer version of rclone. Update it with “brew upgrade rclone”, and then quit and reopen nasse-browser.")
        }
    }

    /// Looks for folders whose names are written differently on the two sides.
    private func makePlan(_ t: Transfer, _ method: String, _ params: [String: Any], _ client: RcClient,
                          isStopped: @escaping () -> Bool) async throws -> CopyPlan {
        guard let source = params["srcFs"] as? String, let copy = params["dstFs"] as? String else { return CopyPlan() }
        let root = RemotePath.rootFs
        func path(_ fs: String) -> String { String(fs.dropFirst(root.count)) }
        /// Nil: the folder isn't there.
        func list(_ fs: String, foldersOnly: Bool) async throws -> [CopyPlan.Item]? {
            let folder = path(fs)
            if !folder.isEmpty {
                guard try await client.call("operations/stat", ["fs": root, "remote": folder])["item"] is [String: Any] else { return nil }
            }
            let status = try await finishedJob("operations/list", [
                "fs": root, "remote": folder, "_config": ["Checkers": 16],
                "opt": ["recurse": true, "dirsOnly": foldersOnly, "noModTime": true, "noMimeType": true],
            ], client, isStopped: isStopped)
            guard (status["success"] as? Bool) == true else { throw RcError(message: RcClient.tidy(status["error"] as? String ?? "The folder can’t be listed.")) }
            return ((status["output"] as? [String: Any])?["list"] as? [[String: Any]] ?? []).compactMap { e in
                (e["Path"] as? String).map { .init(path: CopyPlan.inside(folder, $0), isDir: e["IsDir"] as? Bool ?? false) }
            }
        }
        let toServer = copy.hasPrefix(root)
        let items: [CopyPlan.Item]
        if !source.hasPrefix(root) {                        // upload
            items = await Task.detached { CopyCheck.items(in: source) }.value
            // (Files with a different name are found by rclone.)
            guard items.contains(where: { $0.isDir && !Spelling.isPlain($0.path) })
                    || NameTree(items.map(\.path).filter { !Spelling.isPlain($0) }).hasLookalikes else { return CopyPlan(standardNames: true) }
        } else {
            // A move to a new place just renames the folder.
            if method == "sync/move", try await list(copy, foldersOnly: true) == nil { return CopyPlan() }
            items = try await list(source, foldersOnly: false) ?? []
            guard items.contains(where: { !Spelling.isPlain($0.path) }) else { return CopyPlan() }
        }
        let isUpload = t.kind == .upload
        let there = toServer ? try await list(copy, foldersOnly: isUpload) ?? []
            : await Task.detached { CopyCheck.items(in: copy) }.value
        let plan = await Task.detached {
            CopyPlan.make(source: items, there: NameTree((toServer ? there.filter(\.isDir) : there).map(\.path)),
                          filesThere: NameTree(there.map(\.path)), standardNames: isUpload, toMac: !toServer)
        }.value
        if plan.parts.count > 1 {
            AppLog.shared.add(.info, .app, "“\(t.name)”: \(plan.parts.count - 1) folder\(plan.parts.count == 2 ? " has a name" : "s have names") "
                + "with letters like “ä” stored in another way in the source or the copy, or twice. Copying \(plan.parts.count == 2 ? "it" : "them") separately")
        }
        for f in plan.leftOut.prefix(20) {
            AppLog.shared.add(.warning, .app, "“\(f)” in “\(t.name)” isn’t copied: another file’s name looks the same, and a Mac can’t have both")
        }
        return plan
    }

    private func httpFinished(_ t: Transfer, _ error: Error?) {
        t.http = nil
        if t.pausedForConnection && !t.cancelRequested {
            enterWaiting(t, "Connection lost")
            return
        }
        if t.restartRequested && !t.cancelRequested {
            rerun(t)
            return
        }
        if t.removeWhenStopped {        // not wanted any more, even if it just finished
            finish(t, .cancelled)
            return
        }
        guard let error else {
            copyFinished(t)
            return
        }
        if t.cancelRequested {
            finish(t, .cancelled)
            return
        }
        // A dropped connection that is back right away: just continue, a few times.
        let urlError = error as? URLError
        let networkCodes: [URLError.Code] = [.networkConnectionLost, .timedOut, .cannotConnectToHost, .notConnectedToInternet]
        if let code = urlError?.code, networkCodes.contains(code), t.autoRetries < 3 {
            t.autoRetries += 1
            handleFailure(t, error.localizedDescription, retryIfReachable: true)
            return
        }
        handleFailure(t, error.localizedDescription)
    }

    // MARK: Control

    func cancel(_ t: Transfer) {
        switch t.status {
        case .waiting where t.copied != nil, .verifying:
            t.verifyTask?.cancel()
            t.notVerified = "stopped"
            finish(t, .completed)               // the copying itself is done
        case .waiting:
            finish(t, .cancelled)
        case .running where t.isStream:
            closeRelay(t)
            finish(t, .cancelled)
        case .running:
            t.cancelRequested = true
            t.http?.cancel()
            if let id = t.jobID, let client = AppModel.shared.client {
                Task { _ = try? await client.call("job/stop", ["jobid": id], quiet: true) }
            }
        default:
            break
        }
    }

    func cancelAll() {
        transfers.filter(\.isActive).forEach(cancel)
    }

    /// Runs a stopped or failed transfer again, continuing where it left off.
    func resume(_ t: Transfer) {
        guard t.canResume || t.status == .waiting else { return }
        if t.isStream { run(t) } else { rerun(t) }
    }

    /// Manual resume. A running transfer drops its connection and starts again from where it is
    /// (useful when it stalls); a waiting, stopped or failed one is retried right now.
    func restart(_ t: Transfer) {
        switch t.status {
        case .running where t.isStream:
            AppLog.shared.add(.info, .app, "\(t.logDescription): connection reset")
            t.speed = 0
            t.idleSince = Date()
            t.idleLimit = Transfer.connectLimit
            t.relay?.reset()
        case .running:
            guard !t.cancelRequested, !t.restartRequested else { return }
            t.restartRequested = true
            t.speed = 0
            t.http?.cancel()
            if let id = t.jobID, let client = AppModel.shared.client {
                Task { _ = try? await client.call("job/stop", ["jobid": id], quiet: true) }
            }
            // If neither has started yet, run() sees restartRequested and stops it as soon as it does.
        case .waiting, .failed, .cancelled:
            rerun(t)
        case .completed, .verifying:
            break
        }
    }

    private func rerun(_ t: Transfer) {
        if t.kind == .move || t.kind == .copy || t.overwritesOnServer, t.copied == nil, UserDefaults.standard.bool(forKey: PrefKey.readOnly) {
            let message = "Read-only mode is on, so this can’t continue. Turn it off in Settings → Browser, then resume."
            if t.isActive { finish(t, .failed(message)) } else { t.status = .failed(message) }
            return
        }
        t.attempts += 1
        AppLog.shared.add(.info, .app, "\(t.logDescription): resuming (attempt \(t.attempts))")
        run(t)
    }

    func remove(_ t: Transfer) {
        guard !t.isActive else { return }
        discardPartial(t)
        transfers.removeAll { $0.id == t.id }
    }

    func clearFinished() {
        transfers.filter { !$0.isActive }.forEach(discardPartial)
        transfers.removeAll { !$0.isActive }
    }

    func removeCompleted() {
        transfers.removeAll { $0.status == .completed && !$0.needsAttention }
    }

    private func discardPartial(_ t: Transfer) {
        guard t.isHTTP, t.status != .completed, let dest = t.localURL else { return }
        try? FileManager.default.removeItem(at: HTTPDownload.partURL(for: dest))
    }

    // MARK: Lost connections

    /// A transfer stopped with an error. If the server can't be reached, wait for it and resume;
    /// otherwise it is a real failure (with a Resume button).
    private func handleFailure(_ t: Transfer, _ message: String, retryIfReachable: Bool = false) {
        guard t.isRunning else { return }
        if t.cancelRequested {
            finish(t, .cancelled)
            return
        }
        t.status = .waiting
        t.lastError = message
        AppLog.shared.add(.warning, .app, "\(t.logDescription): interrupted (\(message)). Checking the connection…")
        t.speed = 0
        t.eta = nil
        recomputeTotals()
        Task {
            if await serverReachable() {
                guard t.status == .waiting else { return }
                if retryIfReachable {
                    resume(t)
                } else {
                    finish(t, .failed(message))
                }
            } else {
                startConnectionMonitor()
            }
        }
    }

    private func serverReachable() async -> Bool {
        await AppModel.shared.probeServer() != nil
    }

    private func startConnectionMonitor() {
        waitingForConnection = true
        guard monitorTask == nil else { return }
        monitorTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                let waiting = transfers.filter { $0.status == .waiting }
                if waiting.isEmpty { break }
                if await serverReachable() {
                    AppLog.shared.add(.info, .app, "Connection is back: resuming \(waiting.count) transfer\(waiting.count == 1 ? "" : "s")")
                    waiting.forEach(resume)
                    NotificationCenter.default.post(name: .nasseConnectionRestored, object: nil)
                    break
                }
            }
            monitorTask = nil
            waitingForConnection = transfers.contains { $0.status == .waiting }
        }
    }

    // MARK: Polling rclone jobs

    private func ensurePolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let running = self.transfers.filter { $0.isRunning && $0.jobID != nil }
                if running.isEmpty {
                    self.pollTask = nil
                    self.recomputeTotals()
                    return
                }
                await withTaskGroup(of: Void.self) { group in
                    for t in running {
                        group.addTask { await self.poll(t) }
                    }
                }
                self.recomputeTotals()
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    private func poll(_ t: Transfer) async {
        guard let id = t.jobID, t.isRunning else { return }
        guard let client = AppModel.shared.client else {
            handleFailure(t, "rclone stopped.")
            return
        }
        let group = ["group": "job/\(id)"]
        do {
            let job = try await client.call("job/status", ["jobid": id])
            if let stats = try? await client.call("core/stats", group) {
                t.apply(stats: stats)
            }
            t.pollFailures = 0
            guard (job["finished"] as? Bool) == true, t.jobID == id else { return }

            var succeeded = (job["success"] as? Bool) == true
            if succeeded, t.isFolder, t.cancelRequested || t.restartRequested || t.pausedForConnection {
                // rclone calls it a success too when it was stopped while it was still listing the files. If it's really
                // done, Resume finds out quickly. But a folder that has been moved isn't there any more to resume.
                succeeded = t.pausedForConnection ? false : await isMoved(t, client)
                guard t.jobID == id, t.isRunning else { return }
            }
            var err = (job["error"] as? String) ?? ""
            // (A batch is a success even if none of its runs was.)
            let results = (job["output"] as? [String: Any])?["results"] as? [[String: Any]] ?? []
            if err.isEmpty { err = results.compactMap { $0["error"] as? String }.first ?? "" }
            _ = try? await client.call("core/stats-delete", group, quiet: true)
            if succeeded && err.isEmpty {
                if t.kind == .move, let plan = t.plan, plan.parts.count > 1, case .job(_, let params) = t.engine, let source = params["srcFs"] as? String {
                    // What's left are empty folders, if anything. (Only empty ones are removed.)
                    let folder = String(source.dropFirst(RemotePath.rootFs.count))
                    if !folder.isEmpty { _ = try? await client.call("operations/rmdirs", ["fs": RemotePath.rootFs, "remote": folder], quiet: true) }
                    guard t.jobID == id, t.isRunning else { return }
                }
                copyFinished(t)
            } else if t.pausedForConnection && !t.cancelRequested {
                enterWaiting(t, "Connection lost")
            } else if t.restartRequested && !t.cancelRequested {
                rerun(t)
            } else if t.cancelRequested {
                finish(t, .cancelled)
            } else {
                handleFailure(t, err.isEmpty ? "Transfer failed." : RcClient.tidy(err))
            }
        } catch {
            t.pollFailures += 1
            if (error as? RcError)?.isNotFound == true || t.pollFailures > 20 {
                handleFailure(t, error.localizedDescription)
            }
        }
    }

    /// Whether a folder that is moved isn't in its old place any more.
    private func isMoved(_ t: Transfer, _ client: RcClient) async -> Bool {
        guard t.kind == .move, case .job(_, let params) = t.engine, let source = params["srcFs"] as? String else { return false }
        let folder = String(source.dropFirst(RemotePath.rootFs.count))
        guard !folder.isEmpty, let r = try? await client.call("operations/stat", ["fs": RemotePath.rootFs, "remote": folder], quiet: true) else { return false }
        return !(r["item"] is [String: Any])
    }

    // MARK: Comparing copies with the originals

    private func copyFinished(_ t: Transfer) {
        FolderSizes.shared.touched(t.serverPaths)
        guard comparesLists(t) || comparesChecksums(t) else {
            finish(t, .completed)
            return
        }
        t.copied = Date()
        t.different = []
        // The files are there: show them in the browser. (Of a folder download, first check that they are.)
        if t.kind != .download || !comparesLists(t) { announce(t) }
        startVerifying(t)
    }

    private func announce(_ t: Transfer) {
        guard !t.announced else { return }
        t.announced = true
        t.completions.forEach { $0(true, nil) }
    }

    private func comparesLists(_ t: Transfer) -> Bool {
        t.isFolderCopy && (t.addsOnly || UserDefaults.standard.bool(forKey: PrefKey.verifyFolders))
    }

    private func comparesChecksums(_ t: Transfer) -> Bool {
        t.copies != nil && UserDefaults.standard.bool(forKey: PrefKey.verifyTransfers)
    }

    private func startVerifying(_ t: Transfer) {
        t.cancelRequested = false
        t.restartRequested = false
        t.pausedForConnection = false
        t.lastError = nil
        t.finished = nil
        t.speed = 0
        t.eta = nil
        t.currentFile = nil
        t.verifiedFiles = 0
        t.filesToVerify = 0
        t.verifiedBytes = 0
        t.bytesToVerify = 0
        t.checkingList = comparesLists(t)
        t.status = .verifying
        recomputeTotals()
        AppLog.shared.add(.info, .app, "\(t.logDescription): copied, verifying…")
        t.verifyTask = Task { await verify(t) }
    }

    private func verify(_ t: Transfer) async {
        if t.checkingList {
            let result = await compareLists(t)
            guard !Task.isCancelled, t.status == .verifying else { return }     // stopped meanwhile
            t.checkingList = false
            switch result {
            case .complete:
                t.isComplete = t.leftOut.isEmpty
            case .missing(let names):
                t.copied = nil
                // (Merging again would leave incomplete ones as they are.)
                if t.addsOnly { t.different = names }
                for name in names.prefix(20) {
                    AppLog.shared.add(.warning, .app, "“\(name)” in “\(t.name)” is missing or incomplete in the copy")
                }
                // (Not copied again automatically: someone may have deleted or moved them just now.)
                finish(t, .failed(names.count == 1 ? "“\(names[0])” is missing or incomplete in the copy. Resume copies it again."
                    : "\(names.count) files are missing or incomplete in the copy, e.g. “\(names[0])”. Resume copies them again."))
                return
            case .gone:
                t.notVerified = "The copy isn’t there any more. It was moved, renamed or deleted."
                finish(t, .completed)
                return
            case .offline:
                enterWaiting(t, "Connection lost")
                return
            case .unknown(let reason):
                t.notVerified = "The list of files couldn’t be compared: \(reason)"
                finish(t, .completed)
                return
            }
        }
        guard comparesChecksums(t), let copies = t.copies else {
            finish(t, .completed)
            return
        }
        announce(t)
        let all: [CopiedFile]
        do {
            all = try await copiedFiles(t, copies)
        } catch {
            let reachable = await serverReachable()
            guard !Task.isCancelled, t.status == .verifying else { return }
            if reachable {
                t.notVerified = "The files couldn’t be listed: \(error.localizedDescription)"
                finish(t, .completed)
            } else {
                enterWaiting(t, "Connection lost")
            }
            return
        }
        guard !Task.isCancelled, t.status == .verifying else { return }
        let otherSize = Set(t.existingDiffer.map(Spelling.id))
        let left = all.filter { !t.verified.contains($0) && !otherSize.contains(Spelling.id($0.name)) }
        t.filesToVerify = all.count
        t.verifiedFiles = all.count - left.count
        t.bytesToVerify = all.reduce(0) { $0 + $1.size }
        t.verifiedBytes = t.bytesToVerify - left.reduce(0) { $0 + $1.size }

        var different: [String] = [], edited = 0
        var unknown: [(name: String, reason: String)] = []
        var unavailable: String?, offline = false
        let since = t.runStarted
        await withTaskGroup(of: (CopiedFile, CopyCheck.Result).self) { group in
            var next = left.makeIterator()
            func add() {
                guard !Task.isCancelled, unavailable == nil, !offline, let f = next.next() else { return }
                group.addTask { (f, await self.check(f, started: since)) }
            }
            for _ in 0..<3 { add() }
            for await (f, result) in group {
                guard !Task.isCancelled else { break }
                switch result {
                case .same: t.verified.insert(f)
                case .different where t.addsOnly && t.added?.contains(Spelling.id(f.name)) != true:
                    t.existingDiffer.append(f.name)
                case .different(let wasEdited):
                    different.append(f.name)
                    if wasEdited { edited += 1 }
                    AppLog.shared.add(.error, .app, "The copy “\(f.copy.display)” isn’t the same as the original"
                        + (wasEdited ? ", which was changed after the upload began" : ": the MD5 checksums differ"))
                case .unknown(let reason):
                    unknown.append((f.name, reason))
                    AppLog.shared.add(.warning, .app, "“\(f.copy.display)” couldn’t be verified: \(reason)")
                case .unavailable(let reason): if unavailable == nil { unavailable = reason; group.cancelAll() }
                case .offline: offline = true
                case .stopped: break
                }
                t.verifiedFiles += 1
                t.verifiedBytes += f.size
                t.currentFile = f.name
                add()
            }
        }
        guard !Task.isCancelled, t.status == .verifying else { return }     // stopped meanwhile
        if offline {
            enterWaiting(t, "Connection lost")
        } else if let first = different.first {
            t.different = different
            t.copied = nil
            let verb = switch t.kind { case .upload: "uploads"; case .download: "downloads"; default: "copies" }
            let place = if case .mac = copies.copy { "on this Mac" } else { "on the server" }
            let again = "Resume \(verb) \(different.count == 1 ? "it" : "them") again."
            let what = !t.isFolder ? "The copy \(place) isn’t the same as the original"
                : different.count == 1 ? "The copy of “\(first)” \(place) isn’t the same as the original"
                : "\(different.count) of \(all.count) copies \(place) aren’t the same as the originals"
            let why = edited == 0 ? "" : edited == different.count
                ? " (changed on this Mac after the upload began)" : " (\(edited) changed on this Mac after the upload began)"
            finish(t, .failed("\(what)\(why). \(again)"))
        } else {
            if let unavailable {
                t.notVerified = unavailable
            } else if let first = unknown.first {
                t.notVerified = t.isFolder ? "\(unknown.count) of \(all.count) files, e.g. “\(first.name)”: \(first.reason)" : first.reason
            } else {
                t.isVerified = !all.isEmpty && t.existingDiffer.isEmpty
            }
            finish(t, .completed)
        }
    }

    private enum ListResult {
        case complete, missing([String]), offline, unknown(String)
        /// The whole copy is.
        case gone
    }

    /// Whether every file of a folder is in the copy, with the same size. (Other files in the copy don't matter.)
    private func compareLists(_ t: Transfer) async -> ListResult {
        guard case .job(_, let params) = t.engine else { return .complete }
        if case .mac(let folder) = t.copies?.original {
            t.skippedLinks = await Task.detached { CopyCheck.symbolicLinks(in: folder) }.value
        } else if t.kind == .download, let filter = params["_filter"] as? [String: Any] {
            // (Swift takes both ways of writing "ä" for the same: see LocalLinks.rules().)
            t.skippedLinks = Set((filter["ExcludeRule"] as? [String] ?? []).filter { $0.hasSuffix("/**") }).count
        }
        var tries = 0
        while true {
            do {
                guard let client = AppModel.shared.client else { throw RcError(message: "Not connected to rclone.") }
                var (missing, differ, _) = try await listDifferences(t.plan ?? CopyPlan(), params, client) { Task.isCancelled }
                if t.addsOnly {
                    // What was there before the merge may differ, but what it copied may not.
                    let added = t.added ?? []
                    t.existingDiffer = differ.filter { !added.contains(Spelling.id($0)) }.sorted()
                    differ = differ.filter { added.contains(Spelling.id($0)) }
                }
                missing += differ
                if missing.isEmpty { return .complete }
                guard await serverReachable() else { return .offline }
                if let there = try? await copyExists(params, client), !there { return .gone }
                return .missing(missing.sorted())
            } catch {
                if Task.isCancelled { return .offline }                 // not used
                guard await serverReachable() else { return .offline }
                tries += 1
                if tries > 2 { return .unknown(error.localizedDescription) }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    /// When the files in the copy were modified, by their names in the standard way.
    private func modificationDates(_ params: [String: Any], _ client: RcClient, isStopped: @escaping () -> Bool) async throws -> [Data: String] {
        guard try await copyExists(params, client) else { return [:] }
        let status = try await finishedJob("operations/list", [
            "fs": params["dstFs"] ?? "", "remote": "", "_config": ["Checkers": 16],
            "opt": ["recurse": true, "filesOnly": true, "noMimeType": true],
        ], client, isStopped: isStopped)
        guard (status["success"] as? Bool) == true else { throw RcError(message: RcClient.tidy(status["error"] as? String ?? "The folder can’t be listed.")) }
        let files = ((status["output"] as? [String: Any])?["list"] as? [[String: Any]] ?? []).compactMap { e in
            (e["Path"] as? String).map { (Data(Spelling.standard($0).utf8), e["ModTime"] as? String ?? "") }
        }
        return Dictionary(files, uniquingKeysWith: { _, _ in "" })      // "": can't tell
    }

    private static func isReplaced(_ file: String, before: [Data: String], now: [Data: String]) -> Bool {
        let id = Data(Spelling.standard(file).utf8)
        guard let date = now[id], !date.isEmpty, before[id] != "" else { return false }
        return date != before[id]
    }

    /// The files of a folder that aren't in the copy, or have another size there, or (`matching`) the same
    /// one. rclone lists both sides itself, so names and filters work the same way as when it copies them.
    private func listDifferences(_ plan: CopyPlan, _ params: [String: Any], _ client: RcClient, matching: Bool = false,
                                 isStopped: @escaping () -> Bool) async throws -> (missing: [String], differ: [String], same: [String]) {
        var p = params.filter { ["srcFs", "dstFs", "_filter"].contains($0.key) }
        for key in ["oneWay", "missingOnDst", "differ", "error"] { p[key] = true }
        if matching { p["match"] = true }
        p["_config"] = ["SizeOnly": true]
        let runs = plan.runs(p)
        let status = try await finishedJob("operations/check", runs, client, isStopped: isStopped)
        let out = status["output"] as? [String: Any] ?? [:]
        let results = runs.count == 1 ? [out] : out["results"] as? [[String: Any]] ?? []
        guard results.count == runs.count else { throw RcError(message: RcClient.tidy(status["error"] as? String ?? "The folders can’t be compared.")) }
        var missing: [String] = [], differ: [String] = [], same: [String] = []
        for (run, out) in zip(runs, results) {
            func names(_ key: String) -> [String] { out[key] as? [String] ?? [] }
            same += names("match").map { RemotePath.join(run.part.source, $0) }
            if (out["success"] as? Bool) == true { continue }
            let result = out["status"] as? String ?? out["error"] as? String ?? status["error"] as? String ?? ""
            // If a folder couldn't be listed, its files count as missing too. Then the result
            // tells the error instead of the number of differences.
            guard names("error").isEmpty, result.hasSuffix("differences found") else { throw RcError(message: RcClient.tidy(result)) }
            missing += names("missingOnDst").map { RemotePath.join(run.part.source, $0) }
            differ += names("differ").map { RemotePath.join(run.part.source, $0) }
        }
        return (missing, differ, same)
    }

    private func finishedJob(_ method: String, _ params: [String: Any], _ client: RcClient,
                             isStopped: () -> Bool) async throws -> [String: Any] {
        try await finishedJob(method, [(.init(), params)], client, isStopped: isStopped)
    }

    /// Runs a job, waits for it, and returns its status.
    private func finishedJob(_ method: String, _ runs: [(part: CopyPlan.Part, params: [String: Any])], _ client: RcClient,
                             isStopped: () -> Bool) async throws -> [String: Any] {
        let job = try await start(method, runs, client)
        guard let id = (job["jobid"] as? NSNumber)?.intValue else { throw RcError(message: "rclone did not return a job id.") }
        var wait: UInt64 = 100_000_000
        var status: [String: Any]
        repeat {
            try? await Task.sleep(nanoseconds: wait)
            if isStopped() {
                Task { _ = try? await client.call("job/stop", ["jobid": id], quiet: true) }
                throw CancellationError()
            }
            wait = min(1_000_000_000, wait * 3 / 2)
            status = try await client.call("job/status", ["jobid": id])
        } while (status["finished"] as? Bool) != true
        _ = try? await client.call("core/stats-delete", ["group": "job/\(id)"], quiet: true)
        return status
    }

    private func copyExists(_ params: [String: Any], _ client: RcClient) async throws -> Bool {
        guard let copy = params["dstFs"] as? String else { return true }
        guard copy.hasPrefix(RemotePath.rootFs) else { return FileManager.default.fileExists(atPath: copy) }
        let path = String(copy.dropFirst(RemotePath.rootFs.count))
        return try await client.call("operations/stat", ["fs": RemotePath.rootFs, "remote": path], quiet: true)["item"] is [String: Any]
    }

    private func copiedFiles(_ t: Transfer, _ c: Transfer.Copies) async throws -> [CopiedFile] {
        guard t.isFolder else {
            // (If the file is gone, reading it fails later with a clear message.)
            var date = Date.distantPast
            if case .mac(let url) = c.original { date = CopyCheck.modified(url) ?? date }
            let size = [c.original, c.copy].compactMap { if case .mac(let url) = $0 { CopyCheck.size(url) } else { nil } }.first
            return [CopiedFile(name: t.name, original: c.original, copy: c.copy, size: size ?? t.totalBytes, modified: date)]
        }
        let all: [CopiedFile]
        switch c.original {
        case .mac(let folder): all = await Task.detached { CopyCheck.files(in: folder, copiedTo: c.copy) }.value
        case .server(let path):
            guard let client = AppModel.shared.client else { throw RcError(message: "Not connected to rclone.") }
            all = try await CopyCheck.files(on: client, in: path, copiedTo: c.copy)
        }
        // (Swift takes both ways of writing "ä" for the same.)
        var files = c.only.map { only in all.filter { only.contains($0.name) } } ?? all
        if !t.leftOut.isEmpty {
            let leftOut = Set(t.leftOut.map(Spelling.id))
            files.removeAll { leftOut.contains(Spelling.id($0.name)) }
        }
        if case .mac(let folder) = c.copy, case .job(_, let params) = t.engine {
            // What's behind a symbolic link on this Mac was skipped.
            let ignoreCase = LocalLinks(params["_filter"] as? [String: Any]).ignoreCase
            let links = await Task.detached { LocalLinks.rules(for: CopyCheck.symbolicLinkNames(in: folder)) }.value
            let local = LocalLinks(["ExcludeRule": links, "IgnoreCase": ignoreCase])
            files.removeAll { local.cover($0.name) }
        }
        guard case .server(let folder) = c.copy, files.contains(where: { !Spelling.isPlain($0.name) }) else { return files }
        // Where they are on the server, as it's written there.
        guard let client = AppModel.shared.client else { throw RcError(message: "Not connected to rclone.") }
        let there = NameTree(try await CopyCheck.files(on: client, in: folder, copiedTo: c.copy).map(\.name))
        return files.map { f in
            CopiedFile(name: f.name, original: f.original, copy: c.copy.inside(there.resolve(f.name, preferStandard: t.kind == .upload)),
                       size: f.size, modified: f.modified)
        }
    }

    private func check(_ f: CopiedFile, started: Date) async -> CopyCheck.Result {
        let copyDate: Date? = if case .mac(let url) = f.copy { CopyCheck.modified(url) } else { nil }
        switch await CopyCheck.checksums(f.original, f.copy, size: f.size) {
        case .both(let original, let copy):
            if original == copy { return .same }
            if case .mac(let url) = f.original {
                return .different(edited: f.modified > started || CopyCheck.modified(url) != f.modified)
            }
            // A download may be open in an app already: copying it again would lose what was changed.
            if case .mac(let url) = f.copy, CopyCheck.modified(url) != copyDate || copyDate.map({ $0 > started }) == true {
                return .unknown("It was changed on this Mac after the download.")
            }
            return .different(edited: false)
        case .unknown(let reason): return .unknown(reason)
        case .unavailable(let reason): return .unavailable(reason)
        case .offline: return .offline
        case .stopped: return .stopped
        }
    }

    /// HTTP downloads and streams aren't polled like jobs; this keeps their numbers and the totals
    /// fresh while they run.
    private func scheduleTotals() {
        guard totalsTask == nil else { return }
        totalsTask = Task {
            var last = Date()
            while transfers.contains(where: { $0.isRunning && ($0.isHTTP || $0.isStream) }) {
                recomputeTotals()
                try? await Task.sleep(nanoseconds: 500_000_000)
                updateStreams(interval: max(0.1, Date().timeIntervalSince(last)))
                last = Date()
            }
            totalsTask = nil
            recomputeTotals()
        }
    }

    private func finish(_ t: Transfer, _ status: Transfer.Status) {
        guard t.isActive else { return }
        t.status = status
        t.finished = Date()
        t.speed = 0
        t.eta = nil
        t.currentFile = nil
        if status == .completed {
            t.lastError = nil
            if t.totalBytes > 0 { t.bytes = t.totalBytes }
            if t.filesTotal > 0 { t.filesDone = t.filesTotal }
            if t.kind == .download, !t.isPreview, let url = t.localURL {
                // Makes the Downloads stack in the Dock bounce, like Safari does.
                DistributedNotificationCenter.default().post(
                    name: Notification.Name("com.apple.DownloadFileFinished"), object: url.path)
            }
            if UserDefaults.standard.bool(forKey: PrefKey.autoRemoveCompleted), !t.needsAttention {
                Task {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    if t.status == .completed { transfers.removeAll { $0.id == t.id } }
                }
            }
        }
        let message: String? = if case .failed(let m) = status { m } else { nil }
        if t.copied == nil { FolderSizes.shared.touched(t.serverPaths) }       // some of it may have been copied
        switch status {
        case .completed:
            AppLog.shared.add(.info, .app, "\(t.logDescription): done" + (t.totalBytes > 0 ? " (\(Fmt.bytes(t.totalBytes)))" : "")
                + (t.isComplete ? ", all files copied" : "") + (t.isVerified ? ", verified" : ""))
            for name in t.existingDiffer.prefix(20) {
                AppLog.shared.add(.warning, .app, "“\(name)” in “\(t.name)” was there before the merge and is different. It was left alone.")
            }
            if let why = t.notVerified { AppLog.shared.add(.warning, .app, "\(t.logDescription): not verified: \(why)") }
        case .cancelled:
            AppLog.shared.add(.info, .app, "\(t.logDescription): stopped")
        case .failed(let m):
            AppLog.shared.add(.error, .app, "\(t.logDescription): failed: \(m)")
        default:
            break
        }
        // Callbacks (e.g. refreshing the browser) run after every outcome; a resumed transfer runs them again.
        if !t.announced { t.completions.forEach { $0(status == .completed, message) } }
        if t.removeWhenStopped && status != .completed { remove(t) }
        recomputeTotals()
        waitingForConnection = transfers.contains { $0.status == .waiting }
    }

    /// True while some transfer received or sent data in the last few seconds: the server is
    /// clearly reachable, even if a status check is slow because the link is busy.
    var movingData: Bool {
        transfers.contains { $0.isRunning && $0.status != .waiting && Date().timeIntervalSince($0.lastProgress) < 8 }
    }

    private func recomputeTotals() {
        activeCount = transfers.filter { $0.isActive && !$0.isStream }.count
        streamCount = transfers.filter { $0.isActive && $0.isStream }.count
        let running = transfers.filter(\.isRunning)
        totalSpeed = running.reduce(0) { $0 + $1.speed }
        transferringData = running.contains { $0.kind == .download || $0.kind == .upload }
        onlyVerifying = running.isEmpty && transfers.contains { $0.status == .verifying }
    }

    /// "2 transfers, 1 stream" for the status bar.
    var activeSummary: String {
        var parts: [String] = []
        if activeCount > 0 { parts.append("\(activeCount) transfer\(activeCount == 1 ? "" : "s")") }
        if streamCount > 0 { parts.append("\(streamCount) stream\(streamCount == 1 ? "" : "s")") }
        return parts.joined(separator: ", ")
    }
}
