"""The settings in one JSON file, the same as the Mac version's: exported on one computer, imported on another.
The VPN config is embedded, encrypted; so are the usernames and passwords, if asked for."""
from __future__ import annotations

import base64
import hashlib
import json
import os
import re
from dataclasses import dataclass, field
from pathlib import Path

from .aesgcm import seal, unseal
from .settings import VENDORS, ServerSettings, Settings
from .util import nfc, tilde, write_private
from .vpn import CONFIG_FILE
from .vpn_helper import without_login

FORMAT, VERSION = "nasse-browser settings", 1
SCHEME, ROUNDS = "AES-256-GCM, PBKDF2-SHA256", 600_000
# The parts that can be left out when exporting. Importing leaves alone what isn't in the file.
SERVER, VPN, HIDDEN_FOLDERS, SYNOLOGY_DRIVE, APP = PARTS = ("server", "vpn", "hidden_folders", "synology_drive", "app")
MODES = {"always": "always", "when_needed": "whenNeeded"}


class SettingsFileError(Exception):
    pass


def without_address_login(address: str) -> str:
    """"https://user:password@nas" → "https://nas"."""
    return re.sub(r"^(\s*[A-Za-z][A-Za-z0-9+.-]*://)?[^/]*@", lambda m: m.group(1) or "", address)


# What an option in a file may be: these return the value for this app, or None to leave the option out.
def _bool(v):
    return v if isinstance(v, bool) else None


def _text(v):
    return v if isinstance(v, str) else None


def _address(v):
    return without_address_login(v) if isinstance(v, str) else None


def _number(low: int, high: int):
    return lambda v: v if isinstance(v, int) and not isinstance(v, bool) and low <= v <= high else None


def _mode(v):
    return next((ours for ours, name in MODES.items() if name == v), None)


def _folders(v):
    ok = isinstance(v, list) and all(isinstance(f, str) for f in v)
    return json.dumps(sorted(set(v)), ensure_ascii=False) if ok else None


def _folder(v):
    """A folder that this computer doesn't have: keep what is chosen here."""
    if not isinstance(v, str):
        return None
    path = os.path.expanduser(v)
    return path if not v or os.path.isdir(path) else None


# Part → name in the file → (key here, rule). Not in the file: usernames, what is read from the VPN config when it's
# imported, window positions, and the player command (importing a file shouldn't choose a program to run).
OPTIONS = {
    VPN: {"vpnEnabled": ("vpn_enabled", _bool), "vpnMode": ("vpn_mode", _mode),
          "vpnDisconnectOnQuit": ("vpn_disconnect_on_quit", _bool), "vpnUseServerLogin": ("vpn_use_server_login", _bool)},
    HIDDEN_FOLDERS: {"hiddenFolders": ("hidden_folders", _folders)},
    SYNOLOGY_DRIVE: {"synologyDriveEnabled": ("drive_enabled", _bool), "showSharedDots": ("show_link_symbols", _bool),
                     "dsmUseServerLogin": ("dsm_use_server_login", _bool), "dsmAddress": ("lan_address", _address),
                     "dsmWebAddress": ("dsm_address", _address), "dsmPublicAddress": ("public_address", _address)},
    APP: {"downloadFolder": ("download_folder", _folder), "concurrentTransfers": ("transfers", _number(1, 16)),
          "previewLimitMB": ("preview_limit_mb", _number(1, 1_000_000)),
          "autoShowTransfers": ("auto_show_transfers", _bool), "autoRemoveCompleted": ("auto_remove_completed", _bool),
          "hideMoveOperations": ("hide_moves", _bool), "followSymbolicLinks": ("follow_links", _bool),
          "verifyFolders": ("verify_folders", _bool),
          "verifyUploads": ("verify_transfers", _bool), "compareNames": ("compare_names", _bool),
          "compareFolderNames": ("compare_folder_names", _bool), "compareSizes": ("compare_sizes", _bool),
          "compareContents": ("compare_contents", _bool), "compareDates": ("compare_dates", _bool),
          "hideFilteredItems": ("hide_enabled", _bool), "hidePatterns": ("hide_patterns", _text),
          "showHiddenItems": ("show_hidden", _bool), "searchEnabled": ("quick_search", _bool),
          "deepSearchFolders": ("deep_search_folders", _bool), "deepSearchFiles": ("deep_search_files", _bool),
          "readOnlyMode": ("read_only", _bool),
          # Only in the Linux version:
          "linuxOpenMode": ("open_mode", lambda v: v if v in ("player", "default") else None),
          "linuxDragOutDownloads": ("drag_out_downloads", _bool)},
}


