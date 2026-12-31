import Foundation

/// A public link made with Synology Drive.
struct DriveLink: Equatable, Sendable {
    /// Identifies the link when removing it.
    var id: String
    var url: String
    /// "viewer", "commenter", "editor"…
    var role: String
    var hasPassword: Bool
    var expires: Date?
}

enum DSMError: LocalizedError {
    /// The address answered, but not as a Synology NAS does.
    case notSynology
    case driveMissing
    /// 2-factor login: DSM wants a code. `wrongCode`: the one that was sent wasn't accepted.
    case codeNeeded(wrongCode: Bool)
    case login(Int)
    case api(name: String, method: String, code: Int)
    case message(String)

    /// The session ended (or the VPN gave this Mac a new address): logging in again fixes it.
    var sessionEnded: Bool {
        if case .api(_, _, let code) = self { return [106, 107, 119, 150].contains(code) }
        return false
    }

    /// Synology Drive doesn't have the item: it has to be set up in DSM.
    var unknownItem: Bool {
        if case .api(_, _, let code) = self { return [1000, 1003, 1036].contains(code) }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .notSynology:
            return "This isn’t a Synology NAS, or its LAN address is different. You can set the address in Settings → Sharing."
        case .driveMissing:
            return "Synology Drive isn’t available on this NAS. Install and start “Synology Drive Server” in DSM’s Package Center."
        case .codeNeeded(let wrong):
            return wrong ? "DSM didn’t accept the 2-factor code." : "DSM asks for a 2-factor code."
        case .login(let code):
            switch code {
            case 400: return "DSM rejected the username or password. Check them in Settings → Sharing."
            case 401: return "This DSM account is disabled."
            case 402, 405: return "This account isn’t allowed to log in to DSM."
            case 406: return "DSM requires 2-factor authentication for this account. Set it up by logging in to DSM in a web browser first."
            case 407: return "DSM has blocked this computer’s address after too many failed logins. An administrator can remove it in Control Panel → Security → Protection."
            case 408, 409, 410: return "The password of this DSM account has expired. Log in to DSM in a web browser to change it."
            default: return "Logging in to DSM failed (error \(code))."
            }
        case .api(let name, let method, let code):
            switch code {
            case 102: return Self.driveMissing.errorDescription
            case 105, 115, 160, 1002:
                return "This account isn’t allowed to share this item with Synology Drive. Sharing needs the Manager permission on it, and public links must be allowed in the Synology Drive Admin Console."
            case 1000, 1003, 1036:
                return "Synology Drive doesn’t know this item. Its shared folder must be turned on as a team folder in the Synology Drive Admin Console. New items can take a moment to appear."
            default: return "Synology Drive reported error \(code) (\(name.replacingOccurrences(of: "SYNO.", with: "")) \(method))."
            }
        case .message(let text): return text
        }
    }
}

