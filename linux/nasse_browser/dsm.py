"""Talks to DSM's web API: finds out whether a server is a Synology NAS, logs in, makes public links
with Synology Drive, and asks File Station for checksums.

The login is described in Synology's "DSM Login Web API Guide" and File Station in its own guide.
Synology doesn't document the Drive calls; these are the ones its own web and mobile apps use.

Everything here blocks: call it from a background thread."""
from __future__ import annotations

import http.client
import ipaddress
import json
import re
import ssl
import unicodedata
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, replace
from datetime import datetime, timezone

from .util import Cancel

TIMEOUT = 15
AUTH_API = "SYNO.API.Auth"
DRIVE_API = "SYNO.SynologyDrive.AdvanceSharing"
FILES_API = "SYNO.SynologyDrive.Files"
SHARES_API = "SYNO.FileStation.List"
MD5_API = "SYNO.FileStation.MD5"


@dataclass(frozen=True)
class DriveLink:
    """A public link made with Synology Drive."""
    id: str                     # identifies the link when removing it
    url: str
    role: str = ""              # "viewer", "commenter", "editor"…
    has_password: bool = False
    expires: datetime | None = None

    @property
    def is_private(self) -> bool:
        """It only works in the server's own network or VPN."""
        host = urllib.parse.urlsplit(self.url).hostname
        return bool(host) and is_private_host(host)


@dataclass(frozen=True)
class Storage:
    used: int
    total: int


# ---------------------------------------------------------------- errors

class NoAnswer(Exception):
    """DSM can't be reached (right now)."""


class Stopped(Exception):
    """The user stopped it, or it isn't needed any more."""


class FileError(Exception):
    """Applies to this file only; other errors apply to every file."""


class DSMError(Exception):
    pass


class NotSynology(DSMError):
    """The address answered, but not as a Synology NAS does."""

    def __init__(self) -> None:
        super().__init__("This isn’t a Synology NAS, or its LAN address is different. You can set the address in "
                         "Settings → Sharing.")


class DriveMissing(DSMError):
    def __init__(self) -> None:
        super().__init__("Synology Drive isn’t available on this NAS. Install and start “Synology Drive Server” in "
                         "DSM’s Package Center.")


class CodeNeeded(DSMError):
    """2-factor login: DSM wants a code. `wrong`: the one that was sent wasn't accepted."""

    def __init__(self, wrong: bool) -> None:
        super().__init__("DSM didn’t accept the 2-factor code." if wrong else "DSM asks for a 2-factor code.")
        self.wrong = wrong


class LoginError(DSMError):
    TEXTS = {
        400: "DSM rejected the username or password. Check them in Settings → Sharing.",
        401: "This DSM account is disabled.",
        402: "This account isn’t allowed to log in to DSM.",
        405: "This account isn’t allowed to log in to DSM.",
        406: "DSM requires 2-factor authentication for this account. Set it up by logging in to DSM in a web browser "
             "first.",
        407: "DSM has blocked this computer’s address after too many failed logins. An administrator can remove it in "
             "Control Panel → Security → Protection.",
        **dict.fromkeys((408, 409, 410), "The password of this DSM account has expired. Log in to DSM in a web browser "
                                         "to change it."),
    }

    def __init__(self, code: int) -> None:
        super().__init__(self.TEXTS.get(code, f"Logging in to DSM failed (error {code})."))


class APIError(DSMError):
    def __init__(self, name: str, method: str, code: int) -> None:
        self.code = code
        if code == 102:
            text = str(DriveMissing())
        elif code in (105, 115, 160, 1002):
            text = ("This account isn’t allowed to share this item with Synology Drive. Sharing needs the Manager "
                    "permission on it, and public links must be allowed in the Synology Drive Admin Console.")
        elif self.unknown_item:
            text = ("Synology Drive doesn’t know this item. Its shared folder must be turned on as a team folder in "
                    "the Synology Drive Admin Console. New items can take a moment to appear.")
        else:
            text = f"Synology Drive reported error {code} ({name.replace('SYNO.', '')} {method})."
        super().__init__(text)

    @property
    def session_ended(self) -> bool:
        """(Or the VPN gave this computer a new address.) Logging in again fixes it."""
        return self.code in (106, 107, 119, 150)

    @property
    def unknown_item(self) -> bool:
        """It has to be set up in DSM."""
        return self.code in (1000, 1003, 1036)


class _NameRefused(Exception):
    pass


# ---------------------------------------------------------------- the client