@dataclass
class Login:
    username: str = ""
    password: str = ""
    key_password: str = ""      # of the VPN's private key


@dataclass
class Secrets:
    """What is encrypted in the file."""
    vpn_name: str = ""
    vpn_config: str = ""
    logins: dict[str, Login] = field(default_factory=dict)      # by part: SERVER, VPN, SYNOLOGY_DRIVE

    NAMES = {SERVER: "server", VPN: "vpn", SYNOLOGY_DRIVE: "dsm"}

    def __bool__(self) -> bool:
        return bool(self.vpn_config or self.logins)

    def to_json(self) -> bytes:
        o = {}
        if self.vpn_config:
            o["vpnName"], o["vpnConfig"] = self.vpn_name, self.vpn_config
        for part, login in self.logins.items():
            o[self.NAMES[part]] = {"username": login.username, "password": login.password}
            if part == VPN:
                o["vpn"]["keyPassword"] = login.key_password
        return json.dumps(o, ensure_ascii=False).encode()

    @classmethod
    def from_json(cls, data: bytes) -> "Secrets":
        o = json.loads(data)

        def text(d: dict, key: str) -> str:
            v = d.get(key)
            if v is not None and not isinstance(v, str):
                raise ValueError(key)
            return v or ""

        s = cls(text(o, "vpnName"), text(o, "vpnConfig"))
        for part, name in cls.NAMES.items():
            if o.get(name) is not None:
                s.logins[part] = Login(text(o[name], "username"), text(o[name], "password"), text(o[name], "keyPassword"))
        return s


def _key(password: str, salt: bytes, rounds: int) -> bytes:
    # (The same letters can be typed as different characters: ä, or a and ¨.)
    return hashlib.pbkdf2_hmac("sha256", nfc(password).encode(), salt, rounds, 32)


