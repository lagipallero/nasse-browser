import AppKit

/// Public links with Synology Drive. Finds out by itself whether the server is a Synology NAS (only
/// then the browser offers to share), and logs in to DSM when a link is needed.
@MainActor
final class SynologySharing: ObservableObject {
    static let shared = SynologySharing()

    enum Status: Equatable {
        case unknown
        case checking
        /// A Synology NAS. `drive`: Synology Drive Server is installed and running.
        case synology(drive: Bool)
        case notSynology
        /// DSM didn't answer; checked again automatically.
        case unreachable(String)
    }

    @Published private(set) var status: Status = .unknown
    var isSynology: Bool {
        if case .synology = status { return true }
        return false
    }

    /// What is shared in Synology Drive, by Drive path; true if it has a public link. Shown as link
    /// symbols in the browser.
    @Published private(set) var sharedItems: [String: Bool] = [:] {
        didSet { if sharedItems != oldValue { BrowserController.shared.updateSharedMarks() } }
    }
    /// Why the shared items can't be listed; shown in Settings and in the connection status.
    @Published private(set) var sharedItemsProblem: String?
    /// For the connection status.
    @Published private(set) var isLoggedIn = false
    /// How DSM's 2-factor login went.
    enum TwoFactor {
        case unknown, notNeeded, codeNeeded
        /// DSM remembers this Mac and doesn't ask for a code.
        case remembered
        /// A code was accepted, but DSM will ask again.
        case accepted
    }
    @Published private(set) var twoFactor = TwoFactor.unknown
    /// DSM refused the login, and it isn't tried again by itself.
    var isLoginRefused: Bool { loginRefused }

    /// Logged in before, but the last request got no answer.
    @Published private(set) var isNotAnswering = false

    /// What a session with DSM depends on; a change means starting over.
    private struct Config: Equatable {
        var url: URL
        var allowSelfSigned: Bool
        var user: String
        var usesServerLogin: Bool
    }

    private var client: DSMClient?
    private var clientConfig: Config?
    private var checkTask: Task<Void, Never>?
    private var loginTask: Task<DSMClient, Error>?
    /// DSM refused the login: not tried again in the background, as DSM blocks computers after
    /// too many failed logins.
    private var loginRefused = false
    /// Why this session can't calculate checksums.
    private var md5Problem: String?
    private var sharedTask: Task<Void, Never>?
    private var sharedAgain = false
    private var lastSharedCheck = Date.distantPast
    /// Counts links made and removed here, so an older list doesn't undo them.
    private var linkChanges = 0
    private var app: AppModel { .shared }
    private var defaults: UserDefaults { .standard }

    private init() {}

    // MARK: Settings

    var isEnabled: Bool { defaults.bool(forKey: PrefKey.driveEnabled) }

    var usesServerLogin: Bool { defaults.bool(forKey: PrefKey.dsmUseServerLogin) }

    var username: String {
        (usesServerLogin ? app.settings.username : defaults.string(forKey: PrefKey.dsmUsername) ?? "")
            .trimmingCharacters(in: .whitespaces)
    }

