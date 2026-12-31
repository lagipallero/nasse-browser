"""Connecting to the server through rclone: deadlines, automatic retries, live status, streaming."""
from __future__ import annotations

import threading
import time
import uuid

from PySide6.QtCore import QObject, QTimer, Signal

from . import applog
from .dsm import Storage
from .rclone import RcClient, RcError, RcloneDaemon
from .settings import PasswordStore, ServerSettings, Settings
from .vpn import VPNManager
from .util import REMOTE, fmt_bytes, on_main, rfs, run_async, run_thread, url_encode_path

NOT_CONFIGURED, CONNECTING, CONNECTED, FAILED = "not_configured", "connecting", "connected", "failed"
# Disconnected on request: the only state the app doesn't reconnect from by itself.
DISCONNECTED = "disconnected"

CONNECT_TIMEOUT = 10   # first answer from the server
PROBE_TIMEOUT = 6      # live status checks
BUSY_PROBE_TIMEOUT = 15  # the same while transfers are moving data (a full link slows the check)
PROBE_INTERVAL = 5
RETRY_INTERVAL = 10


def is_network_problem(msg: str) -> bool:
    """Network trouble is worth retrying; a wrong password or address is not."""
    m = msg.lower()
    if "401" in m or "403" in m or "certificate" in m:
        return False
    return any(s in m for s in ("didn't answer", "didn’t answer", "no answer", "timeout", "timed out",
                                "dial tcp", "no route", "network is unreachable", "connection refused",
                                "connection reset", "host is down", "no such host", "eof",
                                "didn't connect within", "the vpn stopped"))


def describe(msg: str) -> str:
    m = msg.lower()
    if "401" in m or "unauthorized" in m:
        return "The server rejected the username or password (401 Unauthorized)."
    if "certificate" in m or "x509" in m:
        return (f"TLS certificate problem: {msg}\nIf your server uses a self-signed certificate, "
                "enable “Allow self-signed certificates” in Settings.")
    if "connection refused" in m:
        return f"Connection refused. Check the address, port, and that WebDAV is enabled on the server.\n{msg}"
    return msg


