import AppKit
import Foundation
import Security
import UniformTypeIdentifiers

// MARK: - Formatting

enum Fmt {
    static func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    static func speed(_ bytesPerSecond: Double) -> String {
        bytes(Int64(bytesPerSecond)) + "/s"
    }

    // Fixed-precision variants for the Transfers window: always exactly two decimals,
    // so the numbers don't jump around while they update.

    private static func twoDecimals(_ v: Double) -> String {
        String(format: "%.2f", locale: Locale.current, v)
    }

    /// 0.00 B, 512.00 B, 12.30 MB, 1.25 GB … (1000-based, like Finder).
    static func bytesFixed(_ n: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB", "PB"]
        var v = Double(max(0, n))
        var i = 0
        while v >= 999.995 && i < units.count - 1 {   // 999.995 would round to "1000.00"
            v /= 1000
            i += 1
        }
        return "\(twoDecimals(v)) \(units[i])"
    }

    static func speedFixed(_ bytesPerSecond: Double) -> String {
        bytesFixed(Int64(bytesPerSecond)) + "/s"
    }

    /// 12.50 s, 3.25 min, 1.20 h.
    static func durationFixed(_ seconds: Double) -> String {
        let s = max(0, seconds)
        if s < 60 { return "\(twoDecimals(s)) s" }
        if s < 3600 { return "\(twoDecimals(s / 60)) min" }
        return "\(twoDecimals(s / 3600)) h"
    }

    static let date: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.doesRelativeDateFormatting = true
        return f
    }()

    private static let durationFormatter: DateComponentsFormatter = {
        let f = DateComponentsFormatter()
        f.unitsStyle = .abbreviated
        f.allowedUnits = [.hour, .minute, .second]
        f.maximumUnitCount = 2
        return f
    }()

    static func duration(_ seconds: Int) -> String {
        durationFormatter.string(from: TimeInterval(seconds)) ?? "\(seconds)s"
    }

    private static let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// rclone returns RFC3339 timestamps, sometimes with nanosecond fractions.
    static func parseDate(_ s: String?) -> Date? {
        guard let s else { return nil }
        if let d = isoPlain.date(from: s) { return d }
        let stripped = s.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return isoPlain.date(from: stripped)
    }
}

/// Helpers for reading numbers out of JSONSerialization output.
enum JSON {
    static func int64(_ v: Any?) -> Int64 { (v as? NSNumber)?.int64Value ?? 0 }
    static func int(_ v: Any?) -> Int { (v as? NSNumber)?.intValue ?? 0 }
    static func double(_ v: Any?) -> Double { (v as? NSNumber)?.doubleValue ?? 0 }
}

// MARK: - Remote paths

/// Remote paths are relative to the configured WebDAV root, without leading or trailing slashes.
/// The empty string is the root.
enum RemotePath {
    static let remoteName = "nas"

    static func fs(_ path: String) -> String { "\(remoteName):" + path }
    static var rootFs: String { fs("") }

    static func join(_ dir: String, _ name: String) -> String {
        dir.isEmpty ? name : dir + "/" + name
    }

    static func parent(_ path: String) -> String {
        guard let r = path.range(of: "/", options: .backwards) else { return "" }
        return String(path[..<r.lowerBound])
    }

    static func name(_ path: String) -> String {
        guard let r = path.range(of: "/", options: .backwards) else { return path }
        return String(path[r.upperBound...])
    }

    static func display(_ path: String) -> String { "/" + path }

    /// Percent-encodes each path component (ASCII unreserved characters only) for use in a URL.
    static func urlEncoded(_ path: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return path.split(separator: "/", omittingEmptySubsequences: false)
            .map { String($0).addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0) }
            .joined(separator: "/")
    }

    /// True if `path` is `ancestor` or lies inside it.
    static func isWithin(_ path: String, _ ancestor: String) -> Bool {
        ancestor.isEmpty || path == ancestor || path.hasPrefix(ancestor + "/")
    }
}

// MARK: - File type info (icons and kind strings, cached per extension)

@MainActor
enum FileTypeInfo {
    private static var icons: [String: NSImage] = [:]
    private static var kinds: [String: String] = [:]

    private static func key(name: String, isDir: Bool) -> String {
        isDir ? "/" : (name as NSString).pathExtension.lowercased()
    }

    static func utType(name: String, isDir: Bool) -> UTType {
        if isDir { return .folder }
        let ext = (name as NSString).pathExtension
        return ext.isEmpty ? .data : (UTType(filenameExtension: ext) ?? .data)
    }

    static func icon(name: String, isDir: Bool) -> NSImage {
        let k = key(name: name, isDir: isDir)
        if let i = icons[k] { return i }
        let image = NSWorkspace.shared.icon(for: utType(name: name, isDir: isDir))
        image.size = NSSize(width: 16, height: 16)
        icons[k] = image
        return image
    }