    private func setting(_ key: String) -> String? {
        let text = (defaults.string(forKey: key) ?? "").trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    /// Where the app reaches Synology Drive: the LAN address in Settings, or else `defaultLANURL`.
    var lanURL: URL? {
        guard app.settings.isComplete else { return nil }
        guard let custom = setting(PrefKey.lanAddress) else { return defaultLANURL }
        return SynologyAddress.url(from: custom, scheme: app.settings.scheme, dsmPorts: true)
    }

    /// The server's own address, with DSM's port.
    var defaultLANURL: URL? {
        SynologyAddress.url(from: app.settings.host, scheme: app.settings.scheme, dsmPorts: true)
    }

    /// DSM in a web browser: the DSM address in Settings, or else `defaultDSMURL`.
    var dsmURL: URL? {
        guard let custom = setting(PrefKey.dsmAddress) else { return defaultDSMURL }
        // An address typed with https:// is complete as it is; a bare name gets DSM's port.
        return SynologyAddress.url(from: custom, scheme: app.settings.scheme, dsmPorts: !custom.contains("://"))
    }

    /// The LAN address with DSM's port.
    var defaultDSMURL: URL? {
        guard let lanURL, var c = URLComponents(url: lanURL, resolvingAgainstBaseURL: false) else { return nil }
        if !c.path.isEmpty {                 // e.g. https://nas/drive, which opens only Synology Drive
            c.path = ""
            c.port = c.scheme == "https" ? 5001 : 5000
        }
        return c.url
    }

    /// What public links start with: opens Synology Drive from the internet.
    var publicAddress: URL? {
        SynologyAddress.url(from: setting(PrefKey.publicAddress) ?? defaultPublicAddress ?? "", dsmPorts: false)
    }

    /// The VPN server's address: it's often the NAS itself.
    var defaultPublicAddress: String? {
        guard VPNManager.shared.enabled, let host = VPNManager.shared.serverName, !SynologyAddress.isPrivate(host: host) else { return nil }
        return "https://\(host)"
    }

    private var config: Config? {
        guard isEnabled else { return nil }
        return lanURL.map { Config(url: $0, allowSelfSigned: app.settings.allowSelfSigned, user: username, usesServerLogin: usesServerLogin) }
    }

    // MARK: Finding a Synology NAS

    /// Checks whether the server is a Synology NAS: after connecting, and after the settings
    /// changed. If DSM doesn't answer, it tries again by itself, less and less often.
    func refresh() {
        checkTask?.cancel()
        guard app.isConnected, let config else {
            reset()
            return
        }
        if config != clientConfig {
            reset()
            status = .checking
        } else if !isSynology {
            status = .checking
        }
        checkTask = Task { [weak self] in
            var delay: UInt64 = 30
            while !Task.isCancelled, let self, self.app.isConnected {
                if await self.check() { return }
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                delay = min(300, delay * 2)
            }
        }
    }

    /// Returns false if there was no answer.
    private func check() async -> Bool {
        guard let c = currentClient() else { return true }
        let old = status
        let new: Status
        do {
            new = .synology(drive: try await c.discover())
        } catch is DSMError {
            new = .notSynology
        } catch {
            new = .unreachable(error.localizedDescription)
        }
        guard !Task.isCancelled, c === client else { return true }
        if case .unreachable = new {
            // A NAS found earlier is still one, even if it doesn't answer right now.
            if !isSynology { status = new }
            return false
        }
        status = new
        if new != old, case .synology(let drive) = new {
            AppLog.shared.add(.info, .app, "The server is a Synology NAS" + (drive ? " with Synology Drive: public links are available" : " without Synology Drive"))
        }
        refreshSharedItems()
        return true
    }

    /// Forgets the DSM session (disconnected, turned off, or the login changed).
    func reset() {
        checkTask?.cancel()
        checkTask = nil
        sharedTask?.cancel()
        sharedTask = nil
        sharedAgain = false
        lastSharedCheck = .distantPast
        loginTask = nil
        loginRefused = false
        md5Problem = nil
        sharedItems = [:]
        sharedItemsProblem = nil
        isLoggedIn = false
        isNotAnswering = false
        twoFactor = .unknown
        client = nil
        clientConfig = nil
        status = .unknown
    }

    private func currentClient() -> DSMClient? {
        guard let config else { return nil }
        if let client, clientConfig == config { return client }
        let c = DSMClient(base: config.url, allowSelfSigned: config.allowSelfSigned)
        client = c
        clientConfig = config
        return c
    }

    // MARK: Logging in

    /// The DSM session, logged in if it wasn't yet. `background`: nobody asked for it just now, so
    /// it never asks for a 2-factor code.
    /// `needsDrive`: Synology Drive has to be there.
    private func loggedInClient(background: Bool = false, needsDrive: Bool = true) async throws -> DSMClient {
        // One login at a time. If the one going on fails, the user's own request still tries itself.
        if let running = loginTask {
            do {
                let c = try await running.value
                if c === client { return c }
                if background { throw CancellationError() }
            } catch DSMError.driveMissing where !needsDrive {
                // It only failed because it was for Synology Drive. The first one here tries itself.
                if let again = loginTask, again != running { return try await again.value }
            } catch where background {
                throw needsDrive ? CancellationError() : error
            } catch {}
        }
        let task = Task { try await logIn(background: background, needsDrive: needsDrive) }
        loginTask = task
        defer { if loginTask == task { loginTask = nil } }
        let c = try await task.value
        if c === client {
            if !isLoggedIn {
                isLoggedIn = true
                app.refreshStorage()
            }
            if loginRefused {
                loginRefused = false
                refreshSharedItems()
            }
        }
        return c
    }

    private func logIn(background: Bool, needsDrive: Bool) async throws -> DSMClient {
        guard isEnabled else { throw DSMError.message("Synology Drive is turned off in Settings → Sharing.") }
        guard let config, let c = currentClient() else {
            throw DSMError.message("The LAN address isn’t valid. Check it in Settings → Sharing.")
        }
        if await c.isLoggedIn { return c }
        guard !config.user.isEmpty else {
            throw DSMError.message(config.usesServerLogin
                ? "No server username is set (Settings → Server)."
                : "No DSM username is set (Settings → Sharing).")
        }
        let hasDrive = try await c.discover()
        guard c === client else { throw CancellationError() }      // settings changed or disconnected meanwhile
        status = .synology(drive: hasDrive)
        guard hasDrive || !needsDrive else { throw DSMError.driveMissing }

        let account = "\(config.user)@\(config.url.host ?? "")"
        let own = config.usesServerLogin
        // (Tests with NASSE_TEST_NO_KEYCHAIN never touch the real Keychain entries.)
        let noKeychain = ProcessInfo.processInfo.environment["NASSE_TEST_NO_KEYCHAIN"] != nil
        let (password, device) = noKeychain ? ("", "") : await Task.detached {
            (own ? Keychain.readPassword() : Keychain.readSecret(account: "dsm-password"), Keychain.readSecret(account: "dsm-device"))
        }.value
        // Saved as "user@host<tab>ID": only valid for that account.
        let saved = device.split(separator: "\t", maxSplits: 1).map(String.init)
        let deviceID = saved.count == 2 && saved[0] == account ? saved[1] : nil

        var code: String?
        while true {
            do {
                let newDevice = try await c.login(user: config.user, password: password, code: code, deviceID: deviceID)
                if let newDevice, !noKeychain {
                    await Task.detached { Keychain.saveSecret("\(account)\t\(newDevice)", account: "dsm-device") }.value
                }
                if c === client {
                    twoFactor = code != nil ? (newDevice == nil ? .accepted : .remembered) : deviceID != nil ? .remembered : .notNeeded
                }
                AppLog.shared.add(.info, .app, "Logged in to DSM as \(config.user)")
                return c
            } catch DSMError.codeNeeded(let wrong) where !background {
                if c === client { twoFactor = .codeNeeded }
                guard let entered = askForCode(user: config.user, wrong: wrong) else { throw CancellationError() }
                code = entered
            }
        }
    }

    /// 2-factor login: asked once, then DSM remembers this Mac.
    private func askForCode(user: String, wrong: Bool) -> String? {
        let alert = NSAlert()
        alert.messageText = wrong ? "That code wasn’t accepted" : "Enter the 2-factor code for DSM"
        alert.informativeText = "Open the authenticator app you use for “\(user)” on your Synology NAS. You only need to do this once on this Mac."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        field.placeholderString = "6-digit code"
        alert.accessoryView = field
        alert.addButton(withTitle: "Log In")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let code = field.stringValue.filter { !$0.isWhitespace }
        return code.isEmpty ? nil : code
    }

    /// Runs `work` logged in, logging in again if the session ended in the meantime.
    private func perform<T: Sendable>(background: Bool = false, needsDrive: Bool = true, _ work: (DSMClient) async throws -> T) async throws -> T {
        let c = try await loggedInClient(background: background, needsDrive: needsDrive)
        do {
            return try await work(c)
        } catch let error as DSMError where error.sessionEnded {
            if c === client {
                client = nil
                isLoggedIn = false
            }
            return try await work(try await loggedInClient(background: background, needsDrive: needsDrive))
        }
    }

    /// For the Test button in Settings: logs in from scratch.
    func test() async throws {
        client = nil
        isLoggedIn = false
        defer { if !isSynology { refresh() } }      // keep checking automatically
        _ = try await loggedInClient()
        refreshSharedItems()
    }

    /// Used and total space, as DSM reports it; nil if it doesn't. Only asked with a login that's
    /// there anyway: an account without File Station gets an error that looks like an ended session.
    func storage() async -> Storage? {
        guard isLoggedIn, let client else { return nil }
        do {
            return try await client.storage()
        } catch {
            AppLog.shared.add(.info, .app, "DSM doesn’t tell how much space is used: \(error.localizedDescription)")
            return nil
        }
    }

    /// The MD5 checksum of a file on the server. An `CopyCheck.FileError` applies to this file
    /// only, a `URLError` means no answer, and other errors that no file can be checked.
    func md5(of path: String) async throws -> String {
        guard app.isConnected else { throw URLError(.notConnectedToInternet) }
        if status == .notSynology { throw DSMError.message("This needs a Synology NAS.") }
        if let md5Problem { throw DSMError.message(md5Problem) }
        if loginRefused { throw DSMError.message(sharedItemsProblem ?? "DSM refused the login.") }
        let full = "/" + fullPath(path)
        do {
            return try await perform(background: true, needsDrive: false) { try await $0.md5(of: full) }
        } catch let error as DSMError {
            switch error {
            case .login, .codeNeeded:
                loginRefused = true
                if case .codeNeeded = error { twoFactor = .codeNeeded }
                sharedItemsProblem = error.localizedDescription
            case _ where error.sessionEnded:     // also right after logging in: File Station isn't allowed
                md5Problem = "This account isn’t allowed to use File Station."
                throw DSMError.message(md5Problem!)
            default: break
            }
            throw error
        }
    }

    // MARK: Shared items (the link symbols)

    private static let sharedInterval: TimeInterval = 10

    /// Asks Synology Drive again what is shared: called when folders are listed. At most one request
    /// in `sharedInterval` seconds; if the NAS doesn't answer, it tries again by itself.
    func refreshSharedItems() {
        guard case .synology(drive: true) = status, !loginRefused else { return }
        guard sharedTask == nil else {
            sharedAgain = true
            return
        }
        sharedTask = Task { [weak self] in
            var retry: TimeInterval = 30
            var wait = Self.sharedInterval - Date().timeIntervalSince(self?.lastSharedCheck ?? .distantPast)
            while true {
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                guard !Task.isCancelled, let self else { return }
                self.sharedAgain = false
                let answered = await self.loadSharedItems()
                guard !Task.isCancelled else { return }
                self.lastSharedCheck = Date()
                if answered && !self.sharedAgain { break }
                wait = answered ? Self.sharedInterval : retry
                if !answered { retry = min(300, retry * 2) }
            }
            self?.sharedTask = nil
        }
    }

    /// Returns false if there was no answer.
    private func loadSharedItems() async -> Bool {
        let changes = linkChanges
        do {
            let items = try await perform(background: true) { try await $0.sharedItems() }
            guard !Task.isCancelled else { return true }
            guard changes == linkChanges else {      // a link was made or removed meanwhile: ask again
                sharedAgain = true
                return true
            }
            if items != sharedItems || sharedItemsProblem != nil {
                AppLog.shared.add(.info, .app, "Shared in Synology Drive: \(items.count) item\(items.count == 1 ? "" : "s"), \(items.values.filter { $0 }.count) with a public link")
            }
            sharedItems = items
            sharedItemsProblem = nil
            isNotAnswering = false
            return true
        } catch let error as DSMError {
            guard !Task.isCancelled else { return true }
            var problem = error.localizedDescription
            switch error {
            case .codeNeeded:
                loginRefused = true
                twoFactor = .codeNeeded
                problem += " Click Test in Settings → Sharing to enter it."
            case .login: loginRefused = true
            default: break
            }
            if problem != sharedItemsProblem {
                AppLog.shared.add(.warning, .app, "Can’t list what is shared in Synology Drive: \(problem)")
            }
            sharedItemsProblem = problem
            isNotAnswering = false
            return true
        } catch {
            if !Task.isCancelled && !(error is CancellationError) { isNotAnswering = true }
            return false
        }
    }

    /// Nil if the item isn't shared; true if it has a public link.
    func sharedState(of path: String) -> Bool? {
        guard !sharedItems.isEmpty, let p = drivePathIfAny(for: path) else { return nil }
        return sharedItems[p]
    }

    private func setLink(_ exists: Bool, _ drivePath: String) {
        linkChanges += 1
        if exists {
            sharedItems[drivePath] = true
        } else if sharedItems[drivePath] == true {
            sharedItems[drivePath] = nil
            refreshSharedItems()             // it may still be shared with certain people
        }
    }

    // MARK: Public links

    /// Throws if Synology Drive can't share the item.
    func drivePath(for path: String) throws -> String {
        guard let p = drivePathIfAny(for: path) else {
            throw DSMError.message("In home folders, Synology Drive can only share what’s inside your own “Drive” folder (home/Drive). Move the item there, or to a shared folder that is a team folder in Synology Drive.")
        }
        return p
    }

    private func drivePathIfAny(for path: String) -> String? {
        SynologyAddress.drivePath(fullPath(path), user: app.settings.username)
    }

    /// From the server's root, also if the browser starts in a folder.
    private func fullPath(_ path: String) -> String {
        let base = app.settings.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return [base, path].filter { !$0.isEmpty }.joined(separator: "/")
    }

    func existingLink(_ drivePath: String) async throws -> DriveLink? {
        let link = try await perform { try await $0.publicLink(for: drivePath) }
        setLink(link != nil, drivePath)
        return link.map(withPublicAddress)
    }

    func createLink(_ drivePath: String) async throws -> DriveLink {
        let link = try await perform { try await $0.createPublicLink(for: drivePath) }
        setLink(true, drivePath)
        return withPublicAddress(link)
    }

    func removeLink(_ link: DriveLink, _ drivePath: String) async throws {
        try await perform { try await $0.removePublicLink(link, for: drivePath) }
        setLink(false, drivePath)
    }

    private func withPublicAddress(_ link: DriveLink) -> DriveLink {
        var l = link
        l.url = SynologyAddress.publicURL(link.url, address: publicAddress)
        return l
    }
}
