import CryptoKit
import Foundation
import Security

struct UpdateError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// "1.4" or "v1.4.2". Missing parts count as 0, so 1.4 equals 1.4.0.
struct AppVersion: Comparable, Sendable, CustomStringConvertible {
    let parts: [Int]

    init?(_ text: String) {
        let t = text.hasPrefix("v") ? String(text.dropFirst()) : text
        let p = t.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) ?? -1 }
        guard !p.isEmpty, p.count <= 4, p.allSatisfy({ $0 >= 0 }) else { return nil }
        parts = p
    }

    var description: String { parts.map(String.init).joined(separator: ".") }
    private var padded: [Int] { parts + Array(repeating: 0, count: 4 - parts.count) }
    static func == (a: AppVersion, b: AppVersion) -> Bool { a.padded == b.padded }
    static func < (a: AppVersion, b: AppVersion) -> Bool { a.padded.lexicographicallyPrecedes(b.padded) }
}

/// A release on GitHub, with its Mac download.
struct AppRelease: Equatable, Sendable {
    let version: AppVersion
    let notes: String
    let download: URL
    let size: Int64
    /// As GitHub reports it; nil if it doesn't.
    let sha256: String?

    static let latest = URL(string: "https://api.github.com/repos/lagipallero/nasse-browser/releases/latest")!
    static let page = URL(string: "https://github.com/lagipallero/nasse-browser/releases/latest")!
    private static let downloads = "https://github.com/lagipallero/nasse-browser/releases/download/"

    /// Reads GitHub's answer. Drafts and pre-releases are never the "latest" release.
    init(json data: Data) throws {
        guard let r = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = r["tag_name"] as? String, let version = AppVersion(tag) else {
            throw UpdateError("GitHub’s answer wasn’t understood.")
        }
        let assets = r["assets"] as? [[String: Any]] ?? []
        guard let asset = assets.first(where: { ($0["name"] as? String)?.hasSuffix("-macos-universal.zip") == true
                                                 && ($0["state"] as? String ?? "uploaded") == "uploaded" }),
              let link = asset["browser_download_url"] as? String, link.hasPrefix(Self.downloads),
              let url = URL(string: link) else {
            throw UpdateError("Version \(version) has no download for the Mac (yet). Try again later.")
        }
        self.version = version
        // The rest is about downloading and installing by hand.
        notes = (r["body"] as? String ?? "").replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n## Downloads").first!.trimmingCharacters(in: .whitespacesAndNewlines)
        download = url
        size = (asset["size"] as? NSNumber)?.int64Value ?? 0
        let digest = asset["digest"] as? String ?? ""
        sha256 = digest.hasPrefix("sha256:") ? String(digest.dropFirst(7)).lowercased() : nil
    }
}

/// Checks a downloaded update and puts it in place of the installed app.
enum UpdatePackage {
    /// Only an app signed with the certificate that signs the releases (scripts/make-signing-cert.sh)
    /// is installed, so a download that was swapped on the way, or on GitHub, is refused.
    /// release.sh checks new releases against this same line.
    static let requirement = #"identifier "local.nasse-browser" and certificate leaf = H"3c26c83ab9575232f32a573f2fcacf470568c65f""#

    /// Why the app at `app` can't be replaced, or nil if it can.
    static func obstacle(for app: URL) -> String? {
        let fm = FileManager.default
        if app.path.contains("/AppTranslocation/") {
            return "macOS runs this copy from a temporary, read-only place. Quit nasse-browser, move it to your Applications folder in Finder, and open it from there."
        }
        guard app.pathExtension == "app" else { return "This copy of nasse-browser isn’t an app that can be replaced." }
        guard fm.isWritableFile(atPath: app.path), fm.isWritableFile(atPath: app.deletingLastPathComponent().path) else {
            return "Your account isn’t allowed to replace nasse-browser in “\(app.deletingLastPathComponent().path)”."
        }
        return nil
    }

