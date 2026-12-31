import AppKit
import Foundation

struct ServerSettings: Codable, Equatable {
    /// Optional friendly name shown in the browser ("Home server").
    var nickname = ""
    var scheme = "http"
    var host = ""
    var port = ""
    var path = ""
    var username = ""
    var vendor = "other"
    var allowSelfSigned = false

    static let vendors: [(id: String, label: String)] = [
        ("other", "Generic WebDAV (Synology, QNAP, …)"),
        ("nextcloud", "Nextcloud"),
        ("owncloud", "ownCloud"),
        ("sharepoint", "SharePoint"),
        ("fastmail", "Fastmail Files"),
        ("rclone", "rclone serve webdav"),
    ]

    var isComplete: Bool { !host.trimmingCharacters(in: .whitespaces).isEmpty }

    /// Lets users paste a full URL like `https://nas.local:5006/dav` into the address field.
    mutating func normalize() {
        nickname = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        port = port.trimmingCharacters(in: .whitespacesAndNewlines)
        path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.contains("://"), let comps = URLComponents(string: host), let h = comps.host {
            if let s = comps.scheme?.lowercased(), s == "http" || s == "https" { scheme = s }
            if let p = comps.port { port = String(p) }
            if !comps.path.isEmpty && comps.path != "/" { path = comps.path }
            host = h
        }
        while host.hasSuffix("/") { host.removeLast() }
    }

    var url: String {
        var s = "\(scheme)://\(host)"
        if !port.isEmpty { s += ":\(port)" }
        let p = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !p.isEmpty { s += "/" + p }
        return s
    }

    var displayName: String {
        let nick = nickname.trimmingCharacters(in: .whitespaces)
        if !nick.isEmpty { return nick }
        return host.isEmpty ? "No server" : host
    }

    /// "topi @ Nasse", or just the server's name when there's no username.
    var accountName: String {
        let user = username.trimmingCharacters(in: .whitespaces)
        return user.isEmpty || !isComplete ? displayName : "\(user) @ \(displayName)"
    }

    init() {}

    /// Tolerant decoding: settings saved by older versions may lack newer fields.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        nickname = try c.decodeIfPresent(String.self, forKey: .nickname) ?? ""
        scheme = try c.decodeIfPresent(String.self, forKey: .scheme) ?? "http"
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try c.decodeIfPresent(String.self, forKey: .port) ?? ""
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        vendor = try c.decodeIfPresent(String.self, forKey: .vendor) ?? "other"
        allowSelfSigned = try c.decodeIfPresent(Bool.self, forKey: .allowSelfSigned) ?? false
    }
}

/// Bytes on the server.
struct Storage: Equatable, Sendable {
    var used: Int64
    var total: Int64
}

