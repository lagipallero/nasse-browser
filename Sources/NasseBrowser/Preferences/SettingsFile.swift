import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VPNConfig

struct SettingsFileError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// The settings, or some parts of them, in one JSON file. The VPN config is embedded, encrypted.
/// So are the usernames and passwords, if asked for.
struct SettingsFile {
    static let format = "nasse-browser settings"
    static let version = 1

    /// The parts that can be left out when exporting. Importing leaves alone what isn't in the file.
    enum Part: CaseIterable {
        case server, vpn, hiddenFolders, synologyDrive, app

        /// The options that belong to it. The app settings are all the others.
        fileprivate var keys: Set<String> {
            switch self {
            case .server: []
            case .vpn: [PrefKey.vpnEnabled, PrefKey.vpnMode, PrefKey.vpnDisconnectOnQuit, PrefKey.vpnUseServerLogin]
            case .hiddenFolders: [PrefKey.hiddenFolders]
            case .synologyDrive: [PrefKey.driveEnabled, PrefKey.showLinkSymbols, PrefKey.dsmUseServerLogin,
                                  PrefKey.lanAddress, PrefKey.dsmAddress, PrefKey.publicAddress]
            case .app: Set(SettingsFile.rules.keys).subtracting(Self.allCases.filter { $0 != .app }.flatMap(\.keys))
            }
        }
    }

    var server: ServerSettings?                   // without the username
    /// The server had a username, so one has to be entered after importing on another Mac.
    var usesLogin = false
    /// PrefKey → value. Settings a file from another version doesn't have stay as they are.
    var options: [String: Any] = [:]
    var encrypted: SettingsSecrets.Encrypted?
    /// Only in files from before the VPN config was encrypted.
    private(set) var plainVPN: (name: String, config: String)?

    /// Where the logins in the file get sent.
    var addresses: Data {
        let lan = options[PrefKey.lanAddress] as? String ?? "-"
        let fields = [server?.scheme, server?.host, server?.port, server.map { "\($0.allowSelfSigned)" }, plainVPN?.config, lan].map { $0 ?? "-" }
        return Data(fields.map { "\($0.utf8.count):\($0)" }.joined(separator: "\n").utf8)
    }

    /// Every option in the file and what it may be. (Not the usernames, what is read from the VPN
    /// config when it's imported, or window positions.)
    private static let rules: [String: (Any) -> Any?] = {
        let bool: (Any) -> Any? = { v in (v as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? $0.boolValue : nil } }
        let text: (Any) -> Any? = { $0 as? String }
        let address: (Any) -> Any? = { ($0 as? String).map(withoutLogin(address:)) }
        func number(_ range: ClosedRange<Int>) -> (Any) -> Any? {
            { v in (v as? NSNumber).flatMap { range.contains($0.intValue) ? $0.intValue : nil } }
        }
        return [
            PrefKey.downloadFolder: text, PrefKey.openWith: text,
            PrefKey.transfers: number(1...16), PrefKey.previewLimitMB: number(1...1_000_000),
            PrefKey.autoShowTransfers: bool, PrefKey.autoRemoveCompleted: bool, PrefKey.hideMoves: bool,
            PrefKey.followLinks: bool, PrefKey.verifyFolders: bool, PrefKey.verifyTransfers: bool,
            PrefKey.compareNames: bool, PrefKey.compareFolderNames: bool, PrefKey.compareSizes: bool, PrefKey.compareContents: bool, PrefKey.compareDates: bool,
            PrefKey.hideEnabled: bool, PrefKey.hidePatterns: text, PrefKey.showHidden: bool,
            PrefKey.hiddenFolders: { $0 as? [String] },
            PrefKey.searchEnabled: bool, PrefKey.deepSearchFolders: bool, PrefKey.deepSearchFiles: bool,
            PrefKey.readOnly: bool,
            PrefKey.vpnEnabled: bool, PrefKey.vpnDisconnectOnQuit: bool, PrefKey.vpnUseServerLogin: bool,
            PrefKey.vpnMode: { v in (v as? String).flatMap { VPNManager.Mode(rawValue: $0)?.rawValue } },
            PrefKey.driveEnabled: bool, PrefKey.showLinkSymbols: bool, PrefKey.dsmUseServerLogin: bool,
            PrefKey.lanAddress: address, PrefKey.dsmAddress: address, PrefKey.publicAddress: address,
        ]
    }()

