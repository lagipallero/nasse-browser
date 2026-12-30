import Darwin
import Foundation
import Network
import VPNConfig

/// Connects an OpenVPN tunnel before the server, through the root-owned helper (set up once), and
/// follows it through openvpn's management socket: state, addresses, traffic, log, login prompts.
@MainActor
final class VPNManager: ObservableObject {
    static let shared = VPNManager()

    enum State: Equatable {
        case off                        // VPN not used
        case notNeeded                  // "only when needed" and the server answered without it
        case disconnected
        case connecting(String)         // step, e.g. "Waiting for the server"
        case connected
        case reconnecting(String)
        case failed(String)
    }

    enum Mode: String {
        case always, whenNeeded
    }

    nonisolated static let helperPath = "/Library/PrivilegedHelperTools/local.nasse-browser/vpn-helper"
    // Tests only: run the helper unprivileged in a scratch folder instead of through sudo.
    nonisolated static let testRoot = ProcessInfo.processInfo.environment["NASSE_VPN_TEST_ROOT"]
    nonisolated static let testHelper = ProcessInfo.processInfo.environment["NASSE_VPN_TEST_HELPER"]
    static var socketPath: String { "\(testRoot ?? "")/var/run/local.nasse-browser/vpn-\(getuid()).sock" }
    static var configURL: URL {
        if let testRoot { return URL(fileURLWithPath: testRoot + "/app-config/config.ovpn") }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("nasse-browser/vpn/config.ovpn")
    }

    @Published private(set) var state: State = .off
    @Published private(set) var localIP: String?
    @Published private(set) var server: String?
    @Published private(set) var bytesIn: Int64 = 0
    @Published private(set) var bytesOut: Int64 = 0
    @Published private(set) var connectedSince: Date?
    /// nil = not checked yet. "ok" text from the helper when it's set up.
    @Published private(set) var helperStatus: String?
    @Published private(set) var helperInstalled = false

    private var client: ManagementClient?
    private var waiter: CheckedContinuation<Void, Error>?
    private var startedByUs = false
    private var loginRefused = false
    private var stopping = false

    private var defaults: UserDefaults { .standard }
    var enabled: Bool { defaults.bool(forKey: PrefKey.vpnEnabled) }
    var mode: Mode { Mode(rawValue: defaults.string(forKey: PrefKey.vpnMode) ?? "") ?? .always }
    var configName: String { defaults.string(forKey: PrefKey.vpnConfigName) ?? "" }
    var hasConfig: Bool { FileManager.default.fileExists(atPath: Self.configURL.path) }
    var isUp: Bool { state == .connected }
    /// The VPN server's name from the config (e.g. vpn.example.com), else the address it connected to.
    var serverName: String? {
        let first = (defaults.string(forKey: PrefKey.vpnRemotes) ?? "").split(separator: ",").first
        if let host = first?.split(separator: " ").first, !host.isEmpty { return String(host) }
        return server?.split(separator: ":").first.map(String.init)
    }

    /// "Use the same username and password as the server login".
    var usesServerLogin: Bool { defaults.bool(forKey: PrefKey.vpnUseServerLogin) }
    var vpnUsername: String {
        usesServerLogin ? AppModel.shared.settings.username : (defaults.string(forKey: PrefKey.vpnUsername) ?? "")
    }

    var stateText: String {
        switch state {
        case .off: "Off"
        case .notNeeded: "Not needed: the server answers without it"
        case .disconnected: "Disconnected"
        case .connecting(let step): step
        case .connected: "Connected"
        case .reconnecting(let step): step
        case .failed(let message): "Failed: \(message)"
        }
    }

    /// For the status dot: nil when the VPN isn't in use.
    var problem: Bool {
        switch state {
        case .failed, .reconnecting, .disconnected: enabled
        default: false
        }
    }

    // MARK: - Config

    /// Reads a .ovpn file (and the certificate/key files it names), checks it, and keeps the
    /// prepared copy in Application Support. Returns what was found, for the settings tab.
    /// `confirmServerCheck` is asked whether to add a check for the given server name if the config has none.
    @discardableResult
    func importConfig(from url: URL, confirmServerCheck: (String) -> Bool) throws -> OpenVPNConfig.Prepared {
        let text = try String(contentsOf: url, encoding: .utf8)
        let prepared = try OpenVPNConfig.prepare(text, baseDirectory: url.deletingLastPathComponent())
        var configText = prepared.text
        var checkNote = ""
        if case .missing(let suggested) = prepared.serverCheck {
            if let name = suggested, confirmServerCheck(name) {
                configText = OpenVPNConfig.addingServerCheck(configText, name: name)
                checkNote = "; added a server check: verify-x509-name \(name) name"
            } else {
                checkNote = "; it has no server check"
            }
        }
        try keep(prepared, text: configText, name: url.lastPathComponent, note: checkNote)
        return prepared
    }

