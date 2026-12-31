"""Synology Drive and DSM: finds out by itself whether the server is a Synology NAS (only then the
browser offers to share), and logs in to DSM when that's needed."""
from __future__ import annotations

import threading
import time

from PySide6.QtCore import QObject, QTimer, Signal
from PySide6.QtWidgets import QApplication, QInputDialog, QLineEdit

from . import applog
from .connection import Connection
from .dsm import (APIError, CodeNeeded, DriveLink, DriveMissing, DSMClient, DSMError, LoginError, NoAnswer,
                  Stopped, Storage, address_url, drive_path, is_private_host, with_public_address)
from .settings import Settings
from .util import Cancel, nfc, on_main, run_thread

UNKNOWN, CHECKING, SYNOLOGY, NOT_SYNOLOGY, UNREACHABLE = "unknown", "checking", "synology", "not_synology", "unreachable"
# How DSM's 2-factor login went. REMEMBERED: DSM knows this computer and doesn't ask for a code.
# ACCEPTED: a code was accepted, but DSM will ask again.
NOT_NEEDED, CODE_NEEDED, REMEMBERED, ACCEPTED = "not_needed", "code_needed", "remembered", "accepted"
SHARED_INTERVAL = 10        # seconds between two requests for what is shared


class _Config(tuple):
    """What a session with DSM depends on (url, self-signed allowed, user, server's login used); a change
    means starting over."""