    /// "https://user:password@nas" → "https://nas"
    static func withoutLogin(address: String) -> String {
        address.replacingOccurrences(of: #"^(\s*[A-Za-z][A-Za-z0-9+.-]*://)?[^/]*@"#, with: "$1", options: .regularExpression)
    }

    // MARK: The current settings

    static func current(_ parts: Set<Part>, server: ServerSettings, defaults: UserDefaults) -> SettingsFile {
        var f = SettingsFile()
        if parts.contains(.server) {
            f.usesLogin = !server.username.isEmpty
            var s = server
            s.username = ""
            s.host = withoutLogin(address: server.host)
            s.normalize()
            f.server = s
        }
        let keys = Set(parts.flatMap(\.keys))
        for (key, rule) in rules where keys.contains(key) {
            // Never set (an empty address, no hidden folders) is a setting too.
            let value = defaults.object(forKey: key) ?? (key == PrefKey.hiddenFolders ? [String]() : "")
            if let v = rule(value) { f.options[key] = v }
        }
        // "~/Downloads" also fits another account.
        for key in [PrefKey.downloadFolder, PrefKey.openWith] {
            if let p = f.options[key] as? String { f.options[key] = (p as NSString).abbreviatingWithTildeInPath }
        }
        return f
    }

    // MARK: JSON

    func json() throws -> Data {
        var o: [String: Any] = ["format": Self.format, "version": Self.version, "options": options]
        if let server {
            var s = try JSONSerialization.jsonObject(with: JSONEncoder().encode(server)) as? [String: Any] ?? [:]
            s["username"] = nil
            s["usesLogin"] = usesLogin
            o["server"] = s
        }
        if let encrypted { o["encrypted"] = encrypted.json }
        return try JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    private init() {}

    init(json data: Data) throws {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], o["format"] as? String == Self.format,
              let version = o["version"] as? Int else {
            throw SettingsFileError("This isn’t a nasse-browser settings file.")
        }
        guard version <= Self.version else {
            throw SettingsFileError("This file was made by a newer version of nasse-browser. Update the app first (nasse-browser → Check for Updates…).")
        }
        if let value = o["server"] {
            guard let s = value as? [String: Any],
                  var server = try? JSONDecoder().decode(ServerSettings.self, from: JSONSerialization.data(withJSONObject: s)) else {
                throw SettingsFileError("The server settings in this file are damaged.")
            }
            server.username = ""
            server.host = Self.withoutLogin(address: server.host)
            server.normalize()
            guard ["http", "https"].contains(server.scheme), server.port.isEmpty || UInt16(server.port) != nil else {
                throw SettingsFileError("The server settings in this file are damaged.")
            }
            if !ServerSettings.vendors.contains(where: { $0.id == server.vendor }) { server.vendor = "other" }
            self.server = server
            usesLogin = s["usesLogin"] as? Bool ?? false
        }

        if let v = o["vpn"] as? [String: Any], let text = v["config"] as? String {
            plainVPN = (v["name"] as? String ?? "", OpenVPNConfig.withoutLogin(text))
        }
        for (key, value) in o["options"] as? [String: Any] ?? [:] {
            if let v = Self.rules[key]?(value) { options[key] = v }
        }
        // A folder or app that this Mac doesn't have: keep what is chosen here.
        for key in [PrefKey.downloadFolder, PrefKey.openWith] {
            guard let p = options[key] as? String, !p.isEmpty, !(key == PrefKey.openWith && p == OpenWith.defaultChoice) else { continue }
            let path = (p as NSString).expandingTildeInPath
            var isFolder: ObjCBool = false
            let ok = FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && isFolder.boolValue
                && (key == PrefKey.downloadFolder || path.hasSuffix(".app"))
            options[key] = ok ? path : nil
        }
        if let value = o["encrypted"] ?? o["logins"] {
            guard let e = SettingsSecrets.Encrypted(json: value) else { throw SettingsFileError("The encrypted settings in this file are damaged.") }
            encrypted = e
        }
        guard !parts.isEmpty || encrypted != nil || plainVPN != nil else { throw SettingsFileError("There are no settings in this file.") }
    }

    /// What the file has.
    var parts: Set<Part> {
        Set(Part.allCases.filter { part in
            part == .server ? server != nil : !part.keys.isDisjoint(with: options.keys)
        })
    }
}

/// "Export Settings…" and "Import Settings…".
@MainActor
enum SettingsTransfer {
    private static var defaults: UserDefaults { .standard }
    private static var app: AppModel { .shared }
    private static var vpn: VPNManager { .shared }

