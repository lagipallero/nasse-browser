"""Server settings, preferences (QSettings INI in ~/.config) and the password store."""
from __future__ import annotations

import base64
import json
import os
import shutil
import subprocess
import urllib.parse
from dataclasses import dataclass, fields, replace
from pathlib import Path

from PySide6.QtCore import QObject, QSettings, QStandardPaths, Signal

from .util import APP_NAME, CONFIG_DIR, DEFAULT_HIDE_PATTERNS, HiddenItems, parse_patterns, rwithin

VENDORS = [
    ("other", "Generic WebDAV (Synology, QNAP, …)"),
    ("nextcloud", "Nextcloud"),
    ("owncloud", "ownCloud"),
    ("sharepoint", "SharePoint"),
    ("fastmail", "Fastmail Files"),
    ("rclone", "rclone serve webdav"),
]


@dataclass
class ServerSettings:
    nickname: str = ""
    scheme: str = "http"
    host: str = ""
    port: str = ""
    path: str = ""
    username: str = ""
    vendor: str = "other"
    allow_self_signed: bool = False

    @property
    def is_complete(self) -> bool:
        return bool(self.host.strip())

    def normalized(self) -> "ServerSettings":
        """Accepts a full URL pasted into the address field (https://nas.local:5006/dav)."""
        s = ServerSettings(**{f.name: getattr(self, f.name) for f in fields(self)})
        for f in ("nickname", "host", "port", "path"):
            setattr(s, f, getattr(s, f).strip())
        if "://" in s.host:
            u = urllib.parse.urlsplit(s.host)
            if u.scheme in ("http", "https"):
                s.scheme = u.scheme
            if u.port:
                s.port = str(u.port)
            if u.path and u.path != "/":
                s.path = u.path
            s.host = u.hostname or s.host
        s.host = s.host.rstrip("/")
        return s

    @property
    def url(self) -> str:
        u = f"{self.scheme}://{self.host}"
        if self.port:
            u += f":{self.port}"
        p = self.path.strip("/")
        return u + (f"/{p}" if p else "")

    @property
    def display_name(self) -> str:
        return self.nickname.strip() or self.host or "No server"

    @property
    def account_name(self) -> str:
        """"anna @ Home server", or just the server's name when there's no username."""
        user = self.username.strip()
        return f"{user} @ {self.display_name}" if user and self.is_complete else self.display_name


# Preference keys and defaults.
DEFAULTS = {
    "download_folder": "",
    "transfers": 4,
    "auto_show_transfers": True,
    "auto_remove_completed": False,
    "hide_moves": False,
    "follow_links": False,          # symbolic links that are uploaded, compared or merged into (never those inside folders)
    "verify_folders": True,         # after copying a folder, check that every file is there
    "verify_transfers": False,      # compare MD5 checksums after copying (Synology only)
    "checksum_speed": 0.0,          # measured: bytes per second the server reads for MD5
    "compare_names": True,          # Compare & Verify: what counts, or is shown
    "compare_folder_names": False,
    "compare_sizes": True,
    "compare_contents": True,
    "compare_dates": False,
    "drag_out_downloads": True,     # dropping items outside the window downloads them
    "vpn_enabled": False,
    "vpn_mode": "always",           # "always" | "when_needed"
    "vpn_config_name": "",
    "vpn_username": "",
    "vpn_needs_login": False,
    "vpn_needs_key_password": False,
    "vpn_remotes": "",
    "vpn_disconnect_on_quit": True,
    "vpn_use_server_login": False,  # VPN login = the server's username/password
    "hide_enabled": True,
    "hide_patterns": DEFAULT_HIDE_PATTERNS,
    "hidden_folders": "[]",         # paths of folders hidden with the context menu, as JSON
    "show_hidden": False,           # View menu: show everything that is hidden
    "quick_search": True,
    "read_only": False,
    "open_mode": "player",          # "player" (stream URL) or "default" (download, then system default app)
    "player_command": "",           # "" = detect (vlc, mpv, …)
    "preview_limit_mb": 100,        # larger files aren't downloaded for a space-bar preview
    "deep_search_folders": True,
    "deep_search_files": True,
    "drive_enabled": True,          # public links with Synology Drive
    "show_link_symbols": True,      # link symbols on what is shared in Synology Drive
    "dsm_use_server_login": True,   # DSM login = the server's username/password
    "dsm_username": "",
    "lan_address": "",              # reaches Synology Drive; "" = the server's address with DSM's port
    "dsm_address": "",              # DSM in a web browser; "" = the LAN address with DSM's port
    "public_address": "",           # put in public links; "" = the VPN server's address
    "asked_to_import": False,       # at the first start
    "login_missing": False,         # imported settings: the server's login hasn't been entered yet
}


