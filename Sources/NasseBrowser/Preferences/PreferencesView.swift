import AppKit
import SwiftUI
import UniformTypeIdentifiers

// Each tab is a plain stack sized to its content (no scrolling list), so the Settings
// window grows to fit whichever tab is selected.

/// What the Settings window edits before Save: the server settings and the passwords. (The other
/// options apply as soon as they're changed.) Shared by all tabs, so Save is on every tab.
@MainActor
final class PreferencesModel: ObservableObject {
    static let shared = PreferencesModel()

    @Published var draft = ServerSettings()
    @Published var password = ""
    @Published var vpnPassword = ""
    @Published var vpnKeyPassword = ""
    @Published var dsmPassword = ""
    private var savedPassword = ""
    private var savedDSMPassword = ""
    private var savedVPNPassword = ""
    private var savedVPNKeyPassword = ""
    private(set) var loaded = false
    private var app: AppModel { .shared }

    func load() {
        draft = app.settings
        password = Keychain.readPassword()
        savedPassword = password
        vpnPassword = Keychain.readSecret(account: "vpn-password")
        vpnKeyPassword = Keychain.readSecret(account: "vpn-key-password")
        savedVPNPassword = vpnPassword
        savedVPNKeyPassword = vpnKeyPassword
        dsmPassword = Keychain.readSecret(account: "dsm-password")
        savedDSMPassword = dsmPassword
        loaded = true
    }

    private var serverChanged: Bool {
        var s = draft
        s.normalize()
        return s != app.settings || password != savedPassword
    }

    var isDirty: Bool {
        loaded && (serverChanged || vpnPassword != savedVPNPassword || vpnKeyPassword != savedVPNKeyPassword
                   || dsmPassword != savedDSMPassword)
    }

    /// False while changed server settings can't be saved yet (no address).
    var canSave: Bool { !loaded || !serverChanged || draft.isComplete }

    func saveVPNSecrets() {
        guard loaded else { return }
        Keychain.saveSecret(vpnPassword, account: "vpn-password")
        Keychain.saveSecret(vpnKeyPassword, account: "vpn-key-password")
        savedVPNPassword = vpnPassword
        savedVPNKeyPassword = vpnKeyPassword
    }

    func saveDSMPassword() {
        guard loaded, dsmPassword != savedDSMPassword else { return }
        Keychain.saveSecret(dsmPassword, account: "dsm-password")
        savedDSMPassword = dsmPassword
        SynologySharing.shared.reset()         // log in with the new one
        SynologySharing.shared.refresh()
    }

    /// Saves everything. Only a change to the server settings reconnects (the app does that by itself).
    func save() {
        guard loaded else { return }
        saveVPNSecrets()
        saveDSMPassword()
        // (After an import the server may turn out to need no login: saving is then enough to connect.)
        if serverChanged || UserDefaults.standard.bool(forKey: PrefKey.loginMissing) {
            app.save(draft, password: password)
            savedPassword = password
            draft = app.settings
        }
    }
}

struct PreferencesView: View {
    @StateObject private var model = PreferencesModel.shared

    var body: some View {
        TabView {
            ServerPreferences()
                .tabItem { Label("Server", systemImage: "externaldrive.connected.to.line.below") }
            VPNPreferences()
                .tabItem { Label("VPN", systemImage: "lock.shield") }
            SharingPreferences()
                .tabItem { Label("Sharing", systemImage: "person.crop.circle.badge.plus") }
            BrowserPreferences()
                .tabItem { Label("Browser", systemImage: "list.bullet.indent") }
            TransferPreferences()
                .tabItem { Label("Transfers", systemImage: "arrow.up.arrow.down") }
            ComparePreferences()
                .tabItem { Label("Compare & Verify", systemImage: "checkmark.circle") }
        }
        .environmentObject(model)
        .onAppear { if !model.isDirty { model.load() } }   // fresh values, unless edits were left unsaved
    }
}