    private static var currentVPNConfig: String? { try? String(contentsOf: VPNManager.configURL, encoding: .utf8) }

    // MARK: Export

    static func export() {
        let panel = NSSavePanel()
        panel.title = "Export Settings"
        panel.prompt = "Export"
        panel.nameFieldStringValue = "nasse-browser settings.json"
        panel.allowedContentTypes = [.json]
        let choice = ExportChoice()
        let accessory = NSHostingView(rootView: ExportOptions(choice: choice, hasVPNConfig: vpn.hasConfig))
        accessory.frame.size = accessory.fittingSize
        panel.accessoryView = accessory
        panel.delegate = choice
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let secrets = secrets(for: choice.parts, logins: choice.includesLogins)
            var password = ""
            if !secrets.isEmpty {
                guard let new = newPassword(for: secrets) else { return }
                password = new
            }
            try export(choice.parts, secrets: secrets, password: password, to: url)
        } catch {
            show("The settings couldn’t be exported.", error.localizedDescription)
        }
    }

    static func export(_ parts: Set<SettingsFile.Part>, secrets: SettingsSecrets, password: String, to url: URL) throws {
        var file = SettingsFile.current(parts, server: app.settings, defaults: defaults)
        if !secrets.isEmpty { file.encrypted = try secrets.encrypted(password: password, addresses: file.addresses) }
        try file.json().write(to: url, options: .atomic)
        // Only for this account to read. (Not every disk has permissions.)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        AppLog.shared.add(.info, .app, "Exported the settings to “\(url.lastPathComponent)”")
    }

    static func secrets(for parts: Set<SettingsFile.Part>, logins: Bool) -> SettingsSecrets {
        func text(_ key: String) -> String { defaults.string(forKey: key) ?? "" }
        var l = SettingsSecrets()
        if parts.contains(.vpn), let config = currentVPNConfig {
            l.vpnName = vpn.configName
            l.vpnConfig = OpenVPNConfig.withoutLogin(config)
        }
        guard logins else { return l }
        if parts.contains(.server) { l.server = .init(username: app.settings.username, password: Keychain.readPassword()) }
        if parts.contains(.vpn) {
            l.vpn = .init(username: text(PrefKey.vpnUsername), password: Keychain.readSecret(account: "vpn-password"),
                          keyPassword: Keychain.readSecret(account: "vpn-key-password"))
        }
        if parts.contains(.synologyDrive) {
            l.dsm = .init(username: text(PrefKey.dsmUsername), password: Keychain.readSecret(account: "dsm-password"))
        }
        return l
    }

    /// Asks for the password that encrypts the secrets in an exported file. nil: cancelled.
    private static func newPassword(for secrets: SettingsSecrets) -> String? {
        let what = secrets.vpnConfig == nil ? "usernames and passwords" : secrets.hasLogins ? "VPN config, usernames and passwords" : "VPN config"
        var problem = ""
        while true {
            let (button, typed) = askPassword("Choose a password for the file",
                problem + "The \(what) in the file \(secrets.hasLogins ? "are" : "is") encrypted with it. You need it when you import the file, and it can’t be recovered.",
                fields: ["Password (at least 8 characters)", "The same password again"], buttons: ["Export", "Cancel"])
            guard button == 0 else { return nil }
            if typed[0].count < 8 { problem = "That password is too short.\n\n" }
            else if typed[0] != typed[1] { problem = "The passwords weren’t the same.\n\n" }
            else { return typed[0] }
        }
    }