/// Talks to DSM's web API: finds out whether a server is a Synology NAS, logs in, and makes public
/// links with Synology Drive.
///
/// The login is described in Synology's "DSM Login Web API Guide". Synology doesn't document the
/// Drive calls; these are the ones its own web and mobile apps use.
actor DSMClient {
    static let driveAPI = "SYNO.SynologyDrive.AdvanceSharing"
    private static let filesAPI = "SYNO.SynologyDrive.Files"
    private static let authAPI = "SYNO.API.Auth"
    private static let sharesAPI = "SYNO.FileStation.List"
    private static let md5API = "SYNO.FileStation.MD5"

    private struct API {
        let path: String
        let maxVersion: Int
        /// The API wants its text parameters as JSON strings (in quotes).
        let json: Bool
    }

    /// Changes only if DSM forwards http to https.
    private var base: URL
    private let http: DSMTransport
    private var apis: [String: API]?
    private var sid: String?
    private var token: String?

    init(base: URL, allowSelfSigned: Bool) {
        self.base = base
        http = DSMTransport(host: base.host ?? "", allowSelfSigned: allowSelfSigned)
    }

    var isLoggedIn: Bool { sid != nil }

    /// Asks which APIs the server has; this needs no login. Throws `notSynology` if something else
    /// answered. Returns whether Synology Drive is there.
    @discardableResult
    func discover() async throws -> Bool {
        var c = URLComponents(url: endpoint("entry.cgi"), resolvingAgainstBaseURL: false)!
        c.queryItems = ["api": "SYNO.API.Info", "version": "1", "method": "query",
                        "query": "\(Self.authAPI),\(Self.driveAPI),\(Self.filesAPI),\(Self.sharesAPI),\(Self.md5API)"].map { URLQueryItem(name: $0, value: $1) }
        let (data, response) = try await http.send(URLRequest(url: c.url!))
        guard response.statusCode == 200,
              let r = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = r["data"] as? [String: [String: Any]], list[Self.authAPI] != nil else { throw DSMError.notSynology }
        // DSM may forward http to https: from here on, use the address that answered.
        if let final = response.url, var f = URLComponents(url: final, resolvingAgainstBaseURL: false),
           f.path.hasSuffix("/webapi/entry.cgi") {
            f.path.removeLast("/webapi/entry.cgi".count)
            f.query = nil
            if let url = f.url { base = url }
        }
        apis = list.compactMapValues { v in
            guard let path = v["path"] as? String else { return nil }
            return API(path: path, maxVersion: (v["maxVersion"] as? NSNumber)?.intValue ?? 1,
                       json: (v["requestFormat"] as? String) == "JSON")
        }
        return apis?[Self.driveAPI] != nil
    }

    /// Logs in. With a 2-factor `code`, DSM also returns an ID for this device; passing it next
    /// time makes the code unnecessary.
    func login(user: String, password: String, code: String? = nil, deviceID: String? = nil) async throws -> String? {
        if apis == nil { try await discover() }
        guard let auth = apis?[Self.authAPI] else { throw DSMError.notSynology }
        var p = ["account": user, "passwd": password, "session": "SynologyDrive", "format": "sid", "enable_syno_token": "yes"]
        if let code {
            p["otp_code"] = code
            p["enable_device_token"] = "yes"
            p["device_name"] = "nasse-browser"
        } else if let deviceID {
            p["device_id"] = deviceID
            p["device_name"] = "nasse-browser"
        }
        sid = nil
        token = nil
        do {
            let r = try await post(auth.path, Self.authAPI, version: min(6, auth.maxVersion), method: "login", p)
            guard let newSid = r["sid"] as? String, !newSid.isEmpty else { throw DSMError.message("DSM’s answer to the login wasn’t understood.") }
            sid = newSid
            token = r["synotoken"] as? String
            return code == nil ? nil : (r["did"] as? String ?? r["device_id"] as? String)
        } catch DSMError.api(_, _, let error) {
            switch error {
            case 403: throw DSMError.codeNeeded(wrongCode: false)
            case 404: throw DSMError.codeNeeded(wrongCode: code != nil)   // else: DSM forgot this device
            default: throw DSMError.login(error)
            }
        }
    }

    // MARK: Public links

    /// The item's public link, or nil if it doesn't have one.
    func publicLink(for path: String) async throws -> DriveLink? {
        do {
            return link(from: try await drive("get", ["path": path]))
        } catch DSMError.api(_, _, 1036) {
            return nil                     // "sharing link not created"
        }
    }

    /// Makes a public link. People who have it can view and download the item.
    func createPublicLink(for path: String) async throws -> DriveLink {
        guard let link = link(from: try await drive("create", ["path": path])) else {
            throw DSMError.message("Synology Drive didn’t return a link.")
        }
        return link
    }

    func removePublicLink(_ link: DriveLink, for path: String) async throws {
        _ = try await drive("delete", ["path": path, "sharing_link": link.id])
    }

    /// Everything this account has shared ("Shared with others" in Synology Drive), by Drive path.
    /// The value tells whether the item has a public link; if not, it's shared with certain people only.
    func sharedItems() async throws -> [String: Bool] {
        let pageSize = 500
        var out: [String: Bool] = [:]
        for page in 0..<20 {                // more than enough; and never an endless loop
            let r = try await drive("shared_with_others", ["offset": page * pageSize, "limit": pageSize],
                                    api: Self.filesAPI, version: 11)
            guard let items = r["items"] as? [[String: Any]] else {
                throw DSMError.message("Synology Drive’s list of shared items wasn’t understood.")
            }
            for item in items {
                guard let path = item["display_path"] as? String, !path.isEmpty else { continue }
                out[path] = (item["adv_shared"] as? NSNumber)?.boolValue ?? false
            }
            if items.count < pageSize { break }
        }
        return out
    }

    /// Used and total bytes of the volumes that hold the shared folders this account sees.
    /// ("list_share" in Synology's "File Station API Guide". It needs the right to use File Station.)
    func storage() async throws -> Storage? {
        guard let api = apis?[Self.sharesAPI] else { return nil }
        let r = try await post(api.path, Self.sharesAPI, version: min(2, api.maxVersion), method: "list_share",
                               ["additional": #"["real_path","volume_status"]"#])
        var volumes: [String: Storage] = [:]        // several shared folders can be on the same volume
        for share in r["shares"] as? [[String: Any]] ?? [] {
            guard let more = share["additional"] as? [String: Any], let v = more["volume_status"] as? [String: Any],
                  let free = (v["freespace"] as? NSNumber)?.int64Value, let total = (v["totalspace"] as? NSNumber)?.int64Value,
                  total > 0, (0...total).contains(free) else { continue }
            let volume = (more["real_path"] as? String)?.split(separator: "/").first.map(String.init) ?? "\(total)"
            volumes[volume] = Storage(used: total - free, total: total)
        }
        guard !volumes.isEmpty else { return nil }
        return Storage(used: volumes.values.reduce(0) { $0 + $1.used }, total: volumes.values.reduce(0) { $0 + $1.total })
    }

    /// The MD5 checksum of a file, which the NAS calculates itself. `path` starts with a shared folder.
    /// (In the "File Station API Guide". It needs the right to use File Station.)
    func md5(of path: String) async throws -> String {
        guard apis?[Self.md5API] != nil else { throw DSMError.message("File Station isn’t available on this NAS.") }
        // "ä" can be one character or two (a + ¨). A file that was there before keeps its own way, and
        // File Station can refuse the one with two ("illegal name"), which is how macOS often writes it.
        var refused = false
        for (i, name) in [path, path.precomposedStringWithCanonicalMapping, path.decomposedStringWithCanonicalMapping].enumerated()
        where i == 0 || !name.utf8.elementsEqual(path.utf8) {
            do {
                if let md5 = try await md5IfFound(name) { return md5 }
            } catch is NameRefused {
                refused = true
            }
        }
        throw CopyCheck.FileError(message: refused ? "File Station doesn’t accept the file’s name or path (error 418)."
                                                   : "File Station can’t find the file.")
    }

    private struct NameRefused: Error {}

    private func md5IfFound(_ path: String) async throws -> String? {
        do {
            let start = try await drive("start", ["file_path": path], api: Self.md5API, version: 2)
            guard let id = start["taskid"] as? String else { throw DSMError.message("File Station’s answer wasn’t understood.") }
            do {
                var wait: UInt64 = 100_000_000, unanswered = 0
                while true {
                    try await Task.sleep(nanoseconds: wait)
                    wait = min(2_000_000_000, wait * 3 / 2)
                    do {
                        let r = try await drive("status", ["taskid": id], api: Self.md5API, version: 2)
                        unanswered = 0
                        guard (r["finished"] as? NSNumber)?.boolValue == true else { continue }
                        guard let md5 = r["md5"] as? String, !md5.isEmpty else {
                            throw CopyCheck.FileError(message: "File Station didn’t return a checksum.")
                        }
                        return md5.lowercased()
                    } catch let error as URLError where error.code != .cancelled && unanswered < 2 {
                        unanswered += 1          // a large file takes minutes: don't start over right away
                    }
                }
            } catch {
                if Task.isCancelled {            // no use for it any more: spare the NAS the work
                    Task { _ = try? await self.drive("stop", ["taskid": id], api: Self.md5API, version: 2) }
                }
                throw error
            }
        } catch DSMError.api(let name, let method, let code) {
            switch code {
            case 106, 107, 119, 150: throw DSMError.api(name: name, method: method, code: code)     // log in again
            case 102...105: throw DSMError.message("This account isn’t allowed to use File Station.")
            case 407: throw CopyCheck.FileError(message: "This account isn’t allowed to read the file in File Station.")
            case 408: return nil
            case 418: throw NameRefused()
            default: throw CopyCheck.FileError(message: "File Station reported error \(code).")
            }
        }
    }

    private func link(from r: [String: Any]) -> DriveLink? {
        let id = r["sharing_link"] as? String ?? ""
        var url = r["url"] as? String ?? ""
        if url.isEmpty && !id.isEmpty { url = base.appendingPathComponent("d/s/\(id)").absoluteString }
        guard !url.isEmpty else { return nil }
        let due = (r["due_date"] as? NSNumber)?.doubleValue ?? 0
        return DriveLink(id: id, url: url, role: r["role"] as? String ?? "",
                         hasPassword: !(r["protect_password"] as? String ?? "").isEmpty,
                         expires: due > 0 ? Date(timeIntervalSince1970: due) : nil)
    }

    /// `params`: texts and numbers. `version` is the newest one to use.
    private func drive(_ method: String, _ params: [String: Any], api name: String = DSMClient.driveAPI,
                       version: Int = 1) async throws -> [String: Any] {
        guard let api = apis?[name] else { throw DSMError.driveMissing }
        let p = params.mapValues { v in (v as? String).map { api.json ? Self.jsonString($0) : $0 } ?? "\(v)" }
        return try await post(api.path, name, version: min(version, api.maxVersion), method: method, p)
    }

    // MARK: Requests

    private func endpoint(_ path: String) -> URL { base.appendingPathComponent("webapi/" + path) }

    /// Everything goes in the body, so the password and session never end up in a server's URL log.
    private func post(_ path: String, _ api: String, version: Int, method: String, _ params: [String: String]) async throws -> [String: Any] {
        var p = params
        p["api"] = api
        p["version"] = String(version)
        p["method"] = method
        var request = URLRequest(url: endpoint(path))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        // Not as the documented "_sid" parameter: APIs that take JSON (Drive's do) try to read that as
        // JSON too, and then don't find the session (error 119).
        if let sid { request.setValue("id=\(sid)", forHTTPHeaderField: "Cookie") }
        if let token { request.setValue(token, forHTTPHeaderField: "X-SYNO-TOKEN") }
        request.httpBody = Data(p.map { "\(Self.formEncoded($0))=\(Self.formEncoded($1))" }.joined(separator: "&").utf8)
        let (data, response) = try await http.send(request)
        guard let r = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let ok = r["success"] as? Bool else {
            throw DSMError.message("DSM gave an unexpected answer (HTTP \(response.statusCode)).")
        }
        guard ok else {
            let code = ((r["error"] as? [String: Any])?["code"] as? NSNumber)?.intValue ?? 100
            throw DSMError.api(name: api, method: method, code: code)
        }
        return r["data"] as? [String: Any] ?? [:]
    }

    private static func formEncoded(_ s: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    private static func jsonString(_ s: String) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: s, options: [.fragmentsAllowed, .withoutEscapingSlashes]) else { return s }
        return String(decoding: d, as: UTF8.self)
    }
}

/// URLSession for one DSM server: accepts its own certificate if allowed, and never lets a redirect
/// take a request to another server or from https to http.
private final class DSMTransport: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let host: String
    private let allowSelfSigned: Bool
    private let session: URLSession

    init(host: String, allowSelfSigned: Bool) {
        self.host = host
        self.allowSelfSigned = allowSelfSigned
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        session = URLSession(configuration: cfg)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request, delegate: self)
        guard let http = response as? HTTPURLResponse else { throw DSMError.notSynology }
        return (data, http)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        let from = task.currentRequest?.url
        guard task.originalRequest?.httpMethod == "GET", request.url?.host == host,
              !(from?.scheme == "https" && request.url?.scheme != "https") else { return nil }
        return request
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        if allowSelfSigned, challenge.protectionSpace.host == host,
           challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            return (.useCredential, URLCredential(trust: trust))
        }
        return (.performDefaultHandling, nil)
    }
}