    /// Checks the zip, unpacks it into `folder` and checks the app in it. Returns the app.
    static func unpack(_ zip: URL, release: AppRelease, newerThan current: AppVersion, into folder: URL) throws -> URL {
        if let want = release.sha256, try sha256(of: zip) != want {
            throw UpdateError("The download is damaged (its checksum is wrong). Try again.")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        p.arguments = ["-xk", zip.path, folder.path]
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        let app = folder.appendingPathComponent("nasse-browser.app", isDirectory: true)
        guard p.terminationStatus == 0, FileManager.default.fileExists(atPath: app.path) else {
            throw UpdateError("The download couldn’t be unpacked.")
        }
        try checkSignature(of: app)

        let info = (try? PropertyListSerialization.propertyList(
            from: Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")), format: nil)) as? [String: Any]
        // An old version, signed like any other, mustn't pass for a new one.
        guard let version = (info?["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init),
              version == release.version, version > current else {
            throw UpdateError("The download isn’t version \(release.version), so it wasn’t installed.")
        }
        if let text = info?["LSMinimumSystemVersion"] as? String, let min = AppVersion(text) {
            let os = ProcessInfo.processInfo.operatingSystemVersion
            guard AppVersion("\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)")! >= min else {
                throw UpdateError("Version \(release.version) needs macOS \(min) or later.")
            }
        }
        return app
    }

    static func checkSignature(of app: URL) throws {
        var code: SecStaticCode?
        var req: SecRequirement?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &req) == errSecSuccess, let req,
              SecStaticCodeCheckValidity(code, flags, req) == errSecSuccess else {
            throw UpdateError("The download isn’t signed by the maker of nasse-browser, so it wasn’t installed.")
        }
    }

    static func sha256(of file: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: file)
        defer { try? h.close() }
        var hash = SHA256()
        while let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Puts `new` in place of `app` and returns where the old one went. If it fails, the old app is
    /// where it was.
    static func swap(_ app: URL, with new: URL, keepingOldIn folder: URL) throws -> URL {
        let fm = FileManager.default
        let old = folder.appendingPathComponent("previous.app", isDirectory: true)
        do {
            try fm.moveItem(at: app, to: old)
        } catch {
            throw UpdateError("macOS didn’t let nasse-browser replace itself. Allow it in System Settings → Privacy & Security → App Management and try again, or download the new version yourself.\n(\(error.localizedDescription))")
        }
        do {
            try fm.moveItem(at: new, to: app)
        } catch {
            try fm.moveItem(at: old, to: app)
            throw UpdateError("The new version couldn’t be put in place: \(error.localizedDescription)")
        }
        return old
    }

    /// Once this app has quit: opens the new one and removes the working folder with the old one in
    /// it. If the new one doesn't open, the old one comes back.
    static func relaunchAfterQuit(_ app: URL, old: URL, folder: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", """
            while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 0.2; done
            if /usr/bin/open "$2"; then /bin/rm -rf "$4"
            else /bin/mv "$2" "$4/failed.app" && /bin/mv "$3" "$2" && /usr/bin/open "$2"; fi
            """, "nasse-update", String(getpid()), app.path, old.path, folder.path]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
    }
}

/// One file download with progress. (URLSession's async download doesn't report any.)
final class UpdateDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let onProgress: @Sendable (Int64) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var failure: Error?

    private init(to destination: URL, onProgress: @escaping @Sendable (Int64) -> Void) {
        self.destination = destination
        self.onProgress = onProgress
    }

    static func run(_ url: URL, to destination: URL, onProgress: @escaping @Sendable (Int64) -> Void) async throws {
        let d = UpdateDownload(to: destination, onProgress: onProgress)
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let session = URLSession(configuration: cfg, delegate: d, delegateQueue: queue)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: url)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                d.continuation = c           // before resume(), so no callback can come earlier
                task.resume()
            }
        } onCancel: { task.cancel() }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        onProgress(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        do {
            let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw UpdateError("GitHub didn’t send the update (HTTP \(status)).") }
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            failure = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error ?? failure { continuation?.resume(throwing: error) } else { continuation?.resume() }
        continuation = nil
    }
}