class Settings(QObject):
    changed = Signal(str)  # key

    def __init__(self) -> None:
        super().__init__()
        CONFIG_DIR.mkdir(parents=True, exist_ok=True)
        self._q = QSettings(str(CONFIG_DIR / f"{APP_NAME}.conf"), QSettings.IniFormat)
        # Read once: background work reads settings too, and a QSettings belongs to one thread.
        self._prefs = {k: self._q.value(f"prefs/{k}", v, type=type(v)) for k, v in DEFAULTS.items()}
        self._server = self._read_server()

    # -- server
    def server(self) -> ServerSettings:
        return replace(self._server)

    def _read_server(self) -> ServerSettings:
        s = ServerSettings()
        for f in fields(ServerSettings):
            default = getattr(s, f.name)
            setattr(s, f.name, self._q.value(f"server/{f.name}", default, type=type(default)))
        return s

    def set_server(self, s: ServerSettings) -> None:
        self._server = replace(s)
        for f in fields(ServerSettings):
            self._q.setValue(f"server/{f.name}", getattr(s, f.name))
        self._q.sync()
        self.changed.emit("server")

    # -- preferences
    def get(self, key: str):
        return self._prefs[key]

    def set(self, key: str, value) -> None:
        if self.get(key) == value:
            return
        self._prefs[key] = value
        self._q.setValue(f"prefs/{key}", value)
        self._q.sync()
        self.changed.emit(key)

    def download_folder(self) -> Path:
        p = self.get("download_folder")
        if p:
            return Path(p)
        loc = QStandardPaths.writableLocation(QStandardPaths.DownloadLocation)
        return Path(loc or Path.home() / "Downloads")

    def hide_patterns(self) -> list[str]:
        return parse_patterns(self.get("hide_patterns")) if self.get("hide_enabled") else []

    # Hidden folders: paths on the server.
    def hidden_folders(self) -> set[str]:
        try:
            folders = json.loads(self.get("hidden_folders"))
        except ValueError:
            return set()
        return {f for f in folders if isinstance(f, str)} if isinstance(folders, list) else set()

    def _save_hidden_folders(self, folders: set[str]) -> None:
        self.set("hidden_folders", json.dumps(sorted(folders), ensure_ascii=False))

    def hide_folders(self, paths: list[str], hide: bool) -> None:
        now = self.hidden_folders()
        self._save_hidden_folders(now | set(paths) if hide else now - set(paths))

    def folder_moved(self, path: str, dest: str) -> None:
        """Renamed or moved in the app: it stays hidden, and so do the folders in it."""
        self._save_hidden_folders({dest + f[len(path):] if rwithin(f, path) else f for f in self.hidden_folders()})

    def folder_deleted(self, path: str) -> None:
        """Deleted in the app: a new one with the same name isn't hidden."""
        self._save_hidden_folders({f for f in self.hidden_folders() if not rwithin(f, path)})

    def hidden(self) -> HiddenItems:
        return HiddenItems(self.hide_patterns(), self.hidden_folders())

    def active_hidden(self) -> HiddenItems:
        """Nothing while hidden items are shown (View menu)."""
        return HiddenItems() if self.get("show_hidden") else self.hidden()

    def player_command(self) -> list[str] | None:
        """The media player to stream to, as an argv prefix; None if none is found."""
        import shlex
        cmd = self.get("player_command").strip()
        if cmd:
            return shlex.split(cmd)
        return detect_player()


