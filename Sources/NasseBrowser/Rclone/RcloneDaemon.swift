import Foundation

struct RcError: LocalizedError {
    let message: String
    var status: Int = 0
    var errorDescription: String? { message }
    var isNotFound: Bool { status == 404 }
}

/// Thin JSON client for the rclone remote-control (rc) API.
struct RcClient: Sendable {
    let baseURL: URL
    let authHeader: String

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 600
        cfg.timeoutIntervalForResource = 24 * 3600
        cfg.httpMaximumConnectionsPerHost = 16
        return URLSession(configuration: cfg)
    }()

    /// `quiet`: don't log failures (routine checks whose failure is expected or handled).
    @discardableResult
    func call(_ method: String, _ params: [String: Any] = [:], quiet: Bool = false) async throws -> [String: Any] {
        do {
            return try await perform(method, params)
        } catch {
            if !quiet {
                let status = (error as? RcError)?.status ?? 0
                let level: AppLog.Level = (400..<500).contains(status) ? .warning : .error
                AppLog.log(level, .server, "\(method)\(Self.describe(params)): \(error.localizedDescription)")
            }
            throw error
        }
    }

    /// A short summary of the path(s) a call was about, for log messages.
    private static func describe(_ params: [String: Any]) -> String {
        let keys = ["remote", "srcRemote", "dstRemote", "srcFs", "dstFs", "fs"]
        let parts = keys.compactMap { k -> String? in
            guard let v = params[k] as? String, !v.isEmpty else { return nil }
            return "\(k)=\(v)"
        }
        return parts.isEmpty ? "" : " [" + parts.prefix(3).joined(separator: ", ") + "]"
    }

    private func perform(_ method: String, _ params: [String: Any]) async throws -> [String: Any] {
        var req = URLRequest(url: baseURL.appendingPathComponent(method))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(authHeader, forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: params)

        let (data, response) = try await Self.session.data(for: req)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard status == 200 else {
            let msg = (json["error"] as? String) ?? HTTPURLResponse.localizedString(forStatusCode: status)
            throw RcError(message: Self.tidy(msg), status: status)
        }
        return json
    }

    /// Makes rclone's error chains a bit friendlier to read.
    static func tidy(_ message: String) -> String {
        var m = message
        for prefix in ["error in ListJSON: ", "failed to create file system for \"nas:\": "] {
            if m.hasPrefix(prefix) { m.removeFirst(prefix.count) }
        }
        return m
    }
}

/// Owns the `rclone rcd` child process that does all the actual work.
@MainActor
final class RcloneDaemon {
    private(set) var client: RcClient?
    private(set) var binaryPath: String?
    private(set) var insecure = false
    private var process: Process?
    private var stopping = false
    private var log = ""
    private var partialLine = ""

    /// Called when rclone exits without us asking it to.
    var onUnexpectedExit: ((String) -> Void)?

    private static let pidKey = "rclonePID"

    var isRunning: Bool { process?.isRunning == true && client != nil }