/// Bottom row of every tab: the connection status, Revert and Save.
private struct PrefFooter: View {
    @EnvironmentObject private var model: PreferencesModel
    @ObservedObject private var app = AppModel.shared
    @ObservedObject private var vpn = VPNManager.shared
    @ObservedObject private var transfers = TransferManager.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Divider()
            HStack(alignment: .firstTextBaseline) {
                statusView
                Spacer()
                if app.connection == .disconnected {
                    Button("Connect") { Task { await app.connect() } }
                        .help("Connect to the server (and the VPN, if it's used)")
                } else {
                    Button("Disconnect", action: disconnect)
                        .help("Disconnect the server and the VPN. nasse-browser stays disconnected until you connect again.")
                        .disabled(app.connection == .notConfigured && !vpn.isUp)
                }
                Button("Revert") { model.load() }
                    .disabled(!model.isDirty)
                // Saving is all it takes: the app connects with the new settings by itself.
                Button("Save") {
                    model.save()
                    closeAndShowBrowser()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canSave)
            }
        }
    }

    /// Closes Settings and brings the browser window forward; the connection result shows there.
    private func closeAndShowBrowser() {
        let settingsWindow = NSApp.keyWindow
        openWindow(id: "browser")
        settingsWindow?.close()
        NSApp.activate()
    }

    private func disconnect() {
        let active = transfers.activeCount
        if active > 0 {
            let alert = NSAlert()
            alert.messageText = "\(active) transfer\(active == 1 ? " is" : "s are") still running."
            alert.informativeText = "Disconnecting stops \(active == 1 ? "it" : "them")."
            alert.addButton(withTitle: "Disconnect")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        app.disconnect()
    }

    /// " via vpn.example.com" while the VPN is up.
    private var via: String {
        vpn.isUp ? " via \(vpn.serverName ?? "the VPN")" : ""
    }

    @ViewBuilder private var statusView: some View {
        let name = app.settings.displayName
        switch app.connection {
        case .notConfigured:
            Label("Not configured", systemImage: "circle.dashed").foregroundStyle(.secondary)
        case .disconnected:
            Label("Disconnected", systemImage: "bolt.horizontal.circle").foregroundStyle(.secondary)
        case .connecting:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Connecting…").foregroundStyle(.secondary)
            }
        case .connected where !app.serverReachable || transfers.waitingForConnection:
            Label("\(name) isn’t answering\(vpn.isUp ? " (the VPN\(vpn.serverName.map { " to \($0)" } ?? "") is up)" : ""). Reconnecting automatically…",
                  systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        case .connected:
            Label("Connected to \(name)\(via)", systemImage: vpn.isUp ? "lock.shield.fill" : "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .failed(let msg):
            Label(msg, systemImage: "xmark.octagon.fill")
                .foregroundStyle(.red)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }
}

/// Title, boxed content and an optional explanation underneath.
private struct PrefSection<Content: View>: View {
    let title: String
    var footer: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            GroupBox {
                VStack(alignment: .leading, spacing: 10) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            if let footer {
                Text(footer)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// An explanation right under a checkbox, for just that one.
private struct PrefNote: View {
    let text: String
    var isWarning = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            if isWarning { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .font(.caption)
        .padding(.leading, 20)
        .padding(.top, -6)
    }
}

/// Lays a tab out at a fixed width and its natural height.
private struct PrefPage<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            content
            PrefFooter()
        }
            .padding(20)
            .frame(width: 560, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private func fieldLabel(_ text: String) -> some View {
    Text(text).gridColumnAlignment(.trailing)
}

// MARK: - Server

struct ServerPreferences: View {
    @EnvironmentObject private var model: PreferencesModel
    private var draft: ServerSettings { model.draft }

    var body: some View {
        PrefPage {
            PrefSection(title: "Connection", footer: draft.isComplete ? "Connects to \(previewURL)" : nil) {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 10) {
                    GridRow {
                        fieldLabel("Nickname")
                        TextField("Nickname", text: $model.draft.nickname, prompt: Text("optional, e.g. Home server"))
                            .labelsHidden()
                            .help("Shown in the browser window instead of the address")
                    }
                    GridRow {
                        fieldLabel("Protocol")
                        Picker("Protocol", selection: $model.draft.scheme) {
                            Text("HTTP").tag("http")
                            Text("HTTPS").tag("https")
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 160)
                    }
                    GridRow {
                        fieldLabel("Server address")
                        TextField("Server address", text: $model.draft.host, prompt: Text("192.168.1.20 or nas.local"))
                            .labelsHidden()
                    }
                    GridRow {
                        fieldLabel("Port")
                        TextField("Port", text: $model.draft.port,
                                  prompt: Text(draft.scheme == "https" ? "443 (Synology: 5006)" : "80 (Synology: 5005)"))
                            .labelsHidden()
                            .frame(width: 200)
                    }
                    GridRow {
                        fieldLabel("WebDAV path")
                        TextField("WebDAV path", text: $model.draft.path, prompt: Text("optional, e.g. /webdav"))
                            .labelsHidden()
                    }
                    GridRow {
                        fieldLabel("Server type")
                        Picker("Server type", selection: $model.draft.vendor) {
                            ForEach(ServerSettings.vendors, id: \.id) { v in
                                Text(v.label).tag(v.id)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                }
            }

            PrefSection(title: "Login") {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 10) {
                    GridRow {
                        fieldLabel("Username")
                        TextField("Username", text: $model.draft.username, prompt: Text("optional")).labelsHidden()
                    }
                    GridRow {
                        fieldLabel("Password")
                        SecureField("Password", text: $model.password, prompt: Text("stored in your Keychain")).labelsHidden()
                    }
                }
            }

            PrefSection(title: "Security",
                        footer: "Turn on if your server uses HTTPS with its own certificate. Only do this on a network you trust.") {
                Toggle("Allow self-signed certificates", isOn: $model.draft.allowSelfSigned)
            }
        }
    }

    private var previewURL: String {
        var s = draft
        s.normalize()
        return s.url
    }

}

// MARK: - Browser

struct BrowserPreferences: View {
    @AppStorage(PrefKey.hideEnabled) private var hideEnabled = true
    @AppStorage(PrefKey.hidePatterns) private var patterns = NameFilter.defaultPatterns
    @AppStorage(PrefKey.searchEnabled) private var searchEnabled = true
    @AppStorage(PrefKey.readOnly) private var readOnly = false
    @AppStorage(PrefKey.openWith) private var openWith = ""
    @AppStorage(PrefKey.previewLimitMB) private var previewLimit = PreviewController.defaultLimitMB

    var body: some View {
        PrefPage {
            PrefSection(title: "Safety",
                        footer: "Files on the server can’t be deleted, renamed, moved, copied or replaced, and folders can’t be created. You can still upload new files, after confirming each upload. Downloading, streaming and browsing are not affected.") {
                Toggle("Read-only mode", isOn: $readOnly)
            }

            PrefSection(title: "Opening files", footer: openFooter) {
                HStack {
                    Picker("Open files with", selection: $openWith) {
                        Text(OpenWith.vlcURL == nil ? "VLC (not installed)" : "VLC").tag("")
                        if let custom = customApp {
                            Text(OpenWith.displayName(of: custom)).tag(custom.path)
                        }
                        Divider()
                        Text("System default app").tag(OpenWith.defaultChoice)
                    }
                    .fixedSize()
                    Button("Choose App…", action: chooseApp)
                }
            }

            PrefSection(title: "Preview",
                        footer: "Press Space on a file in the browser or in Deep Search to preview it. The file is downloaded to a temporary folder, which is emptied when you quit nasse-browser. Larger files are not downloaded for a preview.") {
                HStack(spacing: 6) {
                    Text("Preview files up to")
                    TextField("Size limit", value: $previewLimit, format: .number)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 70)
                        .onChange(of: previewLimit) { _, mb in previewLimit = PreviewController.clampedLimit(mb) }
                    Text("MB")
                    Stepper("Size limit", value: $previewLimit, in: PreviewController.limitRangeMB, step: 10)
                        .labelsHidden()
                }
            }

            PrefSection(title: "Hidden items",
                        footer: "Comma-separated patterns: * matches any text, ? one character. The default “.*, #*” hides names that start with a dot or a hashtag, such as .DS_Store or #recycle. Add “@*” to hide Synology’s @eaDir folders. To hide any other folder, right-click it in the browser. View → Show Hidden Items (⇧⌘.) shows everything that is hidden. Hidden items are only hidden from view; they still move, upload and download with their folders.") {
                Toggle("Hide files and folders matching:", isOn: $hideEnabled)
                TextField("Name patterns", text: $patterns, prompt: Text(NameFilter.defaultPatterns))
                    .labelsHidden()
                    .disabled(!hideEnabled)
                    .font(.body.monospaced())
            }

            PrefSection(title: "Search",
                        footer: "Quick search: the search field in the toolbar filters the opened folders by name. Start typing in the file list (or press ⌘F) to jump to it; press Return to Deep Search the whole server. When quick search is off, the field is hidden and typing jumps to the first item whose name starts with what you type, as in Finder.") {
                Toggle("Enable quick search", isOn: $searchEnabled)
            }
        }
    }

    /// A chosen app other than VLC, if one is set and still exists.
    private var customApp: URL? {
        guard !openWith.isEmpty, openWith != OpenWith.defaultChoice,
              FileManager.default.fileExists(atPath: openWith) else { return nil }
        let url = URL(fileURLWithPath: openWith)
        return url == OpenWith.vlcURL ? nil : url
    }

    private var openFooter: String {
        if openWith == OpenWith.defaultChoice {
            return "“Open” downloads the file to a temporary folder and opens it with the app macOS uses for its type. Changes you make there are not saved back to the server."
        }
        return "The app gets a stream URL, so videos play and seek without downloading first (works with VLC, IINA, mpv, QuickTime Player and other media players). “Open with Default App” is also in the right-click menu."
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.canChooseDirectories = false
        panel.prompt = "Choose"
        panel.message = "Choose the app that opens files from the server"
        if panel.runModal() == .OK, let url = panel.url {
            openWith = url == OpenWith.vlcURL ? "" : url.path
        }
    }
}

// MARK: - Transfers

// MARK: - VPN

struct VPNPreferences: View {
    @ObservedObject private var vpn = VPNManager.shared
    @ObservedObject private var app = AppModel.shared
    @AppStorage(PrefKey.vpnEnabled) private var enabled = false
    @AppStorage(PrefKey.vpnMode) private var mode = "always"
    @AppStorage(PrefKey.vpnConfigName) private var configName = ""
    @AppStorage(PrefKey.vpnRemotes) private var remotes = ""
    @AppStorage(PrefKey.vpnUsername) private var username = ""
    @AppStorage(PrefKey.vpnNeedsLogin) private var needsLogin = false
    @AppStorage(PrefKey.vpnNeedsKeyPassword) private var needsKeyPassword = false
    @AppStorage(PrefKey.vpnDisconnectOnQuit) private var disconnectOnQuit = true
    @AppStorage(PrefKey.vpnUseServerLogin) private var useServerLogin = false
    @EnvironmentObject private var model: PreferencesModel
    @State private var message: String?
    @State private var messageIsError = false
    @State private var busy = false

    var body: some View {
        PrefPage {
            PrefSection(title: "OpenVPN",
                        footer: "nasse-browser connects this VPN first, then the server. The VPN and the server each have their own section in the connection status.") {
                Toggle("Connect to a VPN before connecting to the server", isOn: $enabled)
                    .onChange(of: enabled) { _, on in if !on { vpn.disconnect() } }
                HStack {
                    Text("Config file")
                    Text(configName.isEmpty ? "None chosen" : configName)
                        .foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    Button("Choose .ovpn…", action: chooseConfig)
                }
                if !remotes.isEmpty {
                    Text("Server: \(remotes)").font(.caption).foregroundStyle(.secondary)
                }
                Picker("Connect the VPN", selection: $mode) {
                    Text("Always").tag("always")
                    Text("Only when the server can’t be reached without it").tag("whenNeeded")
                }
                .fixedSize()
                Toggle("Disconnect the VPN when quitting", isOn: $disconnectOnQuit)
            }

            if needsLogin || needsKeyPassword {
                PrefSection(title: "VPN login", footer: loginFooter) {
                    if needsLogin {
                        Toggle("Use the same username and password as the server login", isOn: $useServerLogin)
                    }
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 10) {
                        if needsLogin && !useServerLogin {
                            GridRow {
                                fieldLabel("Username")
                                TextField("Username", text: $username).labelsHidden()
                            }
                            GridRow {
                                fieldLabel("Password")
                                SecureField("Password", text: $model.vpnPassword).labelsHidden()
                                    .onSubmit(saveSecrets)
                            }
                        }
                        if needsKeyPassword {
                            GridRow {
                                fieldLabel("Key password")
                                SecureField("Private key password", text: $model.vpnKeyPassword).labelsHidden()
                                    .onSubmit(saveSecrets)
                            }
                        }
                    }
                }
            }

            PrefSection(title: "VPN helper", footer: helperFooter) {
                HStack(alignment: .firstTextBaseline) {
                    if vpn.helperInstalled {
                        Label("Set up · \(vpn.helperStatus?.components(separatedBy: "; ").last ?? "")",
                              systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                            .lineLimit(1).truncationMode(.tail)
                    } else {
                        Label("Not set up", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    Spacer()
                    if vpn.helperInstalled && vpn.helperOutdated {
                        Button("Update VPN Helper…") { run { try await vpn.installHelper() } }
                    }
                    if vpn.helperInstalled {
                        Button("Remove Helper…") { run { try await vpn.uninstallHelper() } }
                    } else {
                        Button("Set Up VPN Helper…") { run { try await vpn.installHelper() } }
                            .disabled(VPNManager.homebrewOpenVPN() == nil)
                    }
                }
                if VPNManager.homebrewOpenVPN() == nil {
                    Text("openvpn isn’t installed. Install it with Homebrew (in Terminal: brew install openvpn), then set up the helper.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }

            PrefSection(title: "Status") {
                HStack(alignment: .firstTextBaseline) {
                    Text(vpn.stateText).lineLimit(3)
                    Spacer()
                    if busy { ProgressView().controlSize(.small) }
                    Button("Test") { test() }
                        .help("Connects the VPN (if it isn't already) and checks that the server answers through it")
                        .disabled(busy || configName.isEmpty || !vpn.helperInstalled)
                }
                if let message {
                    Text(message).font(.callout)
                        .foregroundStyle(messageIsError ? Color.red : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
            }
        }
        .onAppear { Task { await vpn.checkHelper() } }
        .onDisappear(perform: saveSecrets)
    }

    private var loginFooter: String {
        let base = "Kept in your Keychain. openvpn asks for these while connecting; they're never written to a file."
        guard needsLogin && useServerLogin else { return base }
        let user = app.settings.username
        return (user.isEmpty ? "No server username is set yet (Settings → Server). " : "The VPN logs in as “\(user)” with the server password. ") + base
    }

    private var helperFooter: String {
        "Creating a VPN tunnel needs administrator rights. The one-time setup asks for your password once, then installs a small helper and a private copy of openvpn owned by the system, and lets only your account start or stop the VPN without a password. Configs that would run scripts or load plugins are refused."
    }

    private func saveSecrets() { model.saveVPNSecrets() }

    private func chooseConfig() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "ovpn") ?? .data, UTType(filenameExtension: "conf") ?? .data]
        panel.allowsOtherFileTypes = true
        panel.prompt = "Use"
        panel.message = "Choose your OpenVPN config (.ovpn). Certificate and key files it refers to are read from the same folder."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let p = try vpn.importConfig(from: url, confirmServerCheck: confirmServerCheck)
            var text = "Imported. Server: \(p.remotes.joined(separator: ", "))."
            if p.needsCredentials { text += " This VPN needs a username and password (below)." }
            if !p.removed.isEmpty { text += " Removed (not used by nasse-browser): \(p.removed.joined(separator: "; "))." }
            if p.serverCheck == .missing(suggestedName: nil) {
                text += " This config doesn’t check the VPN server’s identity. Ask whoever runs the VPN for a config with verify-x509-name or remote-cert-tls."
            }
            show(text, error: false)
        } catch {
            show(error.localizedDescription, error: true)
        }
    }

    private func confirmServerCheck(_ name: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Check that the VPN server is “\(name)”?"
        alert.informativeText = "This config doesn’t check the server’s identity, so another server could pose as your VPN and get your login. nasse-browser can add a check for this name.\n\nIf the server’s certificate is for a different name, the VPN won’t connect. You can then choose the file again without the check."
        alert.addButton(withTitle: "Add Check")
        alert.addButton(withTitle: "Don’t Add")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Connects the VPN if it isn't up, then checks that the server answers through it. Afterwards the
    /// VPN stays as the app wants it: a test connection is closed again if the VPN is turned off.
    private func test() {
        saveSecrets()
        let host = app.settings.host
        let port = Int(app.settings.port) ?? (app.settings.scheme == "https" ? 443 : 80)
        let wasUp = vpn.isUp
        run {
            defer { if !wasUp && !vpn.enabled && vpn.isUp { vpn.disconnect() } }
            if !vpn.isUp {
                try await vpn.ensureConnected(host: host, port: port, force: true) { _ in }
            }
            guard vpn.isUp else { throw VPNError("The VPN didn’t connect: \(vpn.stateText)") }
            let address = vpn.localIP.map { " (VPN address \($0))" } ?? ""
            guard !host.isEmpty else {
                show("✔ The VPN works\(address). Enter the server address (Server tab) to test reaching it.", error: false)
                return
            }
            let start = Date()
            if await VPNManager.tcpReachable(host: host, port: port, timeout: 6) {
                let ms = Int(Date().timeIntervalSince(start) * 1000)
                show("✔ The VPN works\(address), and the server \(host) answers on port \(port) (\(ms) ms).", error: false)
            } else {
                show("The VPN connected\(address), but the server \(host) doesn’t answer on port \(port) through it.", error: true)
            }
        }
    }

    private func run(_ work: @escaping () async throws -> Void) {
        busy = true
        message = nil
        Task {
            do {
                try await work()
            } catch {
                show(error.localizedDescription, error: true)
            }
            busy = false
        }
    }

    private func show(_ text: String, error: Bool) {
        message = text
        messageIsError = error
    }
}

// MARK: - Sharing (Synology Drive)

struct SharingPreferences: View {
    @ObservedObject private var sharing = SynologySharing.shared
    @ObservedObject private var app = AppModel.shared
    @AppStorage(PrefKey.dsmUseServerLogin) private var useServerLogin = true
    @AppStorage(PrefKey.dsmUsername) private var username = ""
    @AppStorage(PrefKey.driveEnabled) private var enabled = true
    @AppStorage(PrefKey.publicAddress) private var publicAddress = ""
    @AppStorage(PrefKey.lanAddress) private var lanAddress = ""
    @AppStorage(PrefKey.dsmAddress) private var dsmAddress = ""
    @EnvironmentObject private var model: PreferencesModel
    @State private var message: String?
    @State private var messageIsError = false
    @State private var busy = false

    var body: some View {
        PrefPage {
            PrefSection(title: "Synology Drive",
                        footer: "Share public links to files and folders on a Synology NAS. In the browser, a link symbol marks what is shared; click it to copy the public link. (You can hide the symbols in the View menu.)") {
                Toggle("Use Synology Drive", isOn: $enabled)
                    .onChange(of: enabled) { sharing.refresh() }
            }

            if enabled {
                PrefSection(title: "DSM login", footer: loginFooter) {
                    Toggle("Log in to DSM automatically with the server’s username and password", isOn: $useServerLogin)
                    if !useServerLogin {
                        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 10) {
                            GridRow {
                                fieldLabel("Username")
                                TextField("Username", text: $username).labelsHidden()
                            }
                            GridRow {
                                fieldLabel("Password")
                                SecureField("Password", text: $model.dsmPassword, prompt: Text("stored in your Keychain")).labelsHidden()
                                    .onSubmit { model.saveDSMPassword() }
                            }
                        }
                    }
                }

                PrefSection(title: "Addresses",
                            footer: "The public address is put in the links you share, so it must open Synology Drive from the internet. The LAN address is where nasse-browser itself reaches Synology Drive. The DSM address opens in your web browser when something needs to be set up in DSM.") {
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 10) {
                        GridRow {
                            fieldLabel("Public address")
                            TextField("Public address", text: $publicAddress,
                                      prompt: Text(sharing.defaultPublicAddress ?? "e.g. https://nas.example.com")).labelsHidden()
                        }
                        GridRow {
                            fieldLabel("LAN address")
                            TextField("LAN address", text: $lanAddress,
                                      prompt: Text(sharing.defaultLANURL?.absoluteString ?? "https://192.168.1.20:5001")).labelsHidden()
                                .onSubmit { sharing.refresh() }
                                .help("Empty: the server address, with DSM’s usual port (5000 for HTTP, 5001 for HTTPS)")
                        }
                        GridRow {
                            fieldLabel("DSM address")
                            TextField("DSM address", text: $dsmAddress,
                                      prompt: Text(sharing.defaultDSMURL?.absoluteString ?? "https://192.168.1.20:5001")).labelsHidden()
                                .help("Empty: the LAN address, with DSM’s usual port")
                        }
                    }
                }

                PrefSection(title: "Status") {
                    HStack(alignment: .firstTextBaseline) {
                        Text(statusText).fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        if busy { ProgressView().controlSize(.small) }
                        Button("Test") { test() }
                            .help("Logs in to DSM and checks that Synology Drive is available")
                            .disabled(busy || !app.isConnected)
                    }
                    if let problem = sharing.sharedItemsProblem, message == nil {
                        Text("Can’t show what is shared: \(problem)").font(.callout)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let message {
                        Text(message).font(.callout)
                            .foregroundStyle(messageIsError ? Color.red : Color.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .onDisappear {
            model.saveDSMPassword()
            sharing.refresh()
        }
    }

    private var loginFooter: String {
        let base = "nasse-browser logs in to DSM, the Synology system, by itself to share links and to see what is shared."
        guard useServerLogin else { return base }
        let user = app.settings.username
        return base + (user.isEmpty ? " No server username is set yet (Settings → Server)." : " It logs in as “\(user)”.")
    }

    private var statusText: String {
        guard app.isConnected else { return "Not connected to the server" }
        switch sharing.status {
        case .unknown, .checking: return "Checking whether the server is a Synology NAS…"
        case .synology(drive: true): return "Synology NAS with Synology Drive. To share, right-click a file or folder and choose “Share…”."
        case .synology(drive: false): return "Synology NAS, but Synology Drive Server isn’t installed or running (DSM → Package Center)."
        case .notSynology: return "The server isn’t a Synology NAS, so public links aren’t available."
        case .unreachable: return "DSM doesn’t answer at \(sharing.lanURL?.absoluteString ?? "its address"). If the server is a Synology NAS, check the LAN address. Checking again automatically…"
        }
    }

    private func test() {
        model.saveDSMPassword()
        busy = true
        message = nil
        Task {
            do {
                try await sharing.test()
                message = "✔ Logged in to DSM as “\(sharing.username)”. Synology Drive is available."
                messageIsError = false
            } catch is CancellationError {
                // The 2-factor code prompt was cancelled.
            } catch {
                message = AppModel.describe(error)
                messageIsError = true
            }
            busy = false
        }
    }
}

struct TransferPreferences: View {
    @AppStorage(PrefKey.downloadFolder) private var downloadFolder = ""
    @AppStorage(PrefKey.transfers) private var concurrent = 4
    @AppStorage(PrefKey.autoShowTransfers) private var autoShow = true
    @AppStorage(PrefKey.hideMoves) private var hideMoves = false
    @AppStorage(PrefKey.followLinks) private var followLinks = false

    var body: some View {
        PrefPage {
            PrefSection(title: "Downloads") {
                HStack {
                    Text("Save downloads to")
                    Text((AppModel.shared.downloadFolder.path as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Choose…", action: chooseFolder)
                }
            }
            PrefSection(title: "Transfers") {
                Stepper(value: $concurrent, in: 1...16) {
                    Text("Parallel file transfers: \(concurrent)")
                }
                .onChange(of: concurrent) {
                    Task { try? await AppModel.shared.applyTransferSettings() }
                }
                Toggle("Show the Transfers window when a transfer starts", isOn: $autoShow)
                Toggle("Hide move and rename operations", isOn: $hideMoves)
            }
            PrefSection(title: "Symbolic links",
                        footer: "When this is off, links on this Mac aren’t uploaded or compared, and downloads aren’t merged into a folder that is a link. Links inside folders are never followed, also when this is on. Links on the server are up to the server.") {
                Toggle("Follow symbolic links", isOn: $followLinks)
                PrefNote(text: "This is an experimental feature. After using it, check that the right files were copied.", isWarning: true)
            }
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = AppModel.shared.downloadFolder
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            downloadFolder = url.path
        }
    }
}

// MARK: - Compare & Verify

struct ComparePreferences: View {
    @AppStorage(PrefKey.compareNames) private var names = true
    @AppStorage(PrefKey.compareFolderNames) private var folderNames = false
    @AppStorage(PrefKey.compareSizes) private var sizes = true
    @AppStorage(PrefKey.compareContents) private var contents = true
    @AppStorage(PrefKey.compareDates) private var dates = false
    @AppStorage(PrefKey.verifyFolders) private var verifyFolders = true
    @AppStorage(PrefKey.verifyTransfers) private var verify = false
    @AppStorage(PrefKey.driveEnabled) private var driveEnabled = true
    @ObservedObject private var sharing = SynologySharing.shared

    private var md5Footer: String {
        if !driveEnabled { return "MD5 needs the DSM login: turn on “Use Synology Drive” in Settings → Sharing first." }
        if sharing.status == .notSynology { return "MD5 only works with a Synology NAS, and your server isn’t one." }
        return "MD5: the NAS and this Mac each calculate a checksum of the file, and nasse-browser compares them. Large files take a while, as both have to read the whole file. Your DSM account needs access to File Station."
    }

    var body: some View {
        PrefPage {
            PrefSection(title: "Compare & Verify window",
                        footer: "The names are those of the file or folder you compare. What’s inside a folder is always matched by name.") {
                Text("Compare:")
                Toggle("File name", isOn: $names)
                Toggle("Folder name", isOn: $folderNames)
                Toggle("Size", isOn: $sizes)
                Toggle("Contents (MD5)", isOn: $contents)
                PrefNote(text: "This can be slow with large files. For example, 100 GB of video took about 15 minutes on an M1 Max.")
                Toggle("Modified date", isOn: $dates)
                PrefNote(text: "You can’t rely on this with most servers: they set the date when a file is uploaded. Different dates are shown, but don’t count as a difference.")
            }
            PrefSection(title: "After transfers", footer: md5Footer + "\n\nAfter merging folders, the app always checks that every file is there. Moving or renaming on the server isn’t verified, and neither are previews and streams.") {
                Toggle("Check that all files were copied after copying a folder", isOn: $verifyFolders)
                Toggle("Verify files with MD5 after every upload, download and copy", isOn: $verify)
            }
        }
    }
}
