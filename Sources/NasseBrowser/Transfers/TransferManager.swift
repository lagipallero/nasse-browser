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
    var isActive: Bool { status == .running || status == .waiting }

    var canResume: Bool {
        switch status {
        case .failed, .cancelled: true
        case .completed: isStream      // the player closed it: can be opened again
        default: false
        }
    }

    var isStream: Bool { kind == .stream }

    var isHTTP: Bool {
        if case .http = engine { return true }
        return false
    }

    var fraction: Double? {
        guard totalBytes > 0 else { return nil }
        return min(1, Double(bytes) / Double(totalBytes))
    }

    fileprivate func prepareRun() {
        status = .running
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
    /// Live speeds of running downloads / uploads (moves on the server don't pass through here).
    @Published private(set) var downloadSpeed: Double = 0
    @Published private(set) var uploadSpeed: Double = 0
    @Published private(set) var transferringData = false
    @Published private(set) var waitingForConnection = false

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
    }

    private func enterWaiting(_ t: Transfer, _ message: String) {
        guard t.isRunning else { return }
        t.status = .waiting
        t.lastError = message
        t.speed = 0
        t.eta = nil
        recomputeTotals()
        startConnectionMonitor()
    }
    private var totalsTask: Task<Void, Never>?

    // MARK: Starting

    /// Runs an rclone rc method as an async job.
    @discardableResult
    func startJob(kind: Transfer.Kind, name: String, isFolder: Bool, source: String, destination: String,
                  localURL: URL? = nil, method: String, params: [String: Any],
                  onFinish: ((Bool, String?) -> Void)? = nil) -> Transfer {
        add(Transfer(kind: kind, name: name, isFolder: isFolder, source: source, destination: destination,
                     localURL: localURL, engine: .job(method: method, params: params)), onFinish: onFinish)
    }

    /// Downloads a single file to exactly `dest`, resumable after interruptions.
    @discardableResult
    func startFileDownload(remotePath: String, to dest: URL, onFinish: ((Bool, String?) -> Void)? = nil) -> Transfer {
        add(Transfer(kind: .download, name: RemotePath.name(remotePath), isFolder: false,
                     source: RemotePath.display(remotePath),
                     destination: (dest.path as NSString).abbreviatingWithTildeInPath,
                     localURL: dest, engine: .http(remotePath: remotePath)), onFinish: onFinish)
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

    private func add(_ t: Transfer, onFinish: ((Bool, String?) -> Void)?) -> Transfer {
        if let onFinish { t.completions.append(onFinish) }
        transfers.insert(t, at: 0)
        AppLog.shared.add(.info, .app, "\(t.logDescription): started")
        if UserDefaults.standard.bool(forKey: PrefKey.autoShowTransfers) && t.kind != .move && !t.isPreview {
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
        t.prepareRun()
        recomputeTotals()
        switch t.engine {
        case .job(let method, let params):
            Task {
                guard let client = AppModel.shared.client else {
                    handleFailure(t, "Not connected to rclone.")
                    return
                }
                var p = params
                p["_async"] = true
                do {
                    let r = try await client.call(method, p)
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
            finish(t, .completed)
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
        case .completed:
            break
        }
    }

    private func rerun(_ t: Transfer) {
        if t.kind == .move || t.kind == .copy, UserDefaults.standard.bool(forKey: PrefKey.readOnly) {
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
        transfers.removeAll { $0.status == .completed }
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

            let ok = (job["success"] as? Bool) == true
            let err = (job["error"] as? String) ?? ""
            _ = try? await client.call("core/stats-delete", group, quiet: true)
            if ok {
                finish(t, .completed)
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
            if UserDefaults.standard.bool(forKey: PrefKey.autoRemoveCompleted) {
                Task {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    if t.status == .completed { transfers.removeAll { $0.id == t.id } }
                }
            }
        }
        let message: String? = if case .failed(let m) = status { m } else { nil }
        switch status {
        case .completed:
            AppLog.shared.add(.info, .app, "\(t.logDescription): done" + (t.totalBytes > 0 ? " (\(Fmt.bytes(t.totalBytes)))" : ""))
        case .cancelled:
            AppLog.shared.add(.info, .app, "\(t.logDescription): stopped")
        case .failed(let m):
            AppLog.shared.add(.error, .app, "\(t.logDescription): failed: \(m)")
        default:
            break
        }
        // Callbacks (e.g. refreshing the browser) run after every outcome; a resumed transfer runs them again.
        t.completions.forEach { $0(status == .completed, message) }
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
        downloadSpeed = running.filter { $0.kind == .download || $0.isStream }.reduce(0) { $0 + $1.speed }
        uploadSpeed = running.filter { $0.kind == .upload }.reduce(0) { $0 + $1.speed }
        transferringData = running.contains { $0.kind == .download || $0.kind == .upload }
    }

    /// "2 transfers, 1 stream" for the status bar.
    var activeSummary: String {
        var parts: [String] = []
        if activeCount > 0 { parts.append("\(activeCount) transfer\(activeCount == 1 ? "" : "s")") }
        if streamCount > 0 { parts.append("\(streamCount) stream\(streamCount == 1 ? "" : "s")") }
        return parts.joined(separator: ", ")
    }
}
