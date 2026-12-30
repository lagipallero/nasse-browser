import Foundation

/// Reads and checks OpenVPN client configs (.ovpn).
///
/// openvpn runs as root, and a config can tell it to run scripts, load plugins or write files.
/// So the app *prepares* a config (embeds referenced certificate/key files, drops scripts and
/// logging), and the privileged helper *validates* it again before starting openvpn. Both use
/// the rules here.
public enum OpenVPNConfig {
    public struct ConfigError: LocalizedError {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    public struct Prepared {
        /// The config with every file embedded, safe to hand to the helper.
        public let text: String
        /// `auth-user-pass` is present: the server wants a username and password.
        public let needsCredentials: Bool
        /// The private key is encrypted: openvpn will ask for its password.
        public let needsKeyPassword: Bool
        /// Directives that were removed (scripts, logging…), for the log.
        public let removed: [String]
        /// "host port proto" of each `remote`, for display.
        public let remotes: [String]
        /// Whether the config says how to recognise the VPN server.
        public let serverCheck: ServerCheck
    }

    /// Run code or write/read files as root: never allowed.
    public static let forbidden: Set<String> = [
        "plugin", "up", "down", "route-up", "route-pre-down", "ipchange", "client-connect",
        "client-disconnect", "learn-address", "auth-user-pass-verify", "tls-verify", "tls-export-cert",
        "script-security", "dns-updown", "iproute", "log", "log-append", "status", "writepid", "cd",
        "chroot", "daemon", "config", "tmp-dir", "replay-persist", "ifconfig-pool-persist",
        "client-config-dir", "pkcs11-providers", "engine", "providers", "capath",
        "auth-gen-token-secret", "setcon", "inetd", "management",
    ]

    /// Removed by the app when preparing a config, instead of rejecting it: common in client
    /// configs (DNS scripts, logging), and the helper manages these itself.
    public static let strippedByApp: Set<String> = [
        "script-security", "up", "down", "route-up", "route-pre-down", "ipchange", "dns-updown",
        "log", "log-append", "status", "writepid", "daemon", "cd", "chroot", "plugin",
    ]

    /// Options that take a file: the file must be embedded as an inline <block>.
    public static let fileOptions: Set<String> = [
        "ca", "cert", "key", "pkcs12", "tls-auth", "tls-crypt", "tls-crypt-v2", "dh", "extra-certs",
        "crl-verify", "secret", "http-proxy-user-pass", "peer-fingerprint",
    ]

    /// Inline blocks openvpn accepts that carry data (plus <connection>, which holds directives).
    public static let inlineBlocks: Set<String> = fileOptions.union(["auth-user-pass", "connection"])

    // MARK: Parsing

    struct Line {
        let raw: String
        let directive: String     // lowercased, without leading "--"
        let args: [String]
    }

    /// Splits a directive line into words, honouring "double" and 'single' quotes and backslash escapes.
    static func tokenize(_ s: String) -> [String] {
        var out: [String] = [], cur = "", quote: Character?, escaping = false, inWord = false
        for ch in s {
            if escaping { cur.append(ch); escaping = false; inWord = true; continue }
            if ch == "\\" && quote != "'" { escaping = true; continue }
            if let q = quote {
                if ch == q { quote = nil } else { cur.append(ch) }
                continue
            }
            if ch == "\"" || ch == "'" { quote = ch; inWord = true; continue }
            if ch == " " || ch == "\t" {
                if inWord { out.append(cur); cur = ""; inWord = false }
                continue
            }
            cur.append(ch); inWord = true
        }
        if inWord { out.append(cur) }
        return out
    }

    static func parse(_ raw: String) -> Line? {
        let t = raw.trimmingCharacters(in: .whitespaces)
        if t.isEmpty || t.hasPrefix("#") || t.hasPrefix(";") { return nil }
        let words = tokenize(t)
        guard var first = words.first else { return nil }
        if first.hasPrefix("--") { first.removeFirst(2) }
        return Line(raw: raw, directive: first.lowercased(), args: Array(words.dropFirst()))
    }