    /// Returns the number of the button that was clicked and what was typed.
    private static func askPassword(_ title: String, _ text: String, fields: [String], buttons: [String]) -> (Int, [String]) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        buttons.forEach { alert.addButton(withTitle: $0) }
        let inputs = fields.map { placeholder in
            let f = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 230, height: 24))
            f.placeholderString = placeholder
            return f
        }
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 230, height: CGFloat(inputs.count) * 32 - 8))
        for (i, f) in inputs.enumerated() {
            f.frame.origin.y = CGFloat(inputs.count - 1 - i) * 32
            box.addSubview(f)
            f.nextKeyView = inputs[(i + 1) % inputs.count]
        }
        alert.accessoryView = box
        alert.window.initialFirstResponder = inputs[0]
        let response = alert.runModal()
        return (response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue, inputs.map(\.stringValue))
    }

    // MARK: Import

    /// The first time the app is opened: import settings, or enter them?
    static func askAtFirstStart(openSettings: @escaping () -> Void) {
        guard !defaults.bool(forKey: PrefKey.askedToImport) else { return }
        defaults.set(true, forKey: PrefKey.askedToImport)
        later { ask(openSettings) }
    }

    /// Runs `work` from the run loop. A dialog opened from a task or the main queue would hold up
    /// everything else that waits for them.
    private static func later(_ work: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.common]) { MainActor.assumeIsolated { work() } }
    }

    private static func ask(_ openSettings: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = "Welcome to nasse-browser"
        alert.informativeText = "Do you want to import your settings from a file?\n\nYou can make one on another Mac with nasse-browser → Export Settings…. You can also import settings later, from the same menu."
        alert.addButton(withTitle: "Import Settings…")
        alert.addButton(withTitle: "Set Up by Hand")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn {
            chooseAndImport(openSettings: openSettings, orElse: openSettings)
        } else {
            openSettings()
        }
    }

    /// `orElse` runs if nothing was imported, or there's still no server.
    static func chooseAndImport(openSettings: @escaping () -> Void, orElse: @escaping () -> Void = {}) {
        let panel = NSOpenPanel()
        panel.title = "Import Settings"
        panel.prompt = "Import"
        panel.allowedContentTypes = [.json]
        panel.message = "Choose a file made with nasse-browser → Export Settings…"
        guard panel.runModal() == .OK, let url = panel.url else { return orElse() }
        do {
            let file = try read(url)
            var secrets: SettingsSecrets?
            if let encrypted = file.encrypted {
                var problem = ""
                while secrets == nil {
                    let (button, typed) = askPassword("Enter the file’s password",
                        problem + "Part of the file (the VPN config, or usernames and passwords) is encrypted with the password that was chosen when it was exported.",
                        fields: ["Password"], buttons: ["Continue", "Cancel", "Import Without Them"])
                    if button == 2 { break }
                    guard button == 0 else { return orElse() }
                    do {
                        secrets = try SettingsSecrets(encrypted, password: typed[0], addresses: file.addresses)
                    } catch {
                        problem = error.localizedDescription + "\n\n"
                    }
                }
            }
            let plan = try Plan(file, secrets)
            guard confirm(plan) else { return orElse() }
            Task {
                do {
                    let missing = try await apply(plan)
                    if !missing.isEmpty {
                        later {
                            show("The settings were imported.", missing.joined(separator: "\n\n"))
                            openSettings()
                        }
                    } else if !app.settings.isComplete {
                        orElse()
                    }
                } catch {
                    later {
                        show("The settings couldn’t be imported.", error.localizedDescription)
                        orElse()
                    }
                }
            }
        } catch {
            show("The settings couldn’t be imported.", error.localizedDescription)
            orElse()
        }
    }

    static func read(_ url: URL) throws -> SettingsFile {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size < 5_000_000 else { throw SettingsFileError("This isn’t a nasse-browser settings file.") }
        return try SettingsFile(json: Data(contentsOf: url))
    }

    /// A checked file, and what importing it means here. Making one changes nothing.
    struct Plan {
        let file: SettingsFile
        let logins: SettingsSecrets?
        let vpnName: String
        let vpnConfig: String?
        let vpnChanges: Bool
        /// The file sends the saved logins somewhere else than where they were entered for.
        let forgetsLogins: Bool
        /// What is connected now has to be connected again.
        let reconnects: Bool

        /// `secrets`: the decrypted part of the file, or nil to import the rest without it.
        @MainActor init(_ file: SettingsFile, _ secrets: SettingsSecrets?) throws {
            self.file = file
            logins = secrets?.hasLogins == true ? secrets : nil
            vpnConfig = (secrets?.vpnConfig).map(OpenVPNConfig.withoutLogin) ?? file.plainVPN?.config
            let name = ((secrets?.vpnName ?? file.plainVPN?.name ?? "") as NSString).lastPathComponent
            vpnName = name.isEmpty ? "imported.ovpn" : name

            func prepared(_ text: String) throws -> String {
                try OpenVPNConfig.prepare(OpenVPNConfig.withoutLogin(text), baseDirectory: FileManager.default.temporaryDirectory).text
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let new = vpnConfig {
                guard OpenVPNConfig.isSelfContained(new) else {
                    throw SettingsFileError("The VPN config in this file refers to other files, so it can’t be imported.")
                }
                let text = try prepared(new)
                vpnChanges = currentVPNConfig.flatMap { try? prepared($0) } != text
            } else {
                vpnChanges = false
            }

            let old = app.settings, new = file.server ?? old
            func text(_ key: String) -> String { defaults.string(forKey: key) ?? "" }
            let sameServer = old.scheme == new.scheme && old.host == new.host && old.port == new.port
                && (old.allowSelfSigned || !new.allowSelfSigned)
            let sameDSM = (file.options[PrefKey.lanAddress] as? String).map { $0 == text(PrefKey.lanAddress) } ?? true
            let hasLogins = !old.username.isEmpty || !text(PrefKey.vpnUsername).isEmpty || !text(PrefKey.dsmUsername).isEmpty
                || !Keychain.readPassword().isEmpty
                || ["vpn-password", "vpn-key-password", "dsm-password"].contains { !Keychain.readSecret(account: $0).isEmpty }
            let forgetsLogins = hasLogins && !(sameServer && sameDSM && !vpnChanges)
            self.forgetsLogins = forgetsLogins

            var kept = new
            if !forgetsLogins { kept.username = old.username }
            let vpnOption = [PrefKey.vpnEnabled, PrefKey.vpnMode].contains { key in
                file.options[key].map { !($0 as AnyObject).isEqual(defaults.object(forKey: key)) } ?? false
            }
            reconnects = kept != old || vpnChanges || vpnOption || forgetsLogins || logins != nil || !app.isConnected
        }
    }

    private static func confirm(_ plan: Plan) -> Bool {
        let f = plan.file
        let parts = f.parts
        var lines: [String] = []
        if let server = f.server { lines.append("Server: " + (server.isComplete ? server.url : "none")) }
        if parts.contains(.vpn) || plan.vpnConfig != nil {
            lines.append("VPN: " + (plan.vpnConfig == nil ? "settings only, no config file" : plan.vpnName + (plan.vpnChanges ? "" : " (the same as now)")))
        }
        if let folders = f.options[PrefKey.hiddenFolders] as? [String] { lines.append("Hidden folders: \(folders.count)") }
        if parts.contains(.synologyDrive) { lines.append("Synology Drive settings") }
        if parts.contains(.app) {
            let folder = f.options[PrefKey.downloadFolder] as? String ?? ""
            lines.append("App settings" + (folder.isEmpty ? "" : " (downloads go to \((folder as NSString).abbreviatingWithTildeInPath))"))
        }
        // (Nothing to lose when the app is new.)
        if plan.logins != nil { lines.append("Usernames and passwords") }
        var notes = !app.settings.isComplete && !vpn.hasConfig ? [] : ["These replace your current ones." + (parts.count < SettingsFile.Part.allCases.count ? " Other settings stay as they are." : "")
                     + " To be able to go back, export your settings first."]
        if plan.forgetsLogins {
            notes.append("The file is for another server, VPN or address than you use now, so your saved usernames and passwords are removed."
                         + (plan.logins == nil ? " Enter them again after importing." : ""))
        }
        let active = plan.reconnects ? TransferManager.shared.activeCount : 0
        if active > 0 { notes.append("\(active) running transfer\(active == 1 ? " is" : "s are") stopped.") }

        let alert = NSAlert()
        alert.messageText = "Import these settings?"
        alert.informativeText = ([lines.joined(separator: "\n")] + notes).joined(separator: "\n\n")
        alert.addButton(withTitle: "Import")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Returns what the user still has to do, if anything.
    static func apply(_ plan: Plan) async throws -> [String] {
        let f = plan.file, logins = plan.logins
        // First what can fail.
        if plan.vpnChanges, let config = plan.vpnConfig { try vpn.importConfig(text: config, name: plan.vpnName) }

        if plan.reconnects { await app.stop(vpnToo: plan.vpnChanges) }
        if plan.forgetsLogins {
            Keychain.savePassword("")
            for a in ["vpn-password", "vpn-key-password", "dsm-password", "dsm-device"] { Keychain.saveSecret("", account: a) }
            for key in [PrefKey.vpnUsername, PrefKey.dsmUsername] { defaults.removeObject(forKey: key) }
        }
        for (key, value) in f.options { defaults.set(value, forKey: key) }
        if let l = logins?.server { Keychain.savePassword(l.password) }
        if let l = logins?.vpn {
            defaults.set(l.username, forKey: PrefKey.vpnUsername)
            Keychain.saveSecret(l.password, account: "vpn-password")
            Keychain.saveSecret(l.keyPassword ?? "", account: "vpn-key-password")
        }
        if let l = logins?.dsm {
            defaults.set(l.username, forKey: PrefKey.dsmUsername)
            Keychain.saveSecret(l.password, account: "dsm-password")
        }

        var server = f.server ?? app.settings
        let usedLogin = f.server == nil ? !server.username.isEmpty || defaults.bool(forKey: PrefKey.loginMissing) : f.usesLogin
        server.username = logins?.server?.username ?? (plan.forgetsLogins ? "" : app.settings.username)
        let loginMissing = usedLogin && server.username.isEmpty
        app.replaceSettings(server, loginMissing: loginMissing)
        if PreferencesModel.shared.loaded { PreferencesModel.shared.load() }
        AppLog.shared.add(.info, .app, "Imported settings" + (plan.forgetsLogins ? "; the saved logins were for other addresses and were removed" : ""))

        if plan.reconnects {
            Task { await app.connect() }
        } else {
            try? await app.applyTransferSettings()
            SynologySharing.shared.reset()
            SynologySharing.shared.refresh()
        }

        var missing: [String] = []
        if loginMissing { missing.append("Enter your username and password in Settings → Server.") }
        if vpn.enabled {
            if !vpn.hasConfig { missing.append("Choose your .ovpn file in Settings → VPN.") }
            if defaults.bool(forKey: PrefKey.vpnNeedsLogin), !vpn.usesServerLogin, vpn.vpnUsername.isEmpty {
                missing.append("Enter the VPN’s username and password in Settings → VPN.")
            }
            if defaults.bool(forKey: PrefKey.vpnNeedsKeyPassword), Keychain.readSecret(account: "vpn-key-password").isEmpty {
                missing.append("Enter the password of the VPN’s private key in Settings → VPN.")
            }
            await vpn.checkHelper()
            if !vpn.helperInstalled { missing.append("Set up the VPN helper in Settings → VPN.") }
        }
        if server.isComplete, SynologySharing.shared.isEnabled, !SynologySharing.shared.usesServerLogin, SynologySharing.shared.username.isEmpty {
            missing.append("Enter the DSM username and password in Settings → Sharing.")
        }
        return missing
    }

    private static func show(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }
}

/// The checkboxes in the export window.
@MainActor
final class ExportChoice: NSObject, ObservableObject, NSOpenSavePanelDelegate {
    /// What is sensitive (the VPN and the logins) has to be ticked.
    @Published var parts = Set(SettingsFile.Part.allCases).subtracting([.vpn])
    @Published var logins = false

    /// The logins go with the parts they're for.
    var hasLoginParts: Bool { !parts.isDisjoint(with: [.server, .vpn, .synologyDrive]) }
    var includesLogins: Bool { logins && hasLoginParts }

    func binding(_ part: SettingsFile.Part) -> Binding<Bool> {
        Binding { self.parts.contains(part) } set: { on in
            if on { self.parts.insert(part) } else { self.parts.remove(part) }
        }
    }

    /// The panel shows this error and stays open.
    func panel(_ sender: Any, validate url: URL) throws {
        if parts.isEmpty { throw SettingsFileError("Choose at least one thing to include.") }
    }
}

struct ExportOptions: View {
    @ObservedObject var choice: ExportChoice
    let hasVPNConfig: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Include:")
            Toggle("Server settings", isOn: choice.binding(.server))
            Toggle("Hidden folders", isOn: choice.binding(.hiddenFolders))
            Toggle("Synology Drive settings", isOn: choice.binding(.synologyDrive))
            Toggle("App settings (browser, search, transfers)", isOn: choice.binding(.app))
            Divider()
            Text("Include sensitive information:")
            Toggle(hasVPNConfig ? "VPN settings and keyfile (.ovpn)" : "VPN settings", isOn: choice.binding(.vpn))
            Toggle("Usernames and passwords", isOn: Binding { choice.includesLogins } set: { choice.logins = $0 })
                .disabled(!choice.hasLoginParts)
            Text("Encrypted with a password that you choose next. Usernames and passwords are saved for the server, Synology Drive and VPN, if those are ticked.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .toggleStyle(.checkbox)
        .padding(.horizontal, 20).padding(.vertical, 12)
        .frame(width: 380, alignment: .leading)
    }
}