// MARK: - Addresses and paths

enum SynologyAddress {
    /// "nas.example.com", "https://192.168.1.10:5001/"… as a URL. Without a scheme: `scheme`; without a
    /// port: DSM's own port, if `dsmPorts`.
    static func url(from text: String, scheme: String = "https", dsmPorts: Bool) -> URL? {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.contains("://") { s = "\(scheme)://\(s)" }
        while s.hasSuffix("/") { s.removeLast() }
        guard var c = URLComponents(string: s), let host = c.host, !host.isEmpty,
              let sch = c.scheme?.lowercased(), sch == "http" || sch == "https" else { return nil }
        c.scheme = sch
        c.query = nil
        c.fragment = nil
        c.user = nil
        c.password = nil
        if dsmPorts && c.port == nil && c.path.isEmpty { c.port = sch == "https" ? 5001 : 5000 }
        return c.url
    }

    /// The link with the NAS's public address in place of the one DSM put in it (over a VPN that
    /// can be the NAS's private address).
    static func publicURL(_ link: String, address: URL?) -> String {
        guard let address, let a = URLComponents(url: address, resolvingAgainstBaseURL: false),
              var c = URLComponents(string: link) else { return link }
        c.scheme = a.scheme
        c.host = a.host
        c.port = a.port
        if !a.path.isEmpty && !c.path.hasPrefix(a.path + "/") { c.path = a.path + c.path }
        return c.string ?? link
    }