    static func kind(name: String, isDir: Bool) -> String {
        let k = key(name: name, isDir: isDir)
        if let s = kinds[k] { return s }
        let s: String
        if isDir {
            s = "Folder"
        } else {
            s = utType(name: name, isDir: false).localizedDescription ?? "Document"
        }
        kinds[k] = s
        return s
    }
}

// MARK: - Local file naming

enum LocalFiles {
    static func isLink(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeSymbolicLink
    }

    /// The setting: whether to use what a link points to.
    static var followsLinks: Bool { UserDefaults.standard.bool(forKey: PrefKey.followLinks) }

    /// What was chosen in an open panel. The panel follows links by itself, so if they shouldn't be, set
    /// `resolvesAliases` to `followsLinks`. This then follows only the Finder's aliases.
    static func chosen(_ panel: NSOpenPanel) -> [URL] {
        panel.resolvesAliases ? panel.urls : panel.urls.map { url in
            let isAlias = (try? url.resourceValues(forKeys: [.isAliasFileKey]).isAliasFile) ?? false
            return isAlias && !isLink(url) ? (try? URL(resolvingAliasFileAt: url)) ?? url : url
        }
    }

    /// Returns `dir/name`, or `dir/name 2.ext`, `dir/name 3.ext` … if it already exists.
    /// `taken`: whether something will be there soon.
    static func uniqueURL(in dir: URL, name: String, taken: (URL) -> Bool = { _ in false }) -> URL {
        let fm = FileManager.default
        var candidate = dir.appendingPathComponent(name)
        guard fm.fileExists(atPath: candidate.path) || taken(candidate) else { return candidate }
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var n = 2
        repeat {
            let newName = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            candidate = dir.appendingPathComponent(newName)
            n += 1
        } while fm.fileExists(atPath: candidate.path) || taken(candidate)
        return candidate
    }
}

// MARK: - Keychain

/// Stores the WebDAV password in the login keychain through Apple's /usr/bin/security tool.
///
/// Why not SecItem directly: for apps without an Apple developer team ID, macOS ties a Keychain
/// item to the exact build (its cdhash), so every rebuild would ask for access again. An item the
/// `security` tool creates belongs to that tool instead, so no dialog appears after rebuilds.
/// Trade-off: any process of this user can read it with the same tool, similar to how rclone keeps
/// passwords in rclone.conf. The value is base64-encoded so non-ASCII passwords survive the tool's
/// text output.
enum Keychain {
    private static let service = "nasse-browser.webdav"
    private static let account = "webdav-password"
    private static let tool = "/usr/bin/security"

    /// Created by earlier versions through SecItem (bound to a specific build).
    private static let legacyService = "nasse-browser"

    static func readPassword() -> String {
        if let out = run(["find-generic-password", "-s", service, "-a", account, "-w"]),
           let data = Data(base64Encoded: out.trimmingCharacters(in: .whitespacesAndNewlines)),
           let password = String(data: data, encoding: .utf8) {
            return password
        }
        // One-time move from the old entry (macOS may ask one last time to allow reading it).
        let legacy = readLegacyPassword()
        if !legacy.isEmpty { savePassword(legacy) }
        return legacy
    }

    static func savePassword(_ password: String) {
        guard !password.isEmpty else {
            _ = run(["delete-generic-password", "-s", service, "-a", account])
            return
        }
        add(password, service: service, account: account, label: "nasse-browser WebDAV password")
    }

    /// The whole command goes in through stdin, so the secret never appears in the process list.
    /// (Not with "-w" as the last argument, which asks for it: that cuts it off at 128 characters.)
    private static func add(_ value: String, service: String, account: String, label: String) {
        let encoded = Data(value.utf8).base64EncodedString()
        guard encoded.count <= 3000,               // the tool reads lines of up to 4096
              run(["-i"], stdin: "add-generic-password -U -s \"\(service)\" -a \"\(account)\" -l \"\(label)\" -w \"\(encoded)\"\n") != nil else {
            Task { @MainActor in AppLog.shared.add(.error, .app, "Could not save “\(account)” in the Keychain") }
            return
        }
    }