class Connection(QObject):
    state_changed = Signal(str)       # new state
    health_changed = Signal()         # reachable / latency updated
    connected = Signal()              # after each successful (re)connect
    server_unreachable = Signal()     # a live check got no answer
    step_changed = Signal(str)        # "Connecting the VPN…", "Connecting to Home server…" (for the splash)

    def __init__(self, settings: Settings) -> None:
        super().__init__()
        self.settings = settings
        self.passwords = PasswordStore()
        self.daemon = RcloneDaemon()
        self.daemon.on_unexpected_exit = self._daemon_died
        self.vpn = VPNManager(settings, self.passwords)
        self.step = ""
        self.server: ServerSettings = settings.server()
        self.state = NOT_CONFIGURED
        self.error = ""
        self.retrying = False
        self._refused = 0      # failed attempts in a row that weren't network trouble
        self.reachable = True
        self.latency_ms: int | None = None
        # The last check got no answer in time, but transfers are still moving data:
        # the server is reachable, just busy.
        self.busy = False
        # Set by the transfer manager: True while a transfer moved data in the last seconds.
        self.data_flowing = lambda: False
        # Also set by the transfer manager: how many transfers are active, and stopping them all.
        self.active_transfers = lambda: 0
        self.cancel_transfers = lambda: None
        self.last_check: float | None = None
        self._attempt = 0
        self._probing = False
        # Used and total space on the server (.used, .total); None if it doesn't tell.
        self.storage = None
        self._last_storage_check = float("-inf")
        self.dsm_storage = lambda: None     # set by the Synology part: asks DSM (blocks)

        self._stream_lock = threading.Lock()
        self._stream_base: str | None = None
        # The secret part of stream URLs. It stays the same while the app runs, so a player's URL
        # keeps working after a reconnect restarts the server.
        self._stream_secret = uuid.uuid4().hex
        self.streaming_supported = True

        self._health = QTimer(self)
        self._health.setInterval(PROBE_INTERVAL * 1000)
        self._health.timeout.connect(self._check_health)
        self._retry = QTimer(self)
        self._retry.setSingleShot(True)
        self._retry.setInterval(RETRY_INTERVAL * 1000)
        self._retry.timeout.connect(lambda: self.connect_server(background=True))

    @property
    def client(self) -> RcClient | None:
        return self.daemon.client

    @property
    def is_connected(self) -> bool:
        return self.state == CONNECTED

    @property
    def can_reconnect(self) -> bool:
        return self.server.is_complete and self.state != CONNECTING

    def refresh_storage(self) -> None:
        """Asks the server how much space is used: after connecting, and when the connection status is
        opened. One small request, as the server keeps count; adding up all files would take listing them all."""
        client, attempt = self.client, self._attempt
        now = time.monotonic()
        if client is None or not self.is_connected or (self.storage and now - self._last_storage_check < 30):
            return
        self._last_storage_check = now

        def work():
            # WebDAV's own way (RFC 4331). Not every server has it.
            try:
                r = client.call("operations/about", {"fs": rfs()}, quiet=True)
                used, total = r.get("used"), r.get("total")
                if used is not None and total is None and r.get("free") is not None:
                    total = used + max(0, r["free"])
                if used is not None and total and 0 <= used <= total:
                    return Storage(used, total), "WebDAV"
            except RcError:
                pass
            return self.dsm_storage(), "DSM"

        def done(result):
            new, source = result
            if new is None or attempt != self._attempt or not self.is_connected:
                return                      # (no answer right now: keep the last one)
            if self.storage is None:
                applog.log.info(f"Server space: {fmt_bytes(new.used)} of {fmt_bytes(new.total)} used (from {source})")
            self.storage = new
            self.health_changed.emit()

        run_thread(work, done, lambda e: None)

    def _set_state(self, state: str) -> None:
        self.state = state
        self.state_changed.emit(state)

    # ------------------------------------------------------------------ connect

    def save_and_connect(self, server: ServerSettings, password: str | None) -> None:
        """`password`: None leaves the saved one as it is."""
        self.server = server.normalized()
        self.settings.set_server(self.server)
        self.settings.set("login_missing", False)
        if password is not None:
            run_async(lambda: self.passwords.save(password))
        self.connect_server(password=password)

    def pause(self, vpn_too: bool) -> None:
        """Before other settings take effect: stops what uses the current ones. Then call connect_server()."""
        self._attempt += 1
        self._retry.stop()
        self._health.stop()
        self.cancel_transfers()
        if vpn_too:
            self.vpn.disconnect_vpn()
        self._set_state(CONNECTING)

    def apply_transfer_settings(self) -> None:
        client, n = self.client, int(self.settings.get("transfers"))
        if client is not None:
            run_async(lambda: client.call("options/set", {"main": {"Transfers": n}}, quiet=True))

    def connect_server(self, password: str | None = None, background: bool = False) -> None:
        """(Not named connect(): older versions of PySide6 then take it for Qt’s own.)
        `background`: an automatic retry; keeps showing the error until it works."""
        self._attempt += 1
        attempt = self._attempt
        if not background:
            self._retry.stop()
        self.server = self.settings.server()
        if not self.server.is_complete:
            self._set_state(NOT_CONFIGURED)
            return
        self._health.stop()
        if self.settings.get("login_missing"):
            # Imported settings: a server that doesn't know us may block us for trying without a login.
            self._retry.stop()
            self.error, self.retrying = "Enter your username and password in Settings → Server.", False
            self._set_state(FAILED)
            return
        if not background:
            applog.log.info(f"Connecting to {self.server.url}…")
            self.storage = None
            self._set_state(CONNECTING)
        server = self.server
        transfers = self.settings.get("transfers")
        start = time.monotonic()

        self._step(f"Connecting to {server.display_name}…")

        def check_wanted() -> None:
            if attempt != self._attempt and self.state == DISCONNECTED:
                raise RcError("Disconnected")

        def dropped() -> None:
            """Disconnected meanwhile: what this attempt has started since then is stopped too."""
            if self.state == DISCONNECTED:
                self.daemon.stop()
                self.vpn.disconnect_vpn()

        def work():
            # The VPN comes first: the server may only be reachable through it.
            port = int(server.port) if server.port.isdigit() else (443 if server.scheme == "https" else 80)
            self.vpn.ensure_connected_blocking(server.host, port,
                                               on_step=lambda s: on_main(lambda: self._step(s)))
            check_wanted()
            on_main(lambda: self._step(f"Connecting to {server.display_name}…"))
            if not self.daemon.running or self.daemon.insecure != server.allow_self_signed:
                self.daemon.start(server.allow_self_signed)
            check_wanted()
            client = self.daemon.client
            if client is None:
                raise RcError("rclone is not running.")
            client.call("options/set", {"main": {"Transfers": int(transfers)}}, quiet=True)
            t0 = time.monotonic()
            pw = password if password is not None else self.passwords.read()
            keychain_ms = int((time.monotonic() - t0) * 1000)
            params = {"url": server.url, "vendor": server.vendor}
            if server.username:
                params["user"] = server.username
            if pw:
                params["pass"] = pw
            # Streaming servers serve the old remote: stop them; they restart on demand.
            try:
                client.call("serve/stopall", quiet=True)
            except RcError:
                pass
            with self._stream_lock:
                self._stream_base = None
            try:
                client.call("config/delete", {"name": REMOTE}, quiet=True)
            except RcError:
                pass
            client.call("config/create", {"name": REMOTE, "type": "webdav", "parameters": params,
                                          "opt": {"obscure": True, "nonInteractive": True}})
            try:
                client.call("fscache/clear", quiet=True)
            except RcError:
                pass
            # Verify with a deadline: over a dropped VPN rclone's own retries can take minutes.
            t1 = time.monotonic()
            try:
                client.call("operations/list", {"fs": rfs(), "remote": ""}, timeout=CONNECT_TIMEOUT, quiet=True)
            except RcError as e:
                if e.message == "no answer in time":
                    raise RcError(f"The server didn’t answer within {CONNECT_TIMEOUT} seconds. "
                                  "Check that the server is on and reachable (VPN, network).") from e
                raise
            return int((time.monotonic() - t1) * 1000), keychain_ms

        def done(result):
            if attempt != self._attempt:
                dropped()
                return
            latency, keychain_ms = result
            if keychain_ms > 300:
                applog.log.info(f"Reading the password from the keyring took {keychain_ms} ms")
            self.latency_ms, self.reachable, self.last_check = latency, True, time.time()
            self.busy = False
            self.error, self.retrying = "", False
            self._refused = 0
            self._set_state(CONNECTED)
            total = int((time.monotonic() - start) * 1000)
            applog.log.info(("Server is back: connected to " if background else "Connected to ")
                            + f"{server.url} in {total} ms (rclone {self.daemon.version}, server answered in {latency} ms)")
            self.health_changed.emit()
            self._health.start()
            self.connected.emit()
            self.refresh_storage()

        def failed(e: Exception):
            if attempt != self._attempt:
                dropped()
                return
            msg = str(e)
            # The app always keeps trying by itself. Network trouble is retried every 10 s; anything
            # else (a wrong password, a certificate problem…) more and more slowly, up to every
            # 5 minutes, so the server doesn't block us for too many failed logins.
            network = is_network_problem(msg)
            if not network:
                self._refused += 1
            delay = RETRY_INTERVAL if network else min(300, 30 * 2 ** min(self._refused - 1, 4))
            when = f"in {delay} seconds" if delay < 60 else f"in {delay // 60} minute{'s' if delay >= 120 else ''}"
            self.retrying = True
            self.error = describe(msg)
            if not background or not network:
                applog.log.error(f"Connection to {server.url} failed: {msg} (trying again {when})")
            self._set_state(FAILED)
            self._retry.start(delay * 1000)

        run_async(work, done, failed)

    def _step(self, text: str) -> None:
        self.step = text
        self.step_changed.emit(text)

    def _daemon_died(self, message: str) -> None:
        with self._stream_lock:
            self._stream_base = None
        self._health.stop()
        self.error, self.retrying = message, True
        applog.log.error(message + " (reconnecting automatically)", "rclone")
        self._set_state(FAILED)
        self._retry.start(2000)       # the connection is handled by the app, always

    def disconnect_server(self) -> None:
        """Disconnects the server and the VPN on request, and stays disconnected (no automatic
        reconnecting) until Connect, a changed server saved in Settings, or the next launch.
        Stops running transfers."""
        self._attempt += 1                 # a connection still in progress is dropped
        self._retry.stop()
        self._health.stop()
        self.cancel_transfers()
        with self._stream_lock:
            self._stream_base = None
        self.daemon.stop()
        self.vpn.disconnect_vpn()
        self.error, self.retrying, self.busy, self.latency_ms = "", False, False, None
        self.storage = None
        self._set_state(DISCONNECTED)
        applog.log.info(f"Disconnected from {self.server.url} (and the VPN), as asked. "
                        "Not reconnecting until you connect again.")

    def shutdown(self) -> None:
        self._health.stop()
        self._retry.stop()
        self.vpn.disconnect_on_quit()
        self.daemon.stop()

    # ------------------------------------------------------------------ live status

    def probe(self, timeout: float = PROBE_TIMEOUT) -> int | None:
        """Blocking (worker thread): lists the root; response time in ms, or None if no answer."""
        client = self.client
        if client is None:
            return None
        t0 = time.monotonic()
        try:
            client.call("operations/list", {"fs": rfs(), "remote": ""}, timeout=timeout, quiet=True)
        except RcError:
            return None
        return int((time.monotonic() - t0) * 1000)

    def _check_health(self) -> None:
        if self._probing or not self.is_connected:
            return
        self._probing = True

        def done(ms):
            self._probing = False
            if not self.is_connected:
                return
            if ms is None and self.data_flowing():
                # No answer in time, but data is still flowing: busy, not offline.
                if not self.busy:
                    applog.log.info(f"Status check got no answer within {BUSY_PROBE_TIMEOUT} s, but transfers "
                                    "are still moving data: the server is busy, not offline")
                if not self.reachable:
                    applog.log.info("Server is reachable again (transfers are moving data)")
                self.busy, self.reachable, self.latency_ms, self.last_check = True, True, None, time.time()
                self.health_changed.emit()
                return
            self.busy = False
            ok = ms is not None
            if ok != self.reachable:
                if ok:
                    applog.log.info(f"Server is reachable again ({ms} ms)")
                else:
                    applog.log.warn(f"Server is not responding: no answer within {PROBE_TIMEOUT} s ({self.server.url})")
            self.reachable, self.latency_ms, self.last_check = ok, ms, time.time()
            self.health_changed.emit()
            if not ok:
                self.server_unreachable.emit()

        timeout = BUSY_PROBE_TIMEOUT if self.data_flowing() else PROBE_TIMEOUT

        # "Always" VPN: bring it back if it went down, even while the server still answers.
        vpn = self.vpn
        if vpn.enabled and self.settings.get("vpn_mode") != "when_needed" and not vpn.is_up:
            server = self.server
            port = int(server.port) if server.port.isdigit() else (443 if server.scheme == "https" else 80)
            run_async(lambda: vpn.auto_connect_blocking(server.host, port, "The VPN is down: reconnecting it"))

        def probe_and_maybe_vpn():
            ms = self.probe(timeout)
            if ms is None and not self.data_flowing():
                # Maybe the server is only reachable through the VPN (e.g. another VPN client went away).
                server = self.server
                port = int(server.port) if server.port.isdigit() else (443 if server.scheme == "https" else 80)
                if self.vpn.auto_connect_blocking(server.host, port):
                    ms = self.probe()
            return ms

        run_async(probe_and_maybe_vpn, done, lambda e: done(None))

    # ------------------------------------------------------------------ streaming

    def stream_url(self, path: str) -> str:
        """Blocking (worker thread). An http://127.0.0.1 URL that streams `path` through rclone's
        `serve http` (Range requests: seeking and resuming). A random secret path keeps other
        local users from guessing it."""
        with self._stream_lock:
            if self._stream_base is None:
                client = self.client
                if client is None:
                    raise RcError("Not connected.")
                secret = self._stream_secret
                try:
                    r = client.call("serve/start", {"type": "http", "fs": rfs(), "addr": "127.0.0.1:0",
                                                    "baseurl": "/" + secret, "dir_cache_time": "2s"})
                except RcError as e:
                    if "couldn't find method" in e.message or e.status == 404:
                        self.streaming_supported = False
                        raise RcError(f"This rclone ({self.daemon.version}) can’t stream; "
                                      "rclone 1.70 or newer is needed.") from e
                    raise
                self._stream_base = f"http://{r['addr']}/{secret}/"
            return self._stream_base + url_encode_path(path)
