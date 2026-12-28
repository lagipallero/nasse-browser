import Foundation
import Network

/// Sits between a media player and rclone's local HTTP server for one streamed file, passing
/// bytes through unchanged. rclone can't end a stream by itself (`serve/stop` leaves open
/// connections running) or say how much a player has read. Here the app can do both.
final class StreamRelay: @unchecked Sendable {
    /// Where the file is served right now. Asked again for each connection, because rclone's
    /// server moves to a new port when the app reconnects.
    private let upstream: @Sendable () async throws -> URL
    /// Called on the main queue with the number of open player connections when it changes.
    private let onConnections: @Sendable (Int) -> Void

    private final class Link {
        let player: NWConnection
        let server: NWConnection
        init(player: NWConnection, server: NWConnection) {
            self.player = player
            self.server = server
        }
    }

    // Everything below is only touched on `queue`.
    private let queue = DispatchQueue(label: "nasse.stream-relay")
    private var listener: NWListener?
    private var links: [ObjectIdentifier: Link] = [:]
    private var stopped = false
    private var received: Int64 = 0

    init(upstream: @escaping @Sendable () async throws -> URL,
         onConnections: @escaping @Sendable (Int) -> Void) {
        self.upstream = upstream
        self.onConnections = onConnections
    }

    /// Starts listening on a free port that only this Mac can reach, and returns the port.
    /// Throws CancellationError if stop() came first.
    func start() async throws -> Int {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: params)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard !self.stopped else { return continuation.resume(throwing: CancellationError()) }
                var pending: CheckedContinuation<Int, Error>? = continuation
                listener.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        pending?.resume(returning: Int(listener.port?.rawValue ?? 0))
                        pending = nil
                    case .failed(let error):
                        listener.cancel()
                        pending?.resume(throwing: error)
                        pending = nil
                    case .cancelled:
                        pending?.resume(throwing: CancellationError())
                        pending = nil
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] player in
                    guard let self else { return player.cancel() }
                    self.accept(player)
                }
                self.listener = listener
                listener.start(queue: self.queue)
            }
        }
    }

    /// Drops the open connections. The player can connect again and continue where it was.
    func reset() {
        queue.async { self.closeLinks() }
    }

    /// Ends the stream for good: drops the connections and accepts no new ones.
    func stop() {
        queue.async {
            self.stopped = true
            self.listener?.cancel()
            self.listener = nil
            self.closeLinks()
        }
    }

    /// Bytes sent to the player since the last call.
    func takeReceived() -> Int64 {
        queue.sync {
            defer { received = 0 }
            return received
        }
    }

    // MARK: Connections

    private func accept(_ player: NWConnection) {
        Task {
            let url = try? await upstream()
            queue.async {
                guard !self.stopped, let host = url?.host(), let port = url?.port,
                      let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
                    player.cancel()
                    return
                }
                self.connect(player, to: NWConnection(host: .init(host), port: nwPort, using: .tcp))
            }
        }
    }

    private func connect(_ player: NWConnection, to server: NWConnection) {
        let link = Link(player: player, server: server)
        links[ObjectIdentifier(link)] = link
        reportConnections()
        for connection in [player, server] {
            connection.stateUpdateHandler = { [weak self] state in
                switch state {
                case .failed, .waiting: self?.close(link)     // waiting: nothing listens there (any more)
                default: break
                }
            }
            connection.start(queue: queue)
        }
        pump(from: player, to: server, link: link, counting: false)
        pump(from: server, to: player, link: link, counting: true)
    }

    /// Reads the next piece only after the previous one was handed on, so a paused player also
    /// pauses the download.
    private func pump(from source: NWConnection, to target: NWConnection, link: Link, counting: Bool) {
        source.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            let ended = isComplete || error != nil
            guard let data, !data.isEmpty else {
                if ended { self.close(link) } else { self.pump(from: source, to: target, link: link, counting: counting) }
                return
            }
            target.send(content: data, completion: .contentProcessed { [weak self] sendError in
                guard let self else { return }
                if counting && sendError == nil { self.received += Int64(data.count) }
                if ended || sendError != nil {
                    self.close(link)
                } else {
                    self.pump(from: source, to: target, link: link, counting: counting)
                }
            })
        }
    }

    private func close(_ link: Link) {
        guard links.removeValue(forKey: ObjectIdentifier(link)) != nil else { return }
        link.player.cancel()
        link.server.cancel()
        reportConnections()
    }

    private func closeLinks() {
        Array(links.values).forEach(close)
    }

    private func reportConnections() {
        let count = links.count
        DispatchQueue.main.async { [onConnections] in onConnections(count) }
    }
}