    static func findBinary() -> String? {
        var candidates: [String] = []
        if let bundled = Bundle.main.url(forAuxiliaryExecutable: "rclone") {
            candidates.append(bundled.path)
        }
        candidates += ["/opt/homebrew/bin/rclone", "/usr/local/bin/rclone", "/usr/bin/rclone",
                       NSHomeDirectory() + "/bin/rclone", NSHomeDirectory() + "/.local/bin/rclone"]
        let pathDirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
        candidates += pathDirs.map { "\($0)/rclone" }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func start(insecure: Bool) async throws {
        stop()
        killLeftoverFromPreviousRun()

        guard let bin = Self.findBinary() else {
            throw RcError(message: "rclone was not found. Install it with “brew install rclone” or put it in /usr/local/bin.")
        }
        binaryPath = bin
        self.insecure = insecure

        let port = try Self.freePort()
        let user = "nasse"
        let pass = UUID().uuidString + UUID().uuidString

        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = [
            "rcd",
            "--rc-addr", "127.0.0.1:\(port)",
            "--config", "",                       // in-memory config: never touches the user's rclone.conf
            "--rc-job-expire-duration", "30m",
            "--contimeout", "15s",                // notice a lost connection quickly …
            "--timeout", "90s",                   // … including a stalled one mid-transfer
            "--log-level", "INFO",                // shown in the Log window
            "--stats", "0",                       // no periodic stats lines in the log
        ] + (insecure ? ["--no-check-certificate"] : [])
        var env = ProcessInfo.processInfo.environment
        env["RCLONE_RC_USER"] = user              // credentials via env so they don't show up in `ps`
        env["RCLONE_RC_PASS"] = pass
        p.environment = env

        let errPipe = Pipe()
        p.standardError = errPipe
        p.standardOutput = errPipe
        log = ""
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = String(data: h.availableData, encoding: .utf8) ?? ""
            guard !chunk.isEmpty else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.log = String((self.log + chunk).suffix(4000))
                    self.forwardToAppLog(chunk)
                }
            }
        }
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.process === proc else { return }
                    let wasStopping = self.stopping
                    self.process = nil
                    self.client = nil
                    UserDefaults.standard.removeObject(forKey: Self.pidKey)
                    if !wasStopping {
                        self.onUnexpectedExit?("rclone stopped unexpectedly (exit code \(proc.terminationStatus)).\n\(self.lastLogLine)")
                    }
                }
            }
        }

        stopping = false
        try p.run()
        process = p
        UserDefaults.standard.set(Int(p.processIdentifier), forKey: Self.pidKey)

        let token = Data("\(user):\(pass)".utf8).base64EncodedString()
        let c = RcClient(baseURL: URL(string: "http://127.0.0.1:\(port)/")!, authHeader: "Basic \(token)")

        // Wait until the rc server answers.
        for _ in 0..<100 {
            if !p.isRunning { break }
            if (try? await c.call("rc/noop", quiet: true)) != nil {
                client = c
                return
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        stop()
        throw RcError(message: "Could not start rclone. \(lastLogLine)")
    }

    func stop() {
        guard let p = process else { return }
        stopping = true
        if p.isRunning { p.terminate() }
        process = nil
        client = nil
        UserDefaults.standard.removeObject(forKey: Self.pidKey)
    }

    /// rclone writes lines like "2026/12/22 15:04:05 ERROR : path: message".
    private func forwardToAppLog(_ chunk: String) {
        var text = partialLine + chunk
        guard let lastNewline = text.lastIndex(of: "\n") else {
            partialLine = text
            return
        }
        partialLine = String(text[text.index(after: lastNewline)...])
        text = String(text[..<lastNewline])
        for raw in text.split(separator: "\n") {
            var line = String(raw)
            // Use rclone's own timestamp: lines can reach us late if the app was busy.
            var date = Date()
            if let r = line.range(of: #"^\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2} "#, options: .regularExpression) {
                date = Self.rcloneTime.date(from: String(line[r]).trimmingCharacters(in: .whitespaces)) ?? date
                line.removeSubrange(r)
            }
            // rclone's levels: ERROR/CRITICAL are errors, WARNING a warning. NOTICE means
            // "normal but notable" (e.g. "Serving remote control on …"), so it's info here.
            // Also not an error: a file that isn't in the copy, before merging. (What's missing after
            // copying, the app logs itself.)
            let level: AppLog.Level
            if line.range(of: #": (file not in .+|sizes differ)$"#, options: .regularExpression) != nil { level = .info }
            else if line.hasPrefix("ERROR") || line.hasPrefix("CRITICAL") { level = .error }
            else if line.hasPrefix("WARNING") { level = .warning }
            else { level = .info }
            if let colon = line.range(of: ": "), line[..<colon.lowerBound].allSatisfy({ $0.isUppercase || $0 == " " }) {
                line = String(line[colon.upperBound...])       // drop the "LEVEL  :" prefix
            }
            // rclone repeats every failed rc request ("rc: \"method\": error: …"). The app already
            // logs those with more context, and leaves out routine checks that are expected to fail.
            if line.range(of: #"^rc: "[^"]+": error: "#, options: .regularExpression) != nil { continue }
            AppLog.shared.add(level, .rclone, line, date: date)
        }
    }

    private static let rcloneTime: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy/MM/dd HH:mm:ss"
        return f
    }()

    var lastLogLine: String {
        log.split(separator: "\n").last.map(String.init) ?? ""
    }

    /// If the app crashed last time, the rclone child may still be running: stop it.
    private func killLeftoverFromPreviousRun() {
        let pid = pid_t(UserDefaults.standard.integer(forKey: Self.pidKey))
        guard pid > 0 else { return }
        UserDefaults.standard.removeObject(forKey: Self.pidKey)
        var buf = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &buf, UInt32(buf.count)) > 0,
           String(cString: buf).hasSuffix("/rclone") {
            kill(pid, SIGTERM)
        }
    }

    private static func freePort() throws -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw RcError(message: "Could not open a local socket.") }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) { ptr -> Bool in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, len) == 0 && getsockname(fd, sa, &len) == 0
            }
        }
        guard ok else { throw RcError(message: "Could not find a free local port.") }
        return Int(UInt16(bigEndian: addr.sin_port))
    }
}