    /// Other secrets (the VPN login), stored the same way under their own account name.
    static func readSecret(account: String) -> String {
        guard let out = run(["find-generic-password", "-s", "nasse-browser.secrets", "-a", account, "-w"]),
              let data = Data(base64Encoded: out.trimmingCharacters(in: .whitespacesAndNewlines)) else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func saveSecret(_ value: String, account: String) {
        guard !value.isEmpty else {
            _ = run(["delete-generic-password", "-s", "nasse-browser.secrets", "-a", account])
            return
        }
        add(value, service: "nasse-browser.secrets", account: account, label: "nasse-browser \(account)")
    }

    private static func readLegacyPassword() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: legacyService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Runs the security tool; returns stdout on success, nil on failure.
    private static func run(_ args: [String], stdin: String? = nil) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        let input = Pipe()
        p.standardInput = input
        do { try p.run() } catch { return nil }
        if let stdin { input.fileHandleForWriting.writeIgnoringClosedPipe(stdin) }
        try? input.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

extension FileHandle {
    /// For a tool's stdin: if the tool has already exited, nothing happens. (A plain write would end
    /// the app then.)
    func writeIgnoringClosedPipe(_ text: String) {
        _ = fcntl(fileDescriptor, F_SETNOSIGPIPE, 1)
        try? write(contentsOf: Data(text.utf8))
    }
}

extension Notification.Name {
    static let nasseShowTransfers = Notification.Name("nasse.showTransfers")
    static let nasseConnectionRestored = Notification.Name("nasse.connectionRestored")
    static let nasseServerUnreachable = Notification.Name("nasse.serverUnreachable")
}

// MARK: - Opening files

/// Which app "Open" uses: a chosen app (VLC by default) that gets a stream URL,
/// or the system default app for the file type (the file is downloaded first).
enum OpenWith {
    static let vlcBundleID = "org.videolan.vlc"
    static let defaultChoice = "default"

    static var choice: String { UserDefaults.standard.string(forKey: PrefKey.openWith) ?? "" }
    static var usesSystemDefault: Bool { choice == defaultChoice }

    static var vlcURL: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: vlcBundleID) }

    /// The favourite app, or nil if it's VLC and VLC isn't installed (or the system default is chosen).
    static var appURL: URL? {
        if usesSystemDefault { return nil }
        if !choice.isEmpty, FileManager.default.fileExists(atPath: choice) {
            return URL(fileURLWithPath: choice)
        }
        return vlcURL
    }

    static func displayName(of app: URL) -> String {
        var name = FileManager.default.displayName(atPath: app.path)
        if name.hasSuffix(".app") { name.removeLast(4) }
        return name
    }

    /// "VLC", "IINA" …; "VLC" also when VLC is missing (the menu item then offers to install it).
    static var appName: String { appURL.map(displayName) ?? "VLC" }

    /// Where files opened with the default app are downloaded to.
    static var tempFolder: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("nasse-browser/Opened", isDirectory: true)
    }

    /// Removes temporary copies older than a day.
    static func cleanUpTempFolder() {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: tempFolder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-24 * 3600)
        for d in dirs {
            let mod = (try? d.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if mod < cutoff { try? fm.removeItem(at: d) }
        }
    }
}

// MARK: - Name filter (hide files)

enum NameFilter {
    static let defaultPatterns = ".*, #*"

    /// The hide patterns from preferences, or [] when hiding by name is off.
    static var patterns: [String] {
        guard UserDefaults.standard.bool(forKey: PrefKey.hideEnabled) else { return [] }
        return (UserDefaults.standard.string(forKey: PrefKey.hidePatterns) ?? defaultPatterns)
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    static func matches(_ name: String, _ patterns: [String]) -> Bool {
        patterns.contains { fnmatch($0, name, FNM_CASEFOLD) == 0 }
    }
}

/// What is hidden from view: names that match the patterns in Settings, and folders hidden with
/// the context menu. Nothing changes on the server.
struct HiddenItems: Equatable, Sendable {
    var patterns: [String] = []
    var folders: Set<String> = []

    static var current: HiddenItems { HiddenItems(patterns: NameFilter.patterns, folders: savedFolders) }
    /// Nothing while hidden items are shown (View menu).
    static var active: HiddenItems { isShowing ? HiddenItems() : current }
    static var isShowing: Bool { UserDefaults.standard.bool(forKey: PrefKey.showHidden) }

    func contains(name: String, path: String, isDir: Bool) -> Bool {
        (isDir && folders.contains(path)) || NameFilter.matches(name, patterns)
    }

    private(set) static var savedFolders: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: PrefKey.hiddenFolders) ?? []) }
        set { if newValue != savedFolders { UserDefaults.standard.set(newValue.sorted(), forKey: PrefKey.hiddenFolders) } }
    }

    static func setHidden(_ hidden: Bool, _ paths: [String]) {
        if hidden { savedFolders.formUnion(paths) } else { savedFolders.subtract(paths) }
    }

    /// A folder was renamed or moved in the app: it stays hidden, and so do the folders in it.
    static func moved(_ path: String, to dest: String) {
        savedFolders = Set(savedFolders.map { RemotePath.isWithin($0, path) ? dest + $0.dropFirst(path.count) : $0 })
    }

    /// A folder was deleted in the app: a new one with the same name isn't hidden.
    static func deleted(_ path: String) {
        savedFolders = savedFolders.filter { !RemotePath.isWithin($0, path) }
    }
}