class SettingsFile:
    def __init__(self) -> None:
        self.server: ServerSettings | None = None       # without the username
        self.uses_login = False         # the server had a username, so one has to be entered after importing
        self.options: dict[str, object] = {}            # as in the file: name → value
        self.encrypted: dict | None = None
        self.plain_vpn: tuple[str, str] | None = None   # (name, config) in files from before it was encrypted

    @property
    def parts(self) -> set[str]:
        """What the file has."""
        out = {part for part, options in OPTIONS.items() if options.keys() & self.options.keys()}
        return out | {SERVER} if self.server else out

    def values(self) -> dict[str, object]:
        """The options with this app's keys and values. What isn't usable here is left out."""
        out = {}
        for options in OPTIONS.values():
            for name, (key, rule) in options.items():
                value = rule(self.options[name]) if name in self.options else None
                if value is not None:
                    out[key] = value
        return out

    # ---------------------------------------------------------------- the current settings

    @classmethod
    def current(cls, parts: set[str], settings: Settings) -> "SettingsFile":
        f = cls()
        if SERVER in parts:
            s = settings.server()
            f.uses_login = bool(s.username)
            s.username, s.host = "", without_address_login(s.host)
            f.server = s.normalized()
        for part, options in OPTIONS.items():
            if part not in parts:
                continue
            for name, (key, rule) in options.items():
                value = settings.get(key)
                if key == "hidden_folders":
                    value = sorted(settings.hidden_folders())
                elif key == "vpn_mode":
                    value = MODES.get(value, "always")
                elif key == "download_folder" and value:
                    value = tilde(value)        # "~/Downloads" also fits another account
                elif rule is _address:
                    value = without_address_login(value)
                f.options[name] = value
        return f

    # ---------------------------------------------------------------- encryption

    @property
    def addresses(self) -> bytes:
        """Where the logins are for. They only open together with the same ones, so a file that was changed to point
        somewhere else doesn't get them sent there."""
        s, lan = self.server, self.options.get("dsmAddress")
        fields = [s.scheme, s.host, s.port, "true" if s.allow_self_signed else "false"] if s else ["-"] * 4
        fields += [self.plain_vpn[1] if self.plain_vpn else "-", _address(lan) if isinstance(lan, str) else "-"]
        return "\n".join(f"{len(f.encode())}:{f}" for f in fields).encode()

    def encrypt(self, secrets: Secrets, password: str) -> None:
        salt = os.urandom(32)
        data = seal(_key(password, salt, ROUNDS), secrets.to_json(), self.addresses)
        self.encrypted = {"encryption": SCHEME, "rounds": ROUNDS, "salt": base64.b64encode(salt).decode(),
                          "data": base64.b64encode(data).decode()}

    def decrypt(self, password: str) -> Secrets:
        e = self.encrypted
        try:
            key = _key(password, base64.b64decode(e["salt"]), e["rounds"])
            return Secrets.from_json(unseal(key, base64.b64decode(e["data"]), self.addresses))
        except (ValueError, TypeError, AttributeError) as error:
            raise SettingsFileError("The password is wrong, or the file has been changed.") from error

    # ---------------------------------------------------------------- JSON

    def write(self, path: Path) -> None:
        o = {"format": FORMAT, "version": VERSION, "options": self.options}
        if self.server:
            s = self.server
            o["server"] = {"nickname": s.nickname, "scheme": s.scheme, "host": s.host, "port": s.port, "path": s.path,
                           "vendor": s.vendor, "allowSelfSigned": s.allow_self_signed, "usesLogin": self.uses_login}
        if self.encrypted:
            o["encrypted"] = self.encrypted
        write_private(path, (json.dumps(o, ensure_ascii=False, indent=2, sort_keys=True) + "\n").encode())

    @classmethod
    def read(cls, path: Path) -> "SettingsFile":
        try:
            o = json.loads(path.read_bytes()) if path.stat().st_size < 5_000_000 else None
        except (ValueError, RecursionError):
            o = None
        if not isinstance(o, dict) or o.get("format") != FORMAT or not isinstance(o.get("version"), int):
            raise SettingsFileError("This isn’t a nasse-browser settings file.")
        if o["version"] > VERSION:
            raise SettingsFileError("This file was made by a newer version of nasse-browser. Update the app first "
                                    "(Help → Check for Updates…).")
        f = cls()
        if o.get("server") is not None:
            f._read_server(o["server"])
        vpn = o.get("vpn")
        if isinstance(vpn, dict) and isinstance(vpn.get("config"), str):
            f.plain_vpn = (vpn["name"] if isinstance(vpn.get("name"), str) else "", without_login(vpn["config"]))
        if isinstance(o.get("options"), dict):
            f.options = o["options"]
        e = o.get("encrypted") or o.get("logins")
        if e is not None:
            try:
                ok = 100_000 <= e["rounds"] <= 5_000_000 and len(base64.b64decode(e["salt"], validate=True)) >= 16 \
                    and isinstance(e["rounds"], int) and base64.b64decode(e["data"], validate=True)
            except (ValueError, TypeError, KeyError):
                ok = False
            if not ok:
                raise SettingsFileError("The encrypted settings in this file are damaged.")
            f.encrypted = e
        if not (f.parts or f.encrypted or f.plain_vpn):
            raise SettingsFileError("There are no settings in this file.")
        return f

    def _read_server(self, o) -> None:
        s = ServerSettings()
        names = {"nickname": "nickname", "scheme": "scheme", "host": "host", "port": "port", "path": "path",
                 "vendor": "vendor", "allowSelfSigned": "allow_self_signed"}
        damaged = SettingsFileError("The server settings in this file are damaged.")
        if not isinstance(o, dict):
            raise damaged
        for name, attr in names.items():
            value = o.get(name)
            if value is not None:
                if type(value) is not type(getattr(s, attr)):
                    raise damaged
                setattr(s, attr, value)
        s.host = without_address_login(s.host)
        try:
            s = s.normalized()
        except ValueError:                  # (an impossible port or address)
            raise damaged from None
        if s.scheme not in ("http", "https") or not (not s.port or (re.fullmatch(r"[0-9]{1,5}", s.port)
                                                                    and int(s.port) < 65536)):
            raise damaged
        if s.vendor not in [key for key, _ in VENDORS]:
            s.vendor = "other"
        self.server, self.uses_login = s, o.get("usesLogin") is True


def current_vpn_config() -> str:
    try:
        return CONFIG_FILE.read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError):
        return ""


def current_secrets(parts: set[str], logins: bool, settings: Settings, passwords) -> Secrets:
    """Blocks while the keyring is unlocked."""
    s = Secrets()
    if VPN in parts and current_vpn_config():
        s.vpn_name, s.vpn_config = settings.get("vpn_config_name"), without_login(current_vpn_config())
    if logins and SERVER in parts:
        s.logins[SERVER] = Login(settings.server().username, passwords.read())
    if logins and VPN in parts:
        s.logins[VPN] = Login(settings.get("vpn_username"), passwords.read_secret("vpn-password"),
                              passwords.read_secret("vpn-key-password"))
    if logins and SYNOLOGY_DRIVE in parts:
        s.logins[SYNOLOGY_DRIVE] = Login(settings.get("dsm_username"), passwords.read_secret("dsm-password"))
    return s