enum PrefKey {
    static let server = "serverSettings"
    static let loginMissing = "serverLoginMissing"  // imported settings: the login hasn't been entered yet
    static let askedToImport = "askedToImportSettings"
    static let downloadFolder = "downloadFolder"
    static let transfers = "concurrentTransfers"
    static let autoShowTransfers = "autoShowTransfers"
    static let autoRemoveCompleted = "autoRemoveCompleted"
    static let hideEnabled = "hideFilteredItems"
    static let hidePatterns = "hidePatterns"
    static let hiddenFolders = "hiddenFolders"      // paths of folders hidden with the context menu
    static let showHidden = "showHiddenItems"      // View menu: show everything that is hidden
    static let hideMoves = "hideMoveOperations"
    static let followLinks = "followSymbolicLinks"  // on this Mac: what is uploaded, compared or merged into (never links inside folders)
    static let verifyFolders = "verifyFolders"     // after copying a folder, check that every file is there
    static let checksumSpeed = "checksumSpeed"     // measured: bytes per second the server reads for MD5
    static let verifyTransfers = "verifyUploads"   // compare MD5 checksums after copying (Synology only); once only uploads
    // Compare & Verify: what counts, or is shown.
    static let compareNames = "compareNames"             // of a compared file
    static let compareFolderNames = "compareFolderNames" // of a compared folder
    static let compareSizes = "compareSizes"
    static let compareContents = "compareContents"
    static let compareDates = "compareDates"
    static let searchEnabled = "searchEnabled"
    static let readOnly = "readOnlyMode"
    static let openWith = "openWithApp"            // "" = VLC, "default" = system default app, else an app path
    static let previewLimitMB = "previewLimitMB"   // larger files aren't downloaded for a space-bar preview
    static let deepSearchFolders = "deepSearchFolders"
    static let deepSearchFiles = "deepSearchFiles"
    static let vpnEnabled = "vpnEnabled"
    static let vpnMode = "vpnMode"                  // "always" | "whenNeeded"
    static let vpnConfigName = "vpnConfigName"
    static let vpnUsername = "vpnUsername"
    static let vpnNeedsLogin = "vpnNeedsLogin"
    static let vpnNeedsKeyPassword = "vpnNeedsKeyPassword"
    static let vpnRemotes = "vpnRemotes"
    static let vpnDisconnectOnQuit = "vpnDisconnectOnQuit"
    static let vpnUseServerLogin = "vpnUseServerLogin"     // VPN login = the server's username/password
    static let dsmUseServerLogin = "dsmUseServerLogin"     // DSM login = the server's username/password
    static let dsmUsername = "dsmUsername"
    static let driveEnabled = "synologyDriveEnabled"       // public links with Synology Drive
    static let showLinkSymbols = "showSharedDots"          // link symbols on what is shared in Synology Drive
    static let lanAddress = "dsmAddress"                   // reaches Synology Drive; "" = the server's address with DSM's port
    static let dsmAddress = "dsmWebAddress"                // DSM in a web browser; "" = the LAN address with DSM's port
    static let publicAddress = "dsmPublicAddress"          // put in public links; "" = the VPN server's address

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            transfers: 4,
            autoShowTransfers: true,
            autoRemoveCompleted: false,
            hideEnabled: true,
            hidePatterns: NameFilter.defaultPatterns,
            showHidden: false,
            hideMoves: false,
            followLinks: false,
            verifyFolders: true,
            verifyTransfers: false,
            compareNames: true,
            compareFolderNames: false,
            compareSizes: true,
            compareContents: true,
            compareDates: false,
            searchEnabled: true,
            readOnly: false,
            openWith: "",
            previewLimitMB: PreviewController.defaultLimitMB,
            deepSearchFolders: true,
            deepSearchFiles: true,
            vpnEnabled: false,
            vpnMode: "always",
            vpnDisconnectOnQuit: true,
            vpnUseServerLogin: false,
            dsmUseServerLogin: true,
            driveEnabled: true,
            showLinkSymbols: true,
        ])
    }
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    enum Connection: Equatable {
        case notConfigured
        case connecting
        case connected
        case failed(String)
        /// Disconnected on request: the only state the app doesn't reconnect from by itself.
        case disconnected
    }

    @Published private(set) var settings: ServerSettings
    @Published private(set) var connection: Connection = .notConfigured
    /// Incremented after each successful (re)connect so the browser knows to reload.
    @Published private(set) var connectionID = 0
    @Published private(set) var rcloneVersion = ""
    /// What the splash shows while connecting ("Connecting the VPN…", "Connecting to Home server…").
    @Published private(set) var connectStep = ""

    // Live server status, checked every few seconds while connected.
    @Published private(set) var serverReachable = true
    /// The last status check was slow or unanswered, but transfers are still moving data:
    /// the server is reachable, just busy (a full link delays the check).
    @Published private(set) var serverBusy = false
    @Published private(set) var latencyMs: Int?
    @Published private(set) var lastHealthCheck: Date?
    private var healthTask: Task<Void, Never>?
    /// Nil if the server doesn't tell.
    @Published private(set) var storage: Storage?
    private var lastStorageCheck = Date.distantPast

    let daemon = RcloneDaemon()
    private var connectAttempt = 0
    /// Local read-only HTTP server (rclone `serve http`) used for streaming to VLC and resumable downloads.
    private var streamServer: Task<URL, Error>?
    /// The secret part of stream URLs. It stays the same while the app runs, so a player's URL
    /// keeps working after a reconnect restarts the server.
    private let streamSecret = UUID().uuidString.lowercased()

    var client: RcClient? { daemon.client }
    var isConnected: Bool { connection == .connected }

    private init() {
        PrefKey.registerDefaults()
        if let data = UserDefaults.standard.data(forKey: PrefKey.server),
           let s = try? JSONDecoder().decode(ServerSettings.self, from: data) {
            settings = s
        } else {
            settings = ServerSettings()
        }
        daemon.onUnexpectedExit = { [weak self] message in
            guard let self else { return }
            self.streamServer = nil
            self.connection = .failed(message + "\nReconnecting automatically…")
            AppLog.shared.add(.error, .rclone, message + " (reconnecting automatically)")
            self.scheduleRetry(after: 2)    // the connection is handled by the app, always
        }
    }

    var downloadFolder: URL {
        if let p = UserDefaults.standard.string(forKey: PrefKey.downloadFolder), !p.isEmpty {
            return URL(fileURLWithPath: p, isDirectory: true)
        }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads")
    }

    func startup() {
        if settings.isComplete {
            connection = .connecting
            SplashController.shared.show(hideBrowser: true)
        }
        Task { await connect() }
    }

    func save(_ newSettings: ServerSettings, password: String) {
        var s = newSettings
        s.normalize()
        settings = s
        if let data = try? JSONEncoder().encode(s) {
            UserDefaults.standard.set(data, forKey: PrefKey.server)
        }
        UserDefaults.standard.removeObject(forKey: PrefKey.loginMissing)
        Keychain.savePassword(password)
        SynologySharing.shared.reset()           // checked again once connected
        Task { await connect(password: password) }
    }

    /// Disconnects the server and the VPN on request, and stays disconnected (no automatic
    /// reconnecting) until Connect, a changed server saved in Settings, or the next launch.
    /// Stops running transfers.
    func disconnect() {
        stopServer()
        VPNManager.shared.disconnect()
        connection = .disconnected
        AppLog.shared.add(.info, .app, "Disconnected from \(settings.url) (and the VPN), as asked. Not reconnecting until you connect again.")
    }

    var canReconnect: Bool { settings.isComplete && connection != .connecting }

    /// "Reconnect": connects the server again, the VPN if it's down, and Synology Drive.
    func reconnect() async {
        guard canReconnect else { return }
        // A refused DSM login isn't tried again by itself, but now it was asked for.
        if SynologySharing.shared.sharedItemsProblem != nil { SynologySharing.shared.reset() }
        await connect()
    }

    /// Asks the server how much space is used: after connecting, and when the connection status is
    /// opened. One small request, as the server keeps count; adding up all files would take listing them all.
    func refreshStorage() {
        guard isConnected, let client, storage == nil || Date().timeIntervalSince(lastStorageCheck) > 30 else { return }
        lastStorageCheck = Date()
        let id = connectionID
        Task {
            // WebDAV's own way (RFC 4331). Not every server has it.
            var new: Storage?
            var source = "WebDAV"
            if let r = try? await client.call("operations/about", ["fs": RemotePath.rootFs], quiet: true),
               let used = (r["used"] as? NSNumber)?.int64Value, used >= 0 {
                let total = (r["total"] as? NSNumber)?.int64Value ?? (r["free"] as? NSNumber).map { used + max(0, $0.int64Value) } ?? 0
                if total > 0 && total >= used { new = Storage(used: used, total: total) }
            }
            if new == nil {
                source = "DSM"
                new = await SynologySharing.shared.storage()
            }
            guard id == connectionID, isConnected else { return }
            if let new, storage == nil {
                AppLog.shared.add(.info, .app, "Server space: \(Fmt.bytes(new.used)) of \(Fmt.bytes(new.total)) used (from \(source))")
            }
            if let new { storage = new }         // no answer right now: keep the last one
        }
    }

    private func stopServer() {
        storage = nil
        connectAttempt += 1                      // a connection still in progress is dropped
        retryTask?.cancel()
        retryTask = nil
        healthTask?.cancel()
        healthTask = nil
        TransferManager.shared.cancelAll()
        streamServer = nil
        daemon.stop()
        SynologySharing.shared.reset()
        serverBusy = false
        latencyMs = nil
    }

    /// Before other settings are put in place (imported ones). `connect()` follows.
    func stop(vpnToo: Bool) async {
        stopServer()
        connection = .connecting
        if vpnToo { await VPNManager.shared.disconnectAndWait() }
    }

    /// Imported settings. The password in the Keychain is left as it is.
    func replaceSettings(_ s: ServerSettings, loginMissing: Bool) {
        settings = s
        if let data = try? JSONEncoder().encode(s) { UserDefaults.standard.set(data, forKey: PrefKey.server) }
        UserDefaults.standard.set(loginMissing, forKey: PrefKey.loginMissing)
    }

    /// How long the first answer from the server may take before connecting counts as failed.
    nonisolated static let connectTimeout: TimeInterval = 10
    private static let retryInterval: UInt64 = 10
    private var retryTask: Task<Void, Never>?
    /// Failed attempts in a row that weren't network trouble (wrong password, certificate…).
    private var refusedAttempts = 0

    /// `background`: an automatic retry after a network failure. No splash, no "Connecting…"
    /// state (the browser keeps showing the error until it works), and failures aren't re-logged.
    func connect(password: String? = nil, background: Bool = false) async {
        connectAttempt += 1
        let attempt = connectAttempt
        if !background {
            retryTask?.cancel()
            retryTask = nil
        }
        guard settings.isComplete else {
            connection = .notConfigured
            return
        }
        guard !UserDefaults.standard.bool(forKey: PrefKey.loginMissing) else {
            // Trying without the login would only be refused.
            connection = .failed("Enter your username and password in Settings → Server.")
            return
        }
        healthTask?.cancel()
        let connectStart = Date()
        if !background {
            connectStep = "Connecting to \(settings.displayName)…"
            connection = .connecting
            AppLog.shared.add(.info, .app, "Connecting to \(settings.url)…")
            SplashController.shared.show(hideBrowser: false)   // no-op if the launch splash is already up
        }
        func checkWanted() throws {
            if attempt != connectAttempt && connection == .disconnected { throw CancellationError() }
        }
        /// Disconnected meanwhile: what this attempt has started since then is stopped too.
        func dropped() {
            guard connection == .disconnected else { return }
            daemon.stop()
            VPNManager.shared.disconnect()
        }
        do {
            // The VPN comes first: the server may only be reachable through it.
            let defaultPort = settings.scheme == "https" ? 443 : 80
            try await VPNManager.shared.ensureConnected(host: settings.host, port: Int(settings.port) ?? defaultPort) { [weak self] step in
                self?.connectStep = step
            }
            try checkWanted()
            connectStep = "Connecting to \(settings.displayName)…"
            if !daemon.isRunning || daemon.insecure != settings.allowSelfSigned {
                if daemon.isRunning && TransferManager.shared.activeCount > 0 {
                    throw RcError(message: "Changing the certificate setting restarts rclone. Wait for active transfers to finish, then connect again.")
                }
                try await daemon.start(insecure: settings.allowSelfSigned)
            }
            try checkWanted()
            guard let client else { throw RcError(message: "rclone is not running.") }

            if rcloneVersion.isEmpty, let v = try? await client.call("core/version") {
                rcloneVersion = v["version"] as? String ?? ""
            }
            try await applyTransferSettings()

            // The Keychain can take a moment (or wait for the user to allow access):
            // read it off the main thread so the app stays responsive.
            let keychainStart = Date()
            let pass: String
            if let password {
                pass = password
            } else {
                // (Tests with NASSE_TEST_NO_KEYCHAIN never touch the real Keychain entry.)
                pass = ProcessInfo.processInfo.environment["NASSE_TEST_NO_KEYCHAIN"] != nil ? ""
                    : await Task.detached { Keychain.readPassword() }.value
                let ms = Int(Date().timeIntervalSince(keychainStart) * 1000)
                if ms > 300 { AppLog.shared.add(.info, .app, "Reading the password from the Keychain took \(ms) ms") }
            }
            var params: [String: Any] = ["url": settings.url, "vendor": settings.vendor]
            if !settings.username.isEmpty { params["user"] = settings.username }
            if !pass.isEmpty { params["pass"] = pass }

            // Streaming servers serve the old remote: stop them, they restart on demand.
            _ = try? await client.call("serve/stopall", quiet: true)
            streamServer = nil
            _ = try? await client.call("config/delete", ["name": RemotePath.remoteName], quiet: true)
            try await client.call("config/create", [
                "name": RemotePath.remoteName,
                "type": "webdav",
                "parameters": params,
                "opt": ["obscure": true, "nonInteractive": true],
            ])
            _ = try? await client.call("fscache/clear")

            // Verify credentials and reachability by listing the root, with a deadline:
            // over a dropped VPN rclone's own retries could otherwise take minutes.
            let t0 = Date()
            try await verifyServer(client, timeout: Self.connectTimeout)

            guard attempt == connectAttempt else { return dropped() }
            latencyMs = Int(Date().timeIntervalSince(t0) * 1000)
            serverReachable = true
            serverBusy = false
            lastHealthCheck = Date()
            connection = .connected
            connectionID += 1
            FolderSizes.shared.update()        // those that were still to be done
            AppLog.shared.add(.info, .app, (background ? "Server is back: connected to " : "Connected to ")
                              + "\(settings.url) in \(Int(Date().timeIntervalSince(connectStart) * 1000)) ms (rclone \(rcloneVersion), server answered in \(latencyMs ?? 0) ms)")
            refusedAttempts = 0
            startHealthMonitor()
            storage = nil
            refreshStorage()
            SynologySharing.shared.refresh()
        } catch {
            guard attempt == connectAttempt else { return dropped() }
            // The app always keeps trying by itself. Network trouble is retried every 10 s; anything
            // else (a wrong password, a certificate problem…) more and more slowly, up to every
            // 5 minutes, so the server doesn't block us for too many failed logins.
            let network = Self.isNetworkProblem(error)
            if !network { refusedAttempts += 1 }
            let delay: UInt64 = network ? Self.retryInterval : min(300, 30 << UInt64(min(refusedAttempts - 1, 4)))
            let when = delay < 60 ? "in \(delay) seconds" : "in \(delay / 60) minute\(delay >= 120 ? "s" : "")"
            connection = .failed(Self.describe(error) + "\nTrying again automatically \(when).")
            if !background || !network {
                AppLog.shared.add(.error, .app, "Connection to \(settings.url) failed: \(error.localizedDescription)"
                                  + " (trying again \(when))")
            }
            scheduleRetry(after: delay)
        }
    }

    /// After a failure, quietly try again until it works (e.g. the VPN or the network comes back).
    private func scheduleRetry(after seconds: UInt64) {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard let self, !Task.isCancelled, case .failed = self.connection else { return }
            self.retryTask = nil
            await self.connect(background: true)
        }
    }

    /// Network trouble is worth retrying; a wrong password or address is not.
    private static func isNetworkProblem(_ error: Error) -> Bool {
        let m = error.localizedDescription.lowercased()
        if m.contains("401") || m.contains("403") || m.contains("certificate") { return false }
        return ["didn't answer", "timeout", "timed out", "dial tcp", "no route", "network is unreachable",
                "connection refused", "connection reset", "host is down", "no such host", "eof",
                "didn't connect within", "the vpn stopped"].contains { m.contains($0) }
    }

    /// Lists the server root; throws its error, or a timeout error if there's no answer in time.
    private func verifyServer(_ client: RcClient, timeout: TimeInterval) async throws {
        let result: Result<Void, Error>? = await withTaskGroup(of: Result<Void, Error>?.self) { group in
            group.addTask {
                do {
                    try await client.call("operations/list", ["fs": RemotePath.rootFs, "remote": ""], quiet: true)
                    return .success(())
                } catch {
                    return .failure(error)
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let result else {
            throw RcError(message: "The server didn’t answer within \(Int(timeout)) seconds. Check that the server is on and reachable (VPN, network).")
        }
        try result.get()
    }

    /// How long the server gets to answer a status check before it counts as offline.
    nonisolated static let probeTimeout: TimeInterval = 6
    /// The same while transfers are moving data: a full link can make the check slow.
    nonisolated static let busyProbeTimeout: TimeInterval = 15
    private static let probeInterval: UInt64 = 5

    /// Lists the server root and returns the response time in ms, or nil if it failed or didn't
    /// answer within `timeout`. (Without a deadline, rclone's own retries can take minutes
    /// when a VPN or network silently drops packets.)
    func probeServer(timeout: TimeInterval = AppModel.probeTimeout) async -> Int? {
        guard let client else { return nil }
        let t0 = Date()
        return await withTaskGroup(of: Int?.self) { group in
            group.addTask {
                let ok = (try? await client.call("operations/list", ["fs": RemotePath.rootFs, "remote": ""], quiet: true)) != nil
                return ok ? Int(Date().timeIntervalSince(t0) * 1000) : nil
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()                     // stops the other one (and the HTTP request)
            return first
        }
    }

    /// Checks the server every few seconds so the status in the browser is live.
    private func startHealthMonitor() {
        healthTask?.cancel()
        healthTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: Self.probeInterval * 1_000_000_000)
                guard let self, !Task.isCancelled, self.isConnected else { continue }
                // "Always" VPN: bring it back if it went down, even while the server still answers.
                let vpn = VPNManager.shared
                if vpn.enabled && vpn.mode == .always && !vpn.isUp {
                    let port = Int(self.settings.port) ?? (self.settings.scheme == "https" ? 443 : 80)
                    let host = self.settings.host
                    Task { _ = await vpn.autoConnect(host: host, port: port, reason: "The VPN is down: reconnecting it") }
                }
                let busy = TransferManager.shared.movingData
                let ms = await self.probeServer(timeout: busy ? Self.busyProbeTimeout : Self.probeTimeout)
                guard !Task.isCancelled, self.isConnected else { continue }
                if ms == nil && TransferManager.shared.movingData {
                    // No answer in time, but data is still flowing: busy, not offline.
                    if !self.serverBusy {
                        AppLog.shared.add(.info, .app, "Status check got no answer within \(Int(Self.busyProbeTimeout)) s, "
                                          + "but transfers are still moving data: the server is busy, not offline")
                    }
                    if !self.serverReachable {
                        AppLog.shared.add(.info, .app, "Server is reachable again (transfers are moving data)")
                    }
                    self.serverBusy = true
                    self.serverReachable = true
                    self.latencyMs = nil
                    self.lastHealthCheck = Date()
                    continue
                }
                self.serverBusy = false
                let ok = ms != nil
                if ok != self.serverReachable {
                    AppLog.shared.add(ok ? .info : .warning, .app,
                                      ok ? "Server is reachable again (\(ms ?? 0) ms)"
                                         : "Server is not responding: no answer within \(Int(Self.probeTimeout)) s (\(self.settings.url))")
                }
                self.serverReachable = ok
                self.latencyMs = ms
                self.lastHealthCheck = Date()
                if !ok {
                    NotificationCenter.default.post(name: .nasseServerUnreachable, object: nil)
                    // Maybe the server is only reachable through the VPN (e.g. another VPN client went away).
                    let port = Int(self.settings.port) ?? (self.settings.scheme == "https" ? 443 : 80)
                    if await VPNManager.shared.autoConnect(host: self.settings.host, port: port) {
                        if let ms = await self.probeServer() {
                            self.serverReachable = true
                            self.latencyMs = ms
                            AppLog.shared.add(.info, .app, "Server is reachable again through the VPN (\(ms) ms)")
                        }
                    }
                }
            }
        }
    }

    /// An http://127.0.0.1 URL that streams `path` from the server through rclone. Supports Range requests
    /// (seeking, resuming). The URL contains a random secret, so other local users can't guess it.
    func streamURL(for path: String) async throws -> URL {
        if streamServer == nil {
            streamServer = Task { @MainActor in
                guard let client = self.client else { throw RcError(message: "Not connected.") }
                let secret = self.streamSecret
                let r = try await client.call("serve/start", [
                    "type": "http",
                    "fs": RemotePath.rootFs,
                    "addr": "127.0.0.1:0",
                    "baseurl": "/" + secret,
                    "dir_cache_time": "2s",
                ])
                guard let addr = r["addr"] as? String, let url = URL(string: "http://\(addr)/\(secret)/") else {
                    throw RcError(message: "rclone did not start its streaming server.")
                }
                return url
            }
        }
        do {
            let base = try await streamServer!.value
            return URL(string: RemotePath.urlEncoded(path), relativeTo: base)!.absoluteURL
        } catch {
            streamServer = nil
            throw error
        }
    }

    func applyTransferSettings() async throws {
        guard let client else { return }
        let n = max(1, min(32, UserDefaults.standard.integer(forKey: PrefKey.transfers)))
        try await client.call("options/set", ["main": ["Transfers": n]])
    }

    static func describe(_ error: Error) -> String {
        let msg = error.localizedDescription
        if msg.contains("401") || msg.localizedCaseInsensitiveContains("unauthorized") {
            return "The server rejected the username or password (401 Unauthorized)."
        }
        if msg.localizedCaseInsensitiveContains("certificate") {
            return "TLS certificate problem: \(msg)\nIf your server uses a self-signed certificate, enable “Allow self-signed certificates”."
        }
        if msg.localizedCaseInsensitiveContains("connection refused") {
            return "Connection refused. Check the address, port, and that WebDAV is enabled on the server.\n\(msg)"
        }
        return msg
    }
}