class _SameServerRedirects(urllib.request.HTTPRedirectHandler):
    """Never lets a redirect take a request to another server or from https to http."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        old, new = urllib.parse.urlsplit(req.full_url), urllib.parse.urlsplit(newurl)
        if req.get_method() != "GET" or new.hostname != old.hostname or new.scheme not in ("http", "https") \
                or (old.scheme == "https" and new.scheme != "https"):
            return None
        return super().redirect_request(req, fp, code, msg, headers, newurl)


class DSMClient:
    def __init__(self, base: str, allow_self_signed: bool) -> None:
        self.base = base.rstrip("/")            # changes only if DSM forwards http to https
        context = ssl.create_default_context()
        if allow_self_signed:
            context.check_hostname = False
            context.verify_mode = ssl.CERT_NONE
        self._opener = urllib.request.build_opener(_SameServerRedirects(), urllib.request.HTTPSHandler(context=context))
        self._apis: dict[str, dict] | None = None
        self._sid = self._token = None

    @property
    def is_logged_in(self) -> bool:
        return self._sid is not None

    def discover(self) -> bool:
        """Asks which APIs the server has; this needs no login. Raises NotSynology if something else
        answered. Returns whether Synology Drive is there."""
        query = urllib.parse.urlencode({
            "api": "SYNO.API.Info", "version": 1, "method": "query",
            "query": ",".join((AUTH_API, DRIVE_API, FILES_API, SHARES_API, MD5_API))})
        status, body, url = self._send(urllib.request.Request(f"{self.base}/webapi/entry.cgi?{query}"))
        data = _object(body).get("data")
        if status != 200 or not isinstance(data, dict) or not isinstance(data.get(AUTH_API), dict):
            raise NotSynology()
        # DSM may forward http to https: from here on, use the address that answered.
        final = url.split("?")[0]
        if final.endswith("/webapi/entry.cgi"):
            self.base = final[:-len("/webapi/entry.cgi")]
        self._apis = {k: v for k, v in data.items() if isinstance(v, dict) and isinstance(v.get("path"), str)}
        return DRIVE_API in self._apis

    def login(self, user: str, password: str, code: str | None = None, device_id: str | None = None) -> str | None:
        """With a 2-factor `code`, DSM also returns an ID for this device; passing it next time makes the
        code unnecessary."""
        if self._apis is None:
            self.discover()
        auth = self._apis.get(AUTH_API)
        if auth is None:
            raise NotSynology()
        p = {"account": user, "passwd": password, "session": "SynologyDrive", "format": "sid",
             "enable_syno_token": "yes"}
        if code:
            p.update(otp_code=code, enable_device_token="yes", device_name="nasse-browser")
        elif device_id:
            p.update(device_id=device_id, device_name="nasse-browser")
        self._sid = self._token = None
        try:
            r = self._post(auth["path"], AUTH_API, min(6, _int(auth.get("maxVersion"), 1)), "login", p)
        except APIError as e:
            if e.code == 403:
                raise CodeNeeded(False) from None
            if e.code == 404:
                raise CodeNeeded(code is not None) from None      # else: DSM forgot this device
            raise LoginError(e.code) from None
        if not isinstance(r.get("sid"), str) or not r["sid"]:
            raise DSMError("DSM’s answer to the login wasn’t understood.")
        self._token = r.get("synotoken") if isinstance(r.get("synotoken"), str) else None
        self._sid = r["sid"]
        return (r.get("did") or r.get("device_id")) if code else None

    # ------------------------------------------------------------ public links

    def public_link(self, path: str) -> DriveLink | None:
        """None if the item doesn't have one."""
        try:
            return self._link(self._drive("get", {"path": path}))
        except APIError as e:
            if e.code == 1036:              # "sharing link not created"
                return None
            raise

    def create_public_link(self, path: str) -> DriveLink:
        """People who have it can view and download the item."""
        link = self._link(self._drive("create", {"path": path}))
        if link is None:
            raise DSMError("Synology Drive didn’t return a link.")
        return link

    def remove_public_link(self, link: DriveLink, path: str) -> None:
        self._drive("delete", {"path": path, "sharing_link": link.id})

    def shared_items(self) -> dict[str, bool]:
        """Everything this account has shared ("Shared with others" in Synology Drive), by Drive path. The
        value tells whether it has a public link; if not, it's shared with certain people only."""
        size, out = 500, {}
        for page in range(20):              # more than enough; and never an endless loop
            items = self._drive("shared_with_others", {"offset": page * size, "limit": size}, FILES_API, 11).get("items")
            if not isinstance(items, list):
                raise DSMError("Synology Drive’s list of shared items wasn’t understood.")
            for item in items:
                if isinstance(item, dict) and item.get("display_path"):
                    out[str(item["display_path"])] = bool(item.get("adv_shared"))
            if len(items) < size:
                break
        return out

    def storage(self) -> Storage | None:
        """Used and total bytes of the volumes that hold the shared folders this account sees."""
        if SHARES_API not in (self._apis or {}):
            return None
        api = self._apis[SHARES_API]
        r = self._post(api["path"], SHARES_API, min(2, _int(api.get("maxVersion"), 1)), "list_share",
                       {"additional": '["real_path","volume_status"]'})
        volumes = {}                        # several shared folders can be on the same volume
        for share in r.get("shares") or []:
            more = share.get("additional") or {}
            v = more.get("volume_status") or {}
            free, total = _int(v.get("freespace"), -1), _int(v.get("totalspace"), 0)
            if total > 0 and 0 <= free <= total:
                name = next((p for p in str(more.get("real_path") or "").split("/") if p), str(total))
                volumes[name] = (total - free, total)
        if not volumes:
            return None
        return Storage(sum(u for u, _ in volumes.values()), sum(t for _, t in volumes.values()))

    # ------------------------------------------------------------ checksums

    def md5(self, path: str, cancel: Cancel) -> str:
        """The MD5 checksum of a file, which the NAS calculates itself. `path` starts with a shared folder."""
        if MD5_API not in (self._apis or {}):
            raise DSMError("File Station isn’t available on this NAS.")
        # "ä" can be one character or two (a + ¨). A file that was there before keeps its own way, and
        # File Station can refuse the one with two ("illegal name").
        refused = False
        for name in dict.fromkeys((path, unicodedata.normalize("NFC", path), unicodedata.normalize("NFD", path))):
            try:
                md5 = self._md5_if_found(name, cancel)
                if md5:
                    return md5
            except _NameRefused:
                refused = True
        raise FileError("File Station doesn’t accept the file’s name or path (error 418)." if refused else
                        "File Station can’t find the file.")

    def _md5_if_found(self, path: str, cancel: Cancel) -> str | None:
        try:
            task = self._drive("start", {"file_path": path}, MD5_API, 2).get("taskid")
            if not isinstance(task, str):
                raise DSMError("File Station’s answer wasn’t understood.")
            wait, unanswered = 0.1, 0
            while True:
                if cancel.wait(wait):       # no use for it any more: spare the NAS the work
                    try:
                        self._drive("stop", {"taskid": task}, MD5_API, 2)
                    except (DSMError, NoAnswer):
                        pass
                    raise Stopped()
                wait = min(2, wait * 1.5)
                try:
                    r = self._drive("status", {"taskid": task}, MD5_API, 2)
                except NoAnswer:
                    unanswered += 1         # a large file takes minutes: don't start over right away
                    if unanswered > 2:
                        raise
                    continue
                unanswered = 0
                if r.get("finished"):
                    if not r.get("md5"):
                        raise FileError("File Station didn’t return a checksum.")
                    return str(r["md5"]).lower()
        except APIError as e:
            if e.session_ended:
                raise                       # log in again
            if 102 <= e.code <= 105:
                raise DSMError("This account isn’t allowed to use File Station.") from None
            if e.code == 407:
                raise FileError("This account isn’t allowed to read the file in File Station.") from None
            if e.code == 408:
                return None
            if e.code == 418:
                raise _NameRefused() from None
            raise FileError(f"File Station reported error {e.code}.") from None

    # ------------------------------------------------------------ requests

    def _link(self, r: dict) -> DriveLink | None:
        link_id = r.get("sharing_link") or ""
        url = r.get("url") or (f"{self.base}/d/s/{urllib.parse.quote(str(link_id))}" if link_id else "")
        if not url:
            return None
        due = r.get("due_date")
        due = due if isinstance(due, (int, float)) else 0
        return DriveLink(str(link_id), str(url), str(r.get("role") or ""), bool(r.get("protect_password")),
                         datetime.fromtimestamp(due, timezone.utc) if due > 0 else None)

    def _drive(self, method: str, params: dict, name: str = DRIVE_API, version: int = 1) -> dict:
        """`version` is the newest one to use."""
        api = (self._apis or {}).get(name)
        if api is None:
            raise DriveMissing()
        as_json = api.get("requestFormat") == "JSON"       # it wants its texts as JSON strings (in quotes)
        p = {k: json.dumps(v, ensure_ascii=False) if as_json and isinstance(v, str) else str(v) for k, v in params.items()}
        return self._post(api["path"], name, min(version, _int(api.get("maxVersion"), 1)), method, p)

    def _post(self, path: str, api: str, version: int, method: str, params: dict) -> dict:
        """Everything goes in the body, so the password and session never end up in a server's URL log."""
        body = urllib.parse.urlencode({**params, "api": api, "version": version, "method": method},
                                      quote_via=urllib.parse.quote, errors="surrogateescape")
        req = urllib.request.Request(f"{self.base}/webapi/{path}", data=body.encode(), method="POST", headers={
            "Content-Type": "application/x-www-form-urlencoded; charset=utf-8"})
        # Not as the documented "_sid" parameter: APIs that take JSON (Drive's do) try to read that as
        # JSON too, and then don't find the session (error 119).
        if self._sid:
            req.add_header("Cookie", f"id={self._sid}")
        if self._token:
            req.add_header("X-SYNO-TOKEN", self._token)
        status, answer, _ = self._send(req)
        r = _object(answer)
        if not isinstance(r.get("success"), bool):
            raise DSMError(f"DSM gave an unexpected answer (HTTP {status}).")
        if not r["success"]:
            error = r.get("error")
            raise APIError(api, method, _int(error.get("code"), 100) if isinstance(error, dict) else 100)
        return r["data"] if isinstance(r.get("data"), dict) else {}

    def _send(self, req: urllib.request.Request) -> tuple[int, bytes, str]:
        try:
            try:
                with self._opener.open(req, timeout=TIMEOUT) as r:
                    return r.status, r.read(), r.url
            except urllib.error.HTTPError as e:
                with e:
                    return e.code, e.read(), e.url or req.full_url
        except (OSError, http.client.HTTPException) as e:
            reason = getattr(e, "reason", None) or e
            text = "It doesn’t answer." if isinstance(reason, TimeoutError) else str(reason) or type(e).__name__
            raise NoAnswer(text) from e