    static func blockTag(_ raw: String) -> (name: String, closing: Bool)? {
        let t = raw.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("<"), t.hasSuffix(">"), t.count > 2 else { return nil }
        var inner = String(t.dropFirst().dropLast())
        let closing = inner.hasPrefix("/")
        if closing { inner.removeFirst() }
        guard !inner.isEmpty, inner.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }) else { return nil }
        return (inner.lowercased(), closing)
    }

    // MARK: Validation (helper side; also used by the app)

    public struct Info {
        public let needsCredentials: Bool
        public let remotes: [String]
    }

    /// Throws if the config could make openvpn (running as root) run code or touch files.
    @discardableResult
    public static func validate(_ text: String) throws -> Info {
        guard text.utf8.count < 1_000_000 else { throw ConfigError("The VPN config is too large.") }
        guard !text.contains("\0") else { throw ConfigError("The VPN config contains invalid characters.") }
        var needsCredentials = false
        var remotes: [String] = []
        var dataBlock: String?            // inside <ca>…</ca> etc.
        var lineNo = 0
        for raw in text.components(separatedBy: .newlines) {
            lineNo += 1
            if let tag = blockTag(raw) {
                if let open = dataBlock {
                    if tag.closing && tag.name == open { dataBlock = nil }
                    continue
                }
                guard inlineBlocks.contains(tag.name) else {
                    throw ConfigError("Line \(lineNo): the <\(tag.name)> block isn't supported.")
                }
                if tag.name == "connection" { continue }   // holds ordinary directives
                if !tag.closing {
                    dataBlock = tag.name
                    if tag.name == "auth-user-pass" { needsCredentials = true }
                }
                continue
            }
            if dataBlock != nil { continue }
            guard let line = parse(raw) else { continue }
            let d = line.directive
            if forbidden.contains(d) || d.hasPrefix("management") {
                throw ConfigError("Line \(lineNo): “\(d)” isn't allowed (it would run programs or write files with administrator rights).")
            }
            if fileOptions.contains(d), let first = line.args.first, first != "[inline]" {
                throw ConfigError("Line \(lineNo): “\(d)” must be embedded in the config, not read from “\(first)”.")
            }
            switch d {
            case "auth-user-pass":
                guard line.args.isEmpty || line.args == ["[inline]"] else {
                    throw ConfigError("Line \(lineNo): “auth-user-pass” can't read a file; the app supplies the login.")
                }
                needsCredentials = true
            case "askpass":
                guard line.args.isEmpty else { throw ConfigError("Line \(lineNo): “askpass” can't read a file.") }
            case "dev-node":
                if line.args.contains(where: { $0.contains("/") }) { throw ConfigError("Line \(lineNo): “dev-node” can't be a path.") }
            case "http-proxy":
                if line.args.count >= 3, !["auto", "auto-nct"].contains(line.args[2].lowercased()) {
                    throw ConfigError("Line \(lineNo): “http-proxy” can't read a password file.")
                }
            case "remote":
                remotes.append(line.args.prefix(3).joined(separator: " "))
            default:
                break
            }
        }
        if let open = dataBlock { throw ConfigError("The <\(open)> block is never closed.") }
        return Info(needsCredentials: needsCredentials, remotes: remotes)
    }

    // MARK: Outdated options

    /// Options openvpn 2.5+ removed (it refuses to start on them) that old exported client configs
    /// still contain, e.g. Synology VPN Server's "client-cert-not-required". All are harmless or
    /// server-side in a client config.
    public static let obsolete: Set<String> = [
        "client-cert-not-required", "ncp-disable", "key-method", "max-routes", "no-iv", "no-replay",
    ]

    /// Drops/updates outdated options. Returns the new text and a description of each change.
    public static func modernize(_ text: String) -> (text: String, changes: [String]) {
        var out: [String] = []
        var changes: [String] = []
        var dataBlock: String?
        for raw in text.components(separatedBy: .newlines) {
            if let tag = blockTag(raw) {
                if let open = dataBlock {
                    if tag.closing && tag.name == open { dataBlock = nil }
                } else if !tag.closing && tag.name != "connection" {
                    dataBlock = tag.name
                }
                out.append(raw)
                continue
            }
            guard dataBlock == nil, let line = parse(raw) else { out.append(raw); continue }
            if obsolete.contains(line.directive) {
                changes.append("\(raw.trimmingCharacters(in: .whitespaces)) (no longer supported by openvpn)")
            } else if line.directive == "ns-cert-type", line.args.first?.lowercased() == "server" {
                out.append("remote-cert-tls server")
                changes.append("ns-cert-type server → remote-cert-tls server")
            } else {
                out.append(raw)
            }
        }
        return (out.joined(separator: "\n"), changes)
    }

    // MARK: Preparing (app side)

    /// Embeds the files a config refers to (read from `baseDirectory`, as the user), removes
    /// scripts/logging directives, and turns `auth-user-pass <file>` into a prompt the app answers.
    public static func prepare(_ text: String, baseDirectory: URL) throws -> Prepared {
        var out: [String] = []
        var removed: [String] = []
        var needsKeyPassword = false
        var dataBlock: String?
        var lineNo = 0

        func readFile(_ path: String, option: String) throws -> Data {
            let url = path.hasPrefix("/") ? URL(fileURLWithPath: path)
                : baseDirectory.appendingPathComponent(path)
            guard let data = try? Data(contentsOf: url) else {
                throw ConfigError("Line \(lineNo): can't read “\(path)” (\(option)). Keep it next to the .ovpn file.")
            }
            return data
        }

        for raw in text.components(separatedBy: .newlines) {
            lineNo += 1
            if let tag = blockTag(raw) {
                if let open = dataBlock {
                    if tag.closing && tag.name == open { dataBlock = nil }
                } else if !tag.closing && tag.name != "connection" {
                    dataBlock = tag.name
                }
                out.append(raw)
                continue
            }
            if let open = dataBlock {
                if open == "key", raw.contains("ENCRYPTED") { needsKeyPassword = true }
                out.append(raw)
                continue
            }
            guard let line = parse(raw) else { out.append(raw); continue }
            let d = line.directive

            if strippedByApp.contains(d) || d.hasPrefix("management") {
                removed.append(line.raw.trimmingCharacters(in: .whitespaces))
                continue
            }
            if d == "auth-user-pass", !line.args.isEmpty, line.args != ["[inline]"] {
                out.append("auth-user-pass")      // the app answers openvpn's login request
                continue
            }
            if d == "askpass", !line.args.isEmpty {
                out.append("askpass")
                continue
            }
            if fileOptions.contains(d), let path = line.args.first, path != "[inline]" {
                if d == "crl-verify", line.args.count > 1 {
                    throw ConfigError("Line \(lineNo): “crl-verify … dir” (a folder of lists) isn't supported.")
                }
                let data = try readFile(path, option: d)
                let body: String
                if d == "pkcs12" {
                    body = data.base64EncodedString(options: [.lineLength64Characters, .endLineWithLineFeed])
                } else {
                    guard let s = String(data: data, encoding: .utf8) else {
                        throw ConfigError("Line \(lineNo): “\(path)” isn't a text file.")
                    }
                    body = s.trimmingCharacters(in: .newlines)
                    if d == "key", s.contains("ENCRYPTED") { needsKeyPassword = true }
                }
                out.append("<\(d)>")
                out.append(body)
                out.append("</\(d)>")
                // tls-auth/secret take a key direction after the file name.
                if (d == "tls-auth" || d == "secret"), line.args.count > 1 {
                    out.append("key-direction \(line.args[1])")
                }
                continue
            }
            out.append(raw)
        }
        let modern = modernize(out.joined(separator: "\n") + "\n")
        removed += modern.changes
        let text = modern.text
        let info = try validate(text)
        return Prepared(text: text, needsCredentials: info.needsCredentials, needsKeyPassword: needsKeyPassword,
                        removed: removed, remotes: info.remotes, serverCheck: serverCheck(text))
    }

    // MARK: Sharing a config

    /// The config without a login written into it: <auth-user-pass> becomes a prompt that the app
    /// answers, and a proxy's login is left out.
    public static func withoutLogin(_ text: String) -> String {
        var out: [String] = []
        var dataBlock: String?
        for raw in text.components(separatedBy: .newlines) {
            let isLogin = dataBlock == "auth-user-pass" || dataBlock == "http-proxy-user-pass"
            if let tag = blockTag(raw) {
                if let open = dataBlock {
                    if tag.closing && tag.name == open { dataBlock = nil }
                } else if !tag.closing && tag.name != "connection" {
                    dataBlock = tag.name
                    if tag.name == "auth-user-pass" { out.append("auth-user-pass") }
                }
                if !isLogin && dataBlock != "auth-user-pass" && dataBlock != "http-proxy-user-pass" { out.append(raw) }
                continue
            }
            if !isLogin { out.append(raw) }
        }
        return out.joined(separator: "\n")
    }

    /// False if the config names a certificate or key file instead of containing it.
    public static func isSelfContained(_ text: String) -> Bool {
        var dataBlock: String?
        for raw in text.components(separatedBy: .newlines) {
            if let tag = blockTag(raw) {
                if let open = dataBlock {
                    if tag.closing && tag.name == open { dataBlock = nil }
                } else if !tag.closing && tag.name != "connection" {
                    dataBlock = tag.name
                }
                continue
            }
            guard dataBlock == nil, let line = parse(raw) else { continue }
            if fileOptions.contains(line.directive), let first = line.args.first, first != "[inline]" { return false }
        }
        return true
    }

    // MARK: Server check

    public enum ServerCheck: Equatable {
        /// The config has a check, or doesn't use TLS as a client.
        case notMissing
        /// Any certificate from the config's CA is accepted. `suggestedName`: the server name to
        /// check for, or nil if the config doesn't give a single host name (an IP, several servers).
        case missing(suggestedName: String?)
    }

    /// The same options that openvpn accepts as a check ("No server certificate verification method…").
    static let serverChecks: Set<String> = [
        "verify-x509-name", "remote-cert-tls", "remote-cert-eku", "ns-cert-type", "peer-fingerprint",
    ]

    /// Expects a config that `prepare` has already cleaned up.
    static func serverCheck(_ text: String) -> ServerCheck {
        var isTLSClient = false
        var hosts: Set<String> = []
        var dataBlock: String?
        for raw in text.components(separatedBy: .newlines) {
            if let tag = blockTag(raw) {
                if let open = dataBlock {
                    if tag.closing && tag.name == open { dataBlock = nil }
                } else if !tag.closing && tag.name != "connection" {
                    if serverChecks.contains(tag.name) { return .notMissing }
                    dataBlock = tag.name
                }
                continue
            }
            guard dataBlock == nil, let line = parse(raw) else { continue }
            if serverChecks.contains(line.directive) { return .notMissing }
            if line.directive == "client" || line.directive == "tls-client" { isTLSClient = true }
            if line.directive == "remote", let host = line.args.first { hosts.insert(host.lowercased()) }
        }
        guard isTLSClient else { return .notMissing }
        guard hosts.count == 1, let host = hosts.first, isHostName(host) else { return .missing(suggestedName: nil) }
        return .missing(suggestedName: host)
    }

    /// A DNS name such as vpn.example.com, not an IP address.
    static func isHostName(_ s: String) -> Bool {
        s.range(of: #"^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$"#, options: .regularExpression) != nil
            && s.range(of: #"^[0-9.]+$"#, options: .regularExpression) == nil
    }

    /// Makes openvpn refuse a server whose certificate isn't for `name`.
    public static func addingServerCheck(_ text: String, name: String) -> String {
        text + (text.hasSuffix("\n") ? "" : "\n") + "verify-x509-name \(name) name\n"
    }
}
