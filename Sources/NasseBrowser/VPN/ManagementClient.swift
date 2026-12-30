import Darwin
import Foundation

/// A line-based client for openvpn's unix-domain management socket.
final class ManagementClient: @unchecked Sendable {
    private let fd: Int32
    private var closed = false
    private let lock = NSLock()
    var onLine: (@MainActor (String) -> Void)?
    var onClose: (@MainActor () -> Void)?

    /// nil if nothing is listening at `path`.
    init?(path: String) {
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return nil }
        // openvpn can exit at any moment (e.g. after a refused login). Without this, sending to it
        // then would end the whole app (SIGPIPE), without even a crash report.
        var on: Int32 = 1
        setsockopt(s, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else { Darwin.close(s); return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            for (i, b) in bytes.enumerated() { buf[i] = b }
            buf[bytes.count] = 0
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard ok else { Darwin.close(s); return nil }
        fd = s
    }

    func start() {
        let t = Thread { [self] in
            var pending = Data()
            var buf = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = read(fd, &buf, buf.count)
                if n <= 0 { break }
                pending.append(contentsOf: buf[0..<n])
                while let nl = pending.firstIndex(of: 0x0A) {
                    let line = String(decoding: pending[pending.startIndex..<nl], as: UTF8.self)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
                    pending.removeSubrange(pending.startIndex...nl)
                    let handler = onLine
                    DispatchQueue.main.async { MainActor.assumeIsolated { handler?(line) } }
                }
            }
            let handler = onClose
            DispatchQueue.main.async { MainActor.assumeIsolated { handler?() } }
        }
        t.name = "nasse-vpn-management"
        t.start()
    }

    func send(_ command: String) {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        let data = Array((command + "\n").utf8)
        _ = data.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }
    }

    func close() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }
}