def _object(body: bytes) -> dict:
    try:
        r = json.loads(body)
    except ValueError:
        return {}
    return r if isinstance(r, dict) else {}


def _int(v, default: int) -> int:
    try:
        return int(v)
    except (TypeError, ValueError):
        return default


# ---------------------------------------------------------------- addresses and paths

def address_url(text: str, scheme: str = "https", dsm_ports: bool = False) -> str | None:
    """"nas.example.com", "https://192.168.1.10:5001/"… as a URL. Without a scheme: `scheme`; without a port:
    DSM's own port, if `dsm_ports`."""
    s = (text or "").strip()
    if not s:
        return None
    if "://" not in s:
        s = f"{scheme}://{s}"
    try:
        u = urllib.parse.urlsplit(s)
        host, port = u.hostname, u.port
    except ValueError:
        return None
    if u.scheme not in ("http", "https") or not host or re.search(r"\s", host):
        return None
    path = u.path.rstrip("/")
    if dsm_ports and port is None and not path:
        port = 5001 if u.scheme == "https" else 5000
    return f"{u.scheme}://{f'[{host}]' if ':' in host else host}{f':{port}' if port else ''}{path}"


def public_url(link: str, address: str | None) -> str:
    """The link with the NAS's public address in place of the one DSM put in it (over a VPN that can be
    the NAS's private address)."""
    if not address:
        return link
    a, u = urllib.parse.urlsplit(address), urllib.parse.urlsplit(link)
    if not u.netloc:
        return link
    path = u.path if not a.path or u.path.startswith(a.path + "/") else a.path + u.path
    return urllib.parse.urlunsplit((a.scheme, a.netloc, path, u.query, u.fragment))