def detect_player() -> list[str] | None:
    for exe in ("vlc", "mpv", "celluloid", "totem", "smplayer", "haruna"):
        if shutil.which(exe):
            return [exe]
    if shutil.which("flatpak"):
        try:
            r = subprocess.run(["flatpak", "info", "org.videolan.VLC"], capture_output=True, timeout=5)
            if r.returncode == 0:
                return ["flatpak", "run", "org.videolan.VLC"]
        except (OSError, subprocess.SubprocessError):
            pass
    if os.path.isdir("/Applications/VLC.app"):  # running on macOS (testing)
        return ["open", "-a", "VLC"]
    return None


# ---------------------------------------------------------------- password store

class PasswordStore:
    """Uses the desktop keyring (Secret Service: GNOME Keyring, KWallet, KeePassXC …) through
    `secret-tool` when available; otherwise a file only you can read (0600) in ~/.config,
    which is how rclone itself keeps passwords in rclone.conf."""

    ATTRS = ["service", APP_NAME, "account", "webdav-password"]
    FILE = CONFIG_DIR / "password"

    @staticmethod
    def _secret_tool() -> str | None:
        return shutil.which("secret-tool")

    def description(self) -> str:
        if self._secret_tool():
            return "Stored in your desktop keyring (Secret Service)."
        return f"Stored in {self.FILE} (readable only by you). Install “secret-tool” (libsecret) to use your keyring instead."

    def read(self) -> str:
        tool = self._secret_tool()
        if tool:
            try:
                r = subprocess.run([tool, "lookup", *self.ATTRS], capture_output=True, text=True, timeout=120)
                if r.returncode == 0:
                    return r.stdout
            except (OSError, subprocess.SubprocessError):
                pass
        try:
            return base64.b64decode(self.FILE.read_text().strip()).decode()
        except (OSError, ValueError):
            return ""

    def save(self, password: str) -> None:
        tool = self._secret_tool()
        if tool:
            try:
                if password:
                    r = subprocess.run([tool, "store", f"--label={APP_NAME} WebDAV password", *self.ATTRS],
                                       input=password, text=True, capture_output=True, timeout=120)
                else:
                    r = subprocess.run([tool, "clear", *self.ATTRS], capture_output=True, timeout=30)
                if r.returncode == 0:
                    self._remove_file()
                    return
            except (OSError, subprocess.SubprocessError):
                pass  # no keyring running: fall back to the file
        if not password:
            self._remove_file()
            return
        CONFIG_DIR.mkdir(parents=True, exist_ok=True)
        fd = os.open(self.FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(base64.b64encode(password.encode()).decode())

    # Other secrets (the VPN login), stored the same way under their own account name.
    def read_secret(self, name: str) -> str:
        tool = self._secret_tool()
        if tool:
            try:
                r = subprocess.run([tool, "lookup", "service", APP_NAME, "account", name],
                                   capture_output=True, text=True, timeout=120)
                if r.returncode == 0:
                    return r.stdout
            except (OSError, subprocess.SubprocessError):
                pass
        try:
            return base64.b64decode((CONFIG_DIR / f"secret-{name}").read_text().strip()).decode()
        except (OSError, ValueError):
            return ""

    def save_secret(self, name: str, value: str) -> None:
        tool = self._secret_tool()
        path = CONFIG_DIR / f"secret-{name}"
        if tool:
            try:
                args = ([tool, "store", f"--label={APP_NAME} {name}", "service", APP_NAME, "account", name]
                        if value else [tool, "clear", "service", APP_NAME, "account", name])
                r = subprocess.run(args, input=value or None, text=True, capture_output=True, timeout=120)
                if r.returncode == 0:
                    path.unlink(missing_ok=True)
                    return
            except (OSError, subprocess.SubprocessError):
                pass
        if not value:
            path.unlink(missing_ok=True)
            return
        CONFIG_DIR.mkdir(parents=True, exist_ok=True)
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(base64.b64encode(value.encode()).decode())

    def _remove_file(self) -> None:
        try:
            self.FILE.unlink()
        except OSError:
            pass