    /// True if the address only works inside a local network or VPN.
    static func isPrivate(host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h.contains(":") { return h == "::1" || h.hasPrefix("fe80:") || h.hasPrefix("fc") || h.hasPrefix("fd") }
        let parts = h.split(separator: ".", omittingEmptySubsequences: false)
        let n = parts.compactMap { UInt8($0) }
        if parts.count == 4 && n.count == 4 {
            return n[0] == 10 || n[0] == 127 || (n[0] == 172 && (16...31).contains(n[1])) || (n[0] == 192 && n[1] == 168)
                || (n[0] == 169 && n[1] == 254) || (n[0] == 100 && (64...127).contains(n[1]))
        }
        return parts.count == 1 || [".local", ".lan", ".home", ".internal", ".home.arpa"].contains { h.hasSuffix($0) }
    }

    /// Where Synology Drive keeps a file that WebDAV shows at `path` (which starts at the server's
    /// root): the Drive folder in the user's home is "/mydrive", other shared folders are team
    /// folders. Nil if Drive can't have it (the rest of the home folders).
    static func drivePath(_ path: String, user: String) -> String? {
        var parts = path.split(separator: "/").map(String.init)
        guard let share = parts.first else { return nil }
        switch share.lowercased() {
        case "home":
            parts.removeFirst()
        case "homes":
            guard parts.count >= 2, parts[1].caseInsensitiveCompare(user) == .orderedSame else { return nil }
            parts.removeFirst(2)
        default:
            return "/team-folders/" + parts.joined(separator: "/")
        }
        guard parts.count >= 2, parts[0].caseInsensitiveCompare("Drive") == .orderedSame else { return nil }
        return "/mydrive/" + parts.dropFirst().joined(separator: "/")
    }
}
