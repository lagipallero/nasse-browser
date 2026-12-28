"""Passes a streamed file from rclone's local HTTP server to a media player.

rclone can't end a stream by itself (`serve/stop` leaves open connections running) or say how much
a player has read. With the app in between, it can do both."""
from __future__ import annotations

import socket
import threading
from urllib.parse import urlsplit


class StreamRelay:
    """One streamed file. The bytes are passed through unchanged, both ways."""

    def __init__(self, upstream, on_connections) -> None:
        self._upstream = upstream              # () -> URL. Asked for each connection: rclone's port can change.
        self._on_connections = on_connections  # fn(open player connections), called from a worker thread
        self._lock = threading.Lock()
        self._links: set[tuple[socket.socket, socket.socket]] = set()
        self._received = 0
        self._stopped = False
        self._listener = socket.create_server(("127.0.0.1", 0))    # only reachable from this computer
        self.port: int = self._listener.getsockname()[1]
        threading.Thread(target=self._accept, name="stream-relay", daemon=True).start()

    def reset(self) -> None:
        """Drops the open connections. The player can connect again and continue where it was."""
        with self._lock:
            links = list(self._links)
        for link in links:
            self._close(link)

    def stop(self) -> None:
        """Ends the stream for good: drops the connections and accepts no new ones."""
        with self._lock:
            self._stopped = True
        _hang_up(self._listener)
        self.reset()

    def take_received(self) -> int:
        """Bytes sent to the player since the last call."""
        with self._lock:
            n, self._received = self._received, 0
            return n

    # ---------------------------------------------------------------- connections

    def _accept(self) -> None:
        while True:
            try:
                player, _ = self._listener.accept()
            except OSError:        # stopped
                return
            if self._stopped:      # the connection that arrived while stopping
                _hang_up(player)
                return
            threading.Thread(target=self._connect, args=(player,), daemon=True).start()

    def _connect(self, player: socket.socket) -> None:
        try:
            url = urlsplit(self._upstream())
            server = socket.create_connection((url.hostname, url.port), timeout=10)
            server.settimeout(None)
        except Exception:  # noqa: BLE001 - whatever the reason, the player sees a closed connection
            _hang_up(player)
            return
        link = (player, server)
        with self._lock:
            stopped = self._stopped
            if not stopped:
                self._links.add(link)
                self._on_connections(len(self._links))
        if stopped:
            _hang_up(player)
            _hang_up(server)
            return
        threading.Thread(target=self._pump, args=(player, server, link, False), daemon=True).start()
        self._pump(server, player, link, True)

    def _pump(self, source: socket.socket, target: socket.socket, link, counting: bool) -> None:
        """sendall() waits for the receiver, so a paused player also pauses the download."""
        try:
            while data := source.recv(256 * 1024):
                target.sendall(data)
                if counting:
                    with self._lock:
                        self._received += len(data)
        except OSError:
            pass
        self._close(link)

    def _close(self, link) -> None:
        with self._lock:
            if link not in self._links:
                return
            self._links.discard(link)
            self._on_connections(len(self._links))
        for s in link:
            _hang_up(s)


def _hang_up(s: socket.socket) -> None:
    try:
        s.shutdown(socket.SHUT_RDWR)       # wakes threads blocked in accept() or recv(), unlike close()
    except OSError:
        pass
    s.close()