    /// The config from a settings file. It has everything in it, and was checked when it was first chosen.
    func importConfig(text: String, name: String) throws {
        let prepared = try OpenVPNConfig.prepare(text, baseDirectory: FileManager.default.temporaryDirectory)
        try keep(prepared, text: prepared.text, name: name, note: prepared.serverCheck == .notMissing ? "" : "; it has no server check")
    }

    private func keep(_ prepared: OpenVPNConfig.Prepared, text: String, name: String, note: String) throws {
        let dest = Self.configURL
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: dest, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: dest.path)
        defaults.set(name, forKey: PrefKey.vpnConfigName)
        defaults.set(prepared.needsCredentials, forKey: PrefKey.vpnNeedsLogin)
        defaults.set(prepared.needsKeyPassword, forKey: PrefKey.vpnNeedsKeyPassword)
        defaults.set(prepared.remotes.joined(separator: ", "), forKey: PrefKey.vpnRemotes)
        AppLog.shared.add(.info, .vpn, "Imported VPN config “\(name)” (servers: \(prepared.remotes.joined(separator: ", ")))"
                          + (prepared.removed.isEmpty ? "" : "; removed: \(prepared.removed.joined(separator: "; "))") + note)
    }

    // MARK: - Helper (one-time setup)

    /// Whether the helper is installed and the password-free rule works.
    func checkHelper() async {
        let r = await Self.runSudo(["check"])
        helperInstalled = r.status == 0
        helperStatus = r.status == 0 ? r.out.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }

    /// The helper version this app expects ("vpn-helper 2"); older ones still work but
    /// report less when openvpn fails to start.
    static let currentHelperVersion = "2"
    var helperOutdated: Bool {
        guard let s = helperStatus, helperInstalled else { return false }
        return !s.hasPrefix("nasse-browser vpn-helper \(Self.currentHelperVersion);")
    }

    private var lastAutoConnect = Date.distantPast
    private var autoConnectFailures = 0

    /// If the VPN is on but not up, try bringing it up: at most every 30 seconds, and more slowly
    /// (up to every 5 minutes) while it keeps failing, so a VPN server doesn't block us for too
    /// many failed logins. Returns true if the VPN came up.
    func autoConnect(host: String, port: Int, reason: String = "The server isn't answering: connecting the VPN") async -> Bool {
        let wait = min(300, 30.0 * pow(2, Double(min(autoConnectFailures, 4))))
        guard enabled, !isUp, Date().timeIntervalSince(lastAutoConnect) > wait else { return false }
        if case .connecting = state { return false }
        if case .reconnecting = state { return false }     // openvpn is already retrying by itself
        lastAutoConnect = Date()
        AppLog.shared.add(.info, .vpn, reason)
        do {
            try await ensureConnected(host: host, port: port) { _ in }
        } catch {}
        autoConnectFailures = isUp || state == .notNeeded ? 0 : autoConnectFailures + 1
        return isUp
    }

    static func homebrewOpenVPN() -> String? {
        ["/opt/homebrew/sbin/openvpn", "/usr/local/sbin/openvpn", "/opt/homebrew/opt/openvpn/sbin/openvpn",
         "/usr/local/opt/openvpn/sbin/openvpn"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Installs the helper with administrator rights (macOS shows its password dialog once).
    func installHelper() async throws {
        guard let openvpn = Self.homebrewOpenVPN() else {
            throw VPNError("openvpn isn't installed. Install it with Homebrew: brew install openvpn")
        }
        guard let helper = Bundle.main.url(forAuxiliaryExecutable: "vpn-helper")?.path,
              let script = Bundle.main.path(forResource: "vpn-setup", ofType: "sh") else {
            throw VPNError("This copy of nasse-browser doesn't include the VPN helper.")
        }
        try await Self.runAsAdmin(["/bin/sh", script, "install", helper, openvpn, String(getuid())],
                                  prompt: "nasse-browser wants to set up its VPN helper.")
        AppLog.shared.add(.info, .vpn, "VPN helper installed")
        await checkHelper()
    }

    func uninstallHelper() async throws {
        disconnect()
        guard let script = Bundle.main.path(forResource: "vpn-setup", ofType: "sh") else {
            throw VPNError("This copy of nasse-browser doesn't include the VPN setup script.")
        }
        try await Self.runAsAdmin(["/bin/sh", script, "uninstall", String(getuid())],
                                  prompt: "nasse-browser wants to remove its VPN helper.")
        AppLog.shared.add(.info, .vpn, "VPN helper removed")
        await checkHelper()
    }

    // MARK: - Connecting

    /// Called before connecting to the server. Returns when the tunnel is up (or not needed);
    /// throws with a readable reason otherwise.
    /// `force`: connect even if "only when needed" would skip it (the Connect button).
    func ensureConnected(host: String, port: Int, force: Bool = false, onStep: @escaping (String) -> Void) async throws {
        guard enabled || force else {
            if state != .off { disconnect(); state = .off }
            return
        }
        if isUp { return }
        if mode == .whenNeeded && !force {
            onStep("Checking whether the VPN is needed…")
            if await Self.tcpReachable(host: host, port: port, timeout: 3) {
                state = .notNeeded
                AppLog.shared.add(.info, .vpn, "VPN not needed: \(host):\(port) answers without it")
                return
            }
        }
        guard hasConfig else { throw VPNError("No VPN config chosen. Choose an .ovpn file in Settings → VPN.") }
        if defaults.bool(forKey: PrefKey.vpnNeedsLogin) && vpnUsername.isEmpty {
            throw VPNError(usesServerLogin
                ? "The VPN uses the server login, but no server username is set (Settings → Server)."
                : "This VPN needs a username and password. Enter them in Settings → VPN.")
        }

        state = .connecting("Starting the VPN…")
        onStep("Connecting the VPN…")
        loginRefused = false

        // A tunnel from an earlier run may still be up: take it over.
        if let c = ManagementClient(path: Self.socketPath) {
            attach(c)
        } else {
            // Configs imported before an option was known to be outdated get fixed here too.
            let modern = OpenVPNConfig.modernize(try String(contentsOf: Self.configURL, encoding: .utf8))
            if !modern.changes.isEmpty {
                try? Data(modern.text.utf8).write(to: Self.configURL, options: .atomic)
                AppLog.shared.add(.info, .vpn, "Updated the VPN config: \(modern.changes.joined(separator: "; "))")
            }
            let r = await Self.runSudo(["connect"], stdin: modern.text)
            guard r.status == 0 else {
                if r.err.contains("password is required") || r.err.contains("not allowed") || r.status == 1 && !helperInstalledQuick() {
                    helperInstalled = false
                    throw VPNError("The VPN helper isn't set up. Use “Set Up VPN Helper…” in Settings → VPN (one time, needs your password).")
                }
                let message = Self.cleanHelperError(r.err)
                AppLog.shared.add(.error, .vpn, "Couldn't start the VPN: \(message)")
                state = .failed(message)
                throw VPNError(message)
            }
            startedByUs = true
            guard let c = ManagementClient(path: Self.socketPath) else {
                throw VPNError("openvpn started, but its control socket can't be opened.")
            }
            attach(c)
        }

        let timeout = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 45_000_000_000)
            guard !Task.isCancelled else { return }
            self?.finishWait(.failure(VPNError("The VPN didn't connect within 45 seconds.")))
        }
        defer { timeout.cancel() }
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                if state == .connected { cont.resume() } else { waiter = cont }
            }
        } catch {
            let message = (error as? VPNError)?.message ?? error.localizedDescription
            disconnect()
            state = .failed(message)
            AppLog.shared.add(.error, .vpn, "VPN connection failed: \(message)")
            throw VPNError(message)
        }
        onStep("VPN connected")
    }

    /// Stops the tunnel through the management socket (no password needed).
    func disconnect() {
        guard let c = client else {
            if FileManager.default.fileExists(atPath: Self.socketPath) {
                Task.detached { _ = await Self.runSudo(["disconnect"]) }
            }
            if state != .off && state != .notNeeded { state = enabled ? .disconnected : .off }
            return
        }
        stopping = true
        c.send("signal SIGTERM")
        AppLog.shared.add(.info, .vpn, "Disconnecting the VPN")
        startedByUs = false
    }

    /// Disconnects and waits until the tunnel has closed (a few seconds at most).
    func disconnectAndWait() async {
        guard client != nil else { return disconnect() }
        disconnect()
        for _ in 0..<50 where client != nil { try? await Task.sleep(nanoseconds: 100_000_000) }
    }

    /// For quitting: disconnect if the app started the tunnel and the setting says so.
    func disconnectOnQuit() {
        guard defaults.bool(forKey: PrefKey.vpnDisconnectOnQuit), client != nil else { return }
        client?.send("signal SIGTERM")
        usleep(200_000)
    }

    private func helperInstalledQuick() -> Bool {
        Self.testHelper != nil || FileManager.default.isExecutableFile(atPath: Self.helperPath)
    }

    private func attach(_ c: ManagementClient) {
        client?.close()
        client = c
        stopping = false
        c.onLine = { [weak self] line in self?.handle(line) }
        c.onClose = { [weak self] in self?.closed(c) }
        c.start()
        for cmd in ["state on all", "log on", "bytecount 2", "hold release"] { c.send(cmd) }
    }

    private func closed(_ c: ManagementClient) {
        guard client === c else { return }
        client = nil
        localIP = nil
        bytesIn = 0
        bytesOut = 0
        connectedSince = nil
        let reason = loginRefused ? "The VPN server refused the username or password." : "The VPN stopped."
        if case .connecting = state {
            finishWait(.failure(VPNError(reason)))
            state = .failed(reason)
        } else if state == .connected || { if case .reconnecting = state { return true } else { return false } }() {
            state = enabled ? .disconnected : .off
            AppLog.shared.add(.warning, .vpn, "The VPN tunnel closed")
        }
    }

    private func finishWait(_ result: Result<Void, Error>) {
        guard let w = waiter else { return }
        waiter = nil
        w.resume(with: result)
    }

    // MARK: - Management protocol

    private func handle(_ line: String) {
        if line.hasPrefix(">HOLD:") {
            // openvpn holds again after every restart (e.g. a dropped connection), not only at
            // start: let it carry on unless the user is disconnecting.
            if !stopping { client?.send("hold release") }
        } else if line.hasPrefix(">STATE:") {
            applyState(String(line.dropFirst(7)))
        } else if line.hasPrefix(">BYTECOUNT:") {
            let parts = line.dropFirst(11).split(separator: ",")
            if parts.count == 2 {
                bytesIn = Int64(parts[0]) ?? bytesIn
                bytesOut = Int64(parts[1]) ?? bytesOut
            }
        } else if line.hasPrefix(">LOG:") {
            // >LOG:time,flags,message
            // Keep empty fields: the flags field is often empty ("time,,message").
            let parts = line.dropFirst(5).split(separator: ",", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 3 else { return }
            let level: AppLog.Level = parts[1].contains("F") ? .error : parts[1].contains("W") ? .warning : .info
            AppLog.shared.add(level, .vpn, parts[2])
            if parts[2].contains("VERIFY X509NAME ERROR") {
                // openvpn would keep retrying until the timeout; say what's wrong instead.
                finishWait(.failure(VPNError("The VPN server's name doesn't match the one the config expects (verify-x509-name), so the connection was refused. If you're sure it's the right server, choose the .ovpn file again in Settings → VPN and don't add the server check, or correct the name in the file.")))
            }
        } else if line.hasPrefix(">PASSWORD:") {
            password(String(line.dropFirst(10)))
        } else if line.hasPrefix(">FATAL:") {
            let msg = String(line.dropFirst(7))
            AppLog.shared.add(.error, .vpn, msg)
            finishWait(.failure(VPNError("VPN error: \(msg)")))
            state = .failed(msg)
        } else if !line.hasPrefix(">"), line.split(separator: ",").count >= 2,
                  let first = line.split(separator: ",").first, Int(first) != nil {
            applyState(line)   // history lines printed by "state on all"
        }
    }

    /// time,STATE,description,local ip,remote ip,remote port,…
    private func applyState(_ s: String) {
        let f = s.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard f.count >= 2 else { return }
        let name = f[1]
        let desc = f.count > 2 ? f[2] : ""
        switch name {
        case "CONNECTED":
            if desc == "SUCCESS" || desc.isEmpty {
                localIP = f.count > 3 && !f[3].isEmpty ? f[3] : localIP
                if f.count > 5, !f[4].isEmpty { server = "\(f[4]):\(f[5])" }
                if state != .connected {
                    connectedSince = Date()
                    AppLog.shared.add(.info, .vpn, "VPN connected" + (localIP.map { " (address \($0))" } ?? "")
                                      + (server.map { " to \($0)" } ?? ""))
                }
                state = .connected
                finishWait(.success(()))
            } else {
                state = .failed("Connected with errors: \(desc)")
            }
        case "RECONNECTING":
            if state == .connected {
                state = .reconnecting(desc.isEmpty ? "Reconnecting…" : "Reconnecting (\(desc))…")
                AppLog.shared.add(.warning, .vpn, "VPN reconnecting (\(desc))")
            }
        case "EXITING":
            if desc.lowercased().contains("auth") { loginRefused = true }
        default:
            let steps = ["CONNECTING": "Connecting to the server…", "WAIT": "Waiting for the server…",
                         "AUTH": "Logging in…", "GET_CONFIG": "Getting the configuration…",
                         "ASSIGN_IP": "Assigning the address…", "ADD_ROUTES": "Adding routes…",
                         "RESOLVE": "Looking up the server…", "TCP_CONNECT": "Connecting to the server…",
                         "AUTH_PENDING": "Waiting for login approval…"]
            if let text = steps[name] {
                if case .reconnecting = state { state = .reconnecting(text) } else if state != .connected { state = .connecting(text) }
            }
        }
    }

    private func password(_ request: String) {
        guard let c = client else { return }
        if request.hasPrefix("Verification Failed") {
            loginRefused = true
            let msg = request.contains("Private Key") ? "The private key password is wrong." : "The VPN server refused the username or password."
            AppLog.shared.add(.error, .vpn, msg)
            finishWait(.failure(VPNError(msg)))
            state = .failed(msg)
            return
        }
        if request.contains("'Auth'") {
            let user = vpnUsername
            let pass = usesServerLogin ? Keychain.readPassword() : Keychain.readSecret(account: "vpn-password")
            guard !user.isEmpty else {
                finishWait(.failure(VPNError("This VPN needs a username and password. Enter them in Settings → VPN.")))
                c.send("signal SIGTERM")
                return
            }
            c.send("username \"Auth\" \(Self.quote(user))")
            c.send("password \"Auth\" \(Self.quote(pass))")
        } else if request.contains("'Private Key'") {
            c.send("password \"Private Key\" \(Self.quote(Keychain.readSecret(account: "vpn-key-password")))")
        } else if request.contains("'HTTP Proxy'") {
            finishWait(.failure(VPNError("The VPN's HTTP proxy asks for a password, which isn't supported.")))
            c.send("signal SIGTERM")
        }
    }

    /// Management-interface string quoting.
    static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    // MARK: - Running things

    struct RunResult: Sendable { let status: Int32; let out: String; let err: String }

    nonisolated static func runSudo(_ args: [String], stdin: String? = nil) async -> RunResult {
        await Task.detached {
            if let testHelper { return run(testHelper, args, stdin: stdin) }
            return run("/usr/bin/sudo", ["-n", helperPath] + args, stdin: stdin)
        }.value
    }

    nonisolated static func run(_ tool: String, _ args: [String], stdin: String? = nil) -> RunResult {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe(), err = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardError = err
        p.standardInput = inp
        do { try p.run() } catch { return RunResult(status: -1, out: "", err: error.localizedDescription) }
        if let stdin { inp.fileHandleForWriting.writeIgnoringClosedPipe(stdin) }
        try? inp.fileHandleForWriting.close()
        let o = out.fileHandleForReading.readDataToEndOfFile()
        let e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return RunResult(status: p.terminationStatus, out: String(decoding: o, as: UTF8.self), err: String(decoding: e, as: UTF8.self))
    }

    /// Runs a command as root via macOS's administrator password dialog.
    nonisolated static func runAsAdmin(_ argv: [String], prompt: String) async throws {
        func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        func asq(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        let shell = argv.map(shq).joined(separator: " ") + " 2>&1"
        let script = "do shell script \(asq(shell)) with prompt \(asq(prompt)) with administrator privileges"
        let r = await Task.detached { run("/usr/bin/osascript", ["-e", script]) }.value
        guard r.status == 0 else {
            if r.err.contains("-128") { throw VPNError("Cancelled.") }
            throw VPNError(r.err.replacingOccurrences(of: #"^\d+:\d+: execution error: "#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    static func cleanHelperError(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.hasPrefix("vpn-helper: ") ? String(t.dropFirst(12)) : (t.isEmpty ? "The VPN helper failed." : t)
    }

    /// Can we open a TCP connection to host:port within `timeout`? (Used for "only when needed".)
    nonisolated static func tcpReachable(host: String, port: Int, timeout: TimeInterval) async -> Bool {
        guard let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return false }
        let conn = NWConnection(host: NWEndpoint.Host(host), port: p, using: .tcp)
        let box = OnceBox()
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            conn.stateUpdateHandler = { st in
                switch st {
                case .ready: if box.claim() { conn.cancel(); cont.resume(returning: true) }
                case .failed, .cancelled: if box.claim() { cont.resume(returning: false) }
                case .waiting: if box.claim() { conn.cancel(); cont.resume(returning: false) }
                default: break
                }
            }
            conn.start(queue: .global())
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if box.claim() { conn.cancel(); cont.resume(returning: false) }
            }
        }
    }
}

struct VPNError: LocalizedError {
    let message: String
    init(_ m: String) { message = m }
    var errorDescription: String? { message }
}

private final class OnceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
