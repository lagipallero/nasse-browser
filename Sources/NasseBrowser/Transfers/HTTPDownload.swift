import Foundation

/// Downloads one file from rclone's local HTTP server into `<name>.nassepart`, then renames it.
/// If the download is interrupted the partial file stays, and the next `start()` continues
/// where it stopped with an HTTP Range request.
final class HTTPDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let source: URL
    let destination: URL
    let partURL: URL

    /// Called on the main thread with (bytes on disk, total bytes or -1).
    var onProgress: ((Int64, Int64) -> Void)?
    /// Called once on the main thread when the download ends (nil = success).
    var onFinish: ((Error?) -> Void)?

    // Everything below is only touched on the session's serial delegate queue.
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var handle: FileHandle?
    private var received: Int64 = 0
    private var expected: Int64 = -1
    private var lastModified: Date?
    private var failure: Error?
    private var alreadyComplete = false
    private var lastReport = Date.distantPast

    static func partURL(for destination: URL) -> URL {
        destination.deletingLastPathComponent().appendingPathComponent(destination.lastPathComponent + ".nassepart")
    }

    init(source: URL, destination: URL) {
        self.source = source
        self.destination = destination
        self.partURL = Self.partURL(for: destination)
    }

    func start() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: partURL.path) {
            fm.createFile(atPath: partURL.path, contents: nil)
        }
        received = (try? fm.attributesOfItem(atPath: partURL.path)[.size] as? NSNumber)?.int64Value ?? 0

        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 90          // no data for 90 s → treat as a lost connection
        cfg.timeoutIntervalForResource = 7 * 24 * 3600
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: cfg, delegate: self, delegateQueue: queue)
        self.session = session

        var req = URLRequest(url: source)
        if received > 0 {
            req.setValue("bytes=\(received)-", forHTTPHeaderField: "Range")
            // Only continue if the file on the server is the one the partial came from;
            // otherwise the server sends the whole file again (status 200) and we start over.
            if let lm = Self.storedLastModified(partURL) { req.setValue(lm, forHTTPHeaderField: "If-Range") }
        }
        let task = session.dataTask(with: req)
        self.task = task
        task.resume()
    }

    func cancel() {
        task?.cancel()
    }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            failure = RcError(message: "Unexpected response from rclone.")
            completionHandler(.cancel)
            return
        }
        let contentRangeTotal: Int64? = (http.value(forHTTPHeaderField: "Content-Range"))
            .flatMap { $0.split(separator: "/").last }
            .flatMap { Int64($0) }

        switch http.statusCode {
        case 206:
            expected = contentRangeTotal ?? (http.expectedContentLength >= 0 ? received + http.expectedContentLength : -1)
        case 200:
            // Server ignored the Range header: start over.
            received = 0
            expected = http.expectedContentLength
            try? FileManager.default.removeItem(at: partURL)
            FileManager.default.createFile(atPath: partURL.path, contents: nil)
        case 416 where contentRangeTotal == received:
            // Nothing left to fetch: the partial file is already the whole file.
            expected = received
            alreadyComplete = true
            completionHandler(.cancel)
            return
        case 404:
            failure = RcError(message: "The file was not found on the server.", status: 404)
            completionHandler(.cancel)
            return
        default:
            failure = RcError(message: "Server responded \(http.statusCode) \(HTTPURLResponse.localizedString(forStatusCode: http.statusCode)).",
                              status: http.statusCode)
            completionHandler(.cancel)
            return
        }

        if let lm = http.value(forHTTPHeaderField: "Last-Modified") {
            lastModified = Self.httpDate.date(from: lm)
            Self.storeLastModified(lm, on: partURL)
        }
        do {
            let h = try FileHandle(forWritingTo: partURL)
            try h.seekToEnd()
            handle = h
        } catch {
            failure = error
            completionHandler(.cancel)
            return
        }
        report(force: true)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        do {
            try handle?.write(contentsOf: data)
            received += Int64(data.count)
            report(force: false)
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? handle?.close()
        handle = nil
        session.finishTasksAndInvalidate()
        self.session = nil

        var result: Error? = alreadyComplete ? nil : (failure ?? error)
        if result == nil, expected >= 0, received < expected {
            result = URLError(.networkConnectionLost)
        }
        if result == nil {
            do {
                let fm = FileManager.default
                if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
                try fm.moveItem(at: partURL, to: destination)
                if let lastModified {
                    try? fm.setAttributes([.modificationDate: lastModified], ofItemAtPath: destination.path)
                }
            } catch {
                result = error
            }
        }
        if result != nil, received == 0 {
            try? FileManager.default.removeItem(at: partURL)   // nothing worth keeping for a resume
        }
        report(force: true)
        let finish = onFinish
        DispatchQueue.main.async { finish?(result) }
    }

    private func report(force: Bool) {
        let now = Date()
        guard force || now.timeIntervalSince(lastReport) >= 0.25 else { return }
        lastReport = now
        let r = received, e = expected, progress = onProgress
        DispatchQueue.main.async { progress?(r, e) }
    }

    // The server's Last-Modified is kept in an extended attribute on the partial file, so a resume
    // (even after the app was restarted) can check the file hasn't changed in between.
    private static let lastModifiedAttr = "local.nasse-browser.last-modified"

    private static func storeLastModified(_ value: String, on url: URL) {
        let data = Array(value.utf8)
        _ = setxattr(url.path, lastModifiedAttr, data, data.count, 0, 0)
    }

    private static func storedLastModified(_ url: URL) -> String? {
        let size = getxattr(url.path, lastModifiedAttr, nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard getxattr(url.path, lastModifiedAttr, &buf, size, 0, 0) == size else { return nil }
        return String(decoding: buf, as: UTF8.self)
    }

    private static let httpDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "GMT")
        f.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return f
    }()
}