_SHARED = ipaddress.ip_network("100.64.0.0/10")


def is_private_host(host: str) -> bool:
    """True if the address only works inside a local network or VPN."""
    h = host.lower().strip("[]")
    try:
        ip = ipaddress.ip_address(h.split("%")[0])
    except ValueError:
        return "." not in h or h.endswith((".local", ".lan", ".home", ".internal", ".home.arpa"))
    return ip.is_private or ip.is_loopback or ip.is_link_local or (ip.version == 4 and ip in _SHARED)


def drive_path(path: str, user: str) -> str | None:
    """Where Synology Drive keeps a file that WebDAV shows at `path` (which starts at the server's root):
    the Drive folder in the user's home is "/mydrive", other shared folders are team folders. None if
    Drive can't have it (the rest of the home folders)."""
    parts = [p for p in path.split("/") if p]
    if not parts:
        return None
    share = parts[0].lower()
    if share == "home":
        parts = parts[1:]
    elif share == "homes":
        if len(parts) < 2 or parts[1].casefold() != user.casefold():
            return None
        parts = parts[2:]
    else:
        return "/team-folders/" + "/".join(parts)
    if len(parts) < 2 or parts[0].lower() != "drive":
        return None
    return "/mydrive/" + "/".join(parts[1:])


def with_public_address(link: DriveLink, address: str | None) -> DriveLink:
    return replace(link, url=public_url(link.url, address))