class SynologySharing(QObject):
    changed = Signal()              # status or login
    shared_changed = Signal()       # what is shared

    def __init__(self, conn: Connection, settings: Settings) -> None:
        super().__init__()
        self.conn, self.settings = conn, settings
        self.status, self.has_drive = UNKNOWN, False
        # What is shared in Synology Drive, by Drive path; true if it has a public link.
        self.shared_items: dict[str, bool] = {}
        self.problem = ""           # why the shared items can't be listed
        self.is_logged_in = False
        self.two_factor = ""
        # DSM refused the login: not tried again in the background, as DSM blocks computers after too
        # many failed logins.
        self.login_refused = False
        self.not_answering = False  # logged in before, but the last request got no answer
        self._client: DSMClient | None = None
        self._config: _Config | None = None
        self._client_lock, self._login_lock = threading.Lock(), threading.Lock()
        self._md5_problem = ""      # why this session can't calculate checksums
        self._link_changes = 0      # counts links made and removed here, so an older list doesn't undo them
        self._shared_busy = self._shared_again = False
        self._shared_session = 0    # counts the resets, so an answer from before one isn't used
        self._last_shared = float("-inf")
        self._shared_retry = 30
        self._check_delay = 30
        self._check_timer, self._shared_timer = QTimer(self), QTimer(self)
        for timer, slot in ((self._check_timer, self._check), (self._shared_timer, self._load_shared)):
            timer.setSingleShot(True)
            timer.timeout.connect(slot)
        conn.connected.connect(self.refresh)
        conn.state_changed.connect(lambda _: None if conn.is_connected else self.reset())
        conn.dsm_storage = self.storage
        settings.changed.connect(self._on_setting)

    # ---------------------------------------------------------------- settings

    @property
    def enabled(self) -> bool:
        return self.settings.get("drive_enabled")

    @property
    def is_synology(self) -> bool:
        return self.status == SYNOLOGY

    @property
    def uses_server_login(self) -> bool:
        return self.settings.get("dsm_use_server_login")

    @property
    def username(self) -> str:
        return (self.conn.server.username if self.uses_server_login else self.settings.get("dsm_username")).strip()

    @property
    def default_lan_url(self) -> str | None:
        """The server's own address, with DSM's port."""
        s = self.conn.server
        host = f"[{s.host}]" if s.host.count(":") > 1 and not s.host.startswith("[") else s.host
        return address_url(host, s.scheme, dsm_ports=True)

    @property
    def lan_url(self) -> str | None:
        """Where the app reaches Synology Drive: the LAN address in Settings, or else the default."""
        if not self.conn.server.is_complete:
            return None
        custom = self.settings.get("lan_address").strip()
        return address_url(custom, self.conn.server.scheme, dsm_ports=True) if custom else self.default_lan_url

    @property
    def default_dsm_url(self) -> str | None:
        """The LAN address with DSM's port."""
        url = self.lan_url
        if not url:
            return None
        scheme, rest = url.split("://", 1)
        if "/" not in rest:
            return url
        address = rest.split("/")[0]        # e.g. https://nas/drive, which opens only Synology Drive
        host = address if address.endswith("]") else address.rsplit(":", 1)[0]
        return address_url(host, scheme, dsm_ports=True)

    @property
    def dsm_url(self) -> str | None:
        """DSM in a web browser: the DSM address in Settings, or else the default."""
        custom = self.settings.get("dsm_address").strip()
        # An address typed with https:// is complete as it is; a bare name gets DSM's port.
        return address_url(custom, self.conn.server.scheme, dsm_ports="://" not in custom) if custom else \
            self.default_dsm_url

    @property
    def default_public_address(self) -> str | None:
        """The VPN server's address: it's often the NAS itself."""
        vpn = self.conn.vpn
        host = vpn.server_name if vpn.enabled else None
        return f"https://{host}" if host and not is_private_host(host) else None

    @property
    def public_address(self) -> str | None:
        """What public links start with: opens Synology Drive from the internet."""
        return address_url(self.settings.get("public_address").strip() or self.default_public_address or "")

    def _wanted_config(self) -> _Config | None:
        url = self.lan_url if self.enabled else None
        if not url:
            return None
        return _Config((url, self.conn.server.allow_self_signed, self.username, self.uses_server_login))

    def _on_setting(self, key: str) -> None:
        if key in ("drive_enabled", "dsm_use_server_login"):
            self.refresh()

    def refresh_if_changed(self) -> None:
        """After the text fields in Settings: only starts over if they matter to the session."""
        if self.conn.is_connected and self._wanted_config() != self._config:
            self.refresh()

    # ---------------------------------------------------------------- finding a Synology NAS

    def refresh(self) -> None:
        """Checks whether the server is a Synology NAS: after connecting, and after the settings changed. If
        DSM doesn't answer, it tries again by itself, less and less often."""
        self._check_timer.stop()
        config = self._wanted_config()
        if not self.conn.is_connected or config is None:
            self.reset()
            return
        if config != self._config:
            self.reset()
        if not self.is_synology:
            self.status = CHECKING
            self.changed.emit()
        self._check_delay = 30
        self._check()

    def _check(self) -> None:
        client = self._current_client()
        if client is None or not self.conn.is_connected:
            return

        def found(drive: bool):
            if client is self._client:
                if not self.is_synology or self.has_drive != drive:
                    applog.log.info("The server is a Synology NAS" + (" with Synology Drive: public links are available"
                                                                      if drive else " without Synology Drive"))
                self._answered(SYNOLOGY, drive)

        def failed(e: Exception):
            if client is not self._client:
                return
            if isinstance(e, DSMError):
                self._answered(NOT_SYNOLOGY, False)
                return
            # A NAS found earlier is still one, even if it doesn't answer right now.
            if not self.is_synology:
                self.status = UNREACHABLE
                self.changed.emit()
            self._check_timer.start(self._check_delay * 1000)
            self._check_delay = min(300, self._check_delay * 2)

        run_thread(client.discover, found, failed)

    def _answered(self, status: str, drive: bool) -> None:
        self.status, self.has_drive = status, drive
        self.changed.emit()
        self.refresh_shared()

    def reset(self) -> None:
        """Forgets the DSM session (disconnected, turned off, or the login changed)."""
        self._check_timer.stop()
        self._shared_timer.stop()
        self._shared_busy = self._shared_again = False
        self._shared_session += 1
        self._last_shared, self._shared_retry = float("-inf"), 30
        self.login_refused = self.is_logged_in = self.not_answering = self.has_drive = False
        self._md5_problem = self.problem = self.two_factor = ""
        with self._client_lock:
            self._client = self._config = None
        self.status = UNKNOWN
        self._set_shared({})
        self.changed.emit()

    def _current_client(self) -> DSMClient | None:
        config = self._wanted_config()
        if config is None:
            return None
        with self._client_lock:
            if self._client is None or self._config != config:
                self._client, self._config = DSMClient(config[0], config[1]), config
            return self._client

    # ---------------------------------------------------------------- logging in (background threads)

    def _logged_in_client(self, background: bool, needs_drive: bool) -> DSMClient:
        """The DSM session, logged in if it wasn't yet. `background`: nobody asked for it just now, so it never
        asks for a 2-factor code. `needs_drive`: Synology Drive has to be there."""
        with self._login_lock:              # one login at a time
            if background and self.login_refused:
                raise DSMError(self.problem or "DSM refused the login.")
            try:
                client = self._log_in(background, needs_drive)
            except (LoginError, CodeNeeded) as e:
                if background:              # (at once: others may be waiting to try the same login)
                    self.login_refused = True
                    self.problem = str(e)
                    if isinstance(e, CodeNeeded):
                        self.two_factor = CODE_NEEDED
                        self.problem += " Click Test in Settings → Sharing to enter it."
                raise
            if client is self._client and (not self.is_logged_in or self.login_refused):
                self.is_logged_in = True
                self.login_refused = False
                on_main(self._logged_in)
            return client

    def _logged_in(self) -> None:
        self.changed.emit()
        self.refresh_shared()
        self.conn.refresh_storage()

    def _log_in(self, background: bool, needs_drive: bool) -> DSMClient:
        if not self.enabled:
            raise DSMError("Synology Drive is turned off in Settings → Sharing.")
        client, config = self._current_client(), self._config
        if client is None or config is None:
            raise DSMError("The LAN address isn’t valid. Check it in Settings → Sharing.")
        if client.is_logged_in:
            return client
        url, _, user, server_login = config
        if not user:
            raise DSMError("No server username is set (Settings → Server)." if server_login else
                           "No DSM username is set (Settings → Sharing).")
        drive = client.discover()
        if client is not self._client:
            raise Stopped()                 # settings changed or disconnected meanwhile
        self.status, self.has_drive = SYNOLOGY, drive
        if needs_drive and not drive:
            raise DriveMissing()

        passwords = self.conn.passwords
        password = passwords.read() if server_login else passwords.read_secret("dsm-password")
        # Saved as "user@host<tab>ID": only valid for that account.
        account = f"{user}@{url.split('://', 1)[1].split('/')[0]}"
        saved = passwords.read_secret("dsm-device").split("\t", 1)
        device = saved[1] if len(saved) == 2 and saved[0] == account else None
        code = None
        while True:
            try:
                new_device = client.login(user, password, code, device)
                break
            except CodeNeeded as e:
                if background:
                    raise
                if client is self._client:
                    self.two_factor = CODE_NEEDED
                    on_main(self.changed.emit)
                code = self._ask_code(user, e.wrong)
                if not code:
                    raise Stopped() from None
        if new_device:
            passwords.save_secret("dsm-device", f"{account}\t{new_device}")
        if client is self._client:
            self.two_factor = (REMEMBERED if new_device else ACCEPTED) if code else REMEMBERED if device else NOT_NEEDED
        on_main(lambda: applog.log.info(f"Logged in to DSM as {user}"))
        return client

    @staticmethod
    def _ask_code(user: str, wrong: bool) -> str | None:
        """2-factor login: asked once, then DSM remembers this computer."""
        done, answer = threading.Event(), []

        def ask():
            try:
                title = "That code wasn’t accepted" if wrong else "Enter the 2-factor code for DSM"
                text, ok = QInputDialog.getText(
                    QApplication.activeWindow(), title, f"{title}.\n\nOpen the authenticator app you use for “{user}” on "
                    "your Synology NAS.\nYou only need to do this once on this computer.\n\n6-digit code:",
                    QLineEdit.Normal)
                answer.append("".join(text.split()) if ok else None)
            finally:
                done.set()

        on_main(ask)
        done.wait()
        return answer[0] if answer else None

    def _perform(self, work, background: bool = False, needs_drive: bool = True):
        """Runs work(client) logged in, logging in again if the session ended in the meantime."""
        client = self._logged_in_client(background, needs_drive)
        try:
            return work(client)
        except APIError as e:
            if not e.session_ended:
                raise
        with self._client_lock:
            if client is self._client:
                self._client = None
                self.is_logged_in = False
        return work(self._logged_in_client(background, needs_drive))

    def reconnect(self) -> None:
        """The Reconnect button: also logs in again if DSM refused the login. (That isn't tried again by itself, but
        now it was asked for.)"""
        if self.conn.can_reconnect:
            if self.problem:
                self.reset()
            self.conn.connect_server()

    def test(self, done, failed) -> None:
        """For the Test button in Settings: logs in from scratch."""
        with self._client_lock:
            self._client = None
        self.is_logged_in = False

        def finished(e=None):
            if e is None:
                self.problem = ""
                self.refresh_shared()
            elif isinstance(e, (LoginError, CodeNeeded)):
                self.login_refused, self.problem = True, str(e)
            self.changed.emit()
            if not self.is_synology:
                self.refresh()              # keep checking automatically
            done() if e is None else failed(e)

        run_thread(lambda: self._logged_in_client(False, True), lambda _: finished(), finished)

    def storage(self) -> Storage | None:
        """Used and total space, as DSM reports it; None if it doesn't. Only asked with a login that's there
        anyway: an account without File Station gets an error that looks like an ended session."""
        client = self._client
        if client is None or not client.is_logged_in:
            return None
        try:
            return client.storage()
        except (DSMError, NoAnswer) as e:
            applog.log.add_threadsafe(applog.INFO, "App", f"DSM doesn’t tell how much space is used: {e}")
            return None

    def md5(self, path: str, cancel: Cancel) -> str:
        """The MD5 checksum of a file on the server. A FileError applies to this file only, NoAnswer means
        that the NAS can't be reached, and a DSMError that no file can be checked."""
        if not self.conn.is_connected:
            raise NoAnswer("Not connected.")
        if self.status == NOT_SYNOLOGY:
            raise DSMError("This needs a Synology NAS.")
        if self._md5_problem:
            raise DSMError(self._md5_problem)
        full = "/" + self._full_path(path)
        try:
            return self._perform(lambda c: c.md5(full, cancel), background=True, needs_drive=False)
        except APIError as e:
            if e.session_ended:             # also right after logging in: File Station isn't allowed
                self._md5_problem = "This account isn’t allowed to use File Station."
                raise DSMError(self._md5_problem) from None
            raise

    # ---------------------------------------------------------------- shared items (the link symbols)

    def refresh_shared(self) -> None:
        """Asks Synology Drive again what is shared: called when folders are listed. At most one request in
        SHARED_INTERVAL seconds; if the NAS doesn't answer, it tries again by itself."""
        if not self.is_synology or not self.has_drive or self.login_refused:
            return
        if self._shared_busy:
            self._shared_again = True
        elif not self._shared_timer.isActive():
            self._shared_timer.start(int(1000 * max(0.0, SHARED_INTERVAL - (time.monotonic() - self._last_shared))))

    def _load_shared(self) -> None:
        self._shared_busy, self._shared_again = True, False
        session, changes = self._shared_session, self._link_changes

        def finished() -> bool:
            """False if this is about another session by now."""
            if session != self._shared_session:
                return False
            self._shared_busy, self._last_shared = False, time.monotonic()
            return True

        def loaded(found: dict[str, bool]):
            items = {nfc(p): public for p, public in found.items()}
            if not finished():
                return
            self._shared_retry = 30
            if changes != self._link_changes:      # a link was made or removed meanwhile: ask again
                self._shared_again = True
            else:
                if items != self.shared_items or self.problem:
                    n = len(items)
                    applog.log.info(f"Shared in Synology Drive: {n} item{'' if n == 1 else 's'}, "
                                    f"{sum(items.values())} with a public link")
                self.problem, self.not_answering = "", False
                self._set_shared(items)
                self.changed.emit()
            if self._shared_again:
                self.refresh_shared()

        def failed(e: Exception):
            if not finished():
                return
            if isinstance(e, DSMError):
                text = self.problem if self.login_refused and self.problem else str(e)
                applog.log.warn(f"Can’t list what is shared in Synology Drive: {text}")
                self.problem, self.not_answering = text, False
            elif not isinstance(e, Stopped):
                self.not_answering = True
                self._shared_timer.start(self._shared_retry * 1000)
                self._shared_retry = min(300, self._shared_retry * 2)
            self.changed.emit()

        run_thread(lambda: self._perform(lambda c: c.shared_items(), background=True), loaded, failed)

    def _set_shared(self, items: dict[str, bool]) -> None:
        if items != self.shared_items:
            self.shared_items = items
            self.shared_changed.emit()

    def shared_state(self, path: str) -> bool | None:
        """None if the item isn't shared; true if it has a public link."""
        if not self.shared_items:
            return None
        p = drive_path(self._full_path(path), self.conn.server.username)
        return self.shared_items.get(nfc(p)) if p else None

    def _set_link(self, exists: bool, path: str) -> None:
        self._link_changes += 1
        path = nfc(path)
        if exists:
            self._set_shared({**self.shared_items, path: True})
        elif self.shared_items.get(path):
            self._set_shared({k: v for k, v in self.shared_items.items() if k != path})
            self.refresh_shared()           # it may still be shared with certain people

    # ---------------------------------------------------------------- public links

    def drive_path(self, path: str) -> str:
        """Raises if Synology Drive can't share the item."""
        p = drive_path(self._full_path(path), self.conn.server.username)
        if p is None:
            raise DSMError("In home folders, Synology Drive can only share what’s inside your own “Drive” folder "
                           "(home/Drive). Move the item there, or to a shared folder that is a team folder in Synology "
                           "Drive.")
        return p

    def _full_path(self, path: str) -> str:
        """From the server's root, also if the browser starts in a folder."""
        return "/".join(p for p in (self.conn.server.path.strip("/"), path) if p)

    def existing_link(self, path: str, done, failed) -> None:
        """`path`: of Synology Drive. done(link or None)."""
        def got(link: DriveLink | None):
            self._set_link(link is not None, path)
            done(link and with_public_address(link, self.public_address))

        run_thread(lambda: self._perform(lambda c: c.public_link(path)), got, failed)

    def create_link(self, path: str, done, failed) -> None:
        def made(link: DriveLink):
            self._set_link(True, path)
            done(with_public_address(link, self.public_address))

        run_thread(lambda: self._perform(lambda c: c.create_public_link(path)), made, failed)

    def remove_link(self, link: DriveLink, path: str, done, failed) -> None:
        def removed(_):
            self._set_link(False, path)
            done()

        run_thread(lambda: self._perform(lambda c: c.remove_public_link(link, path)), removed, failed)
