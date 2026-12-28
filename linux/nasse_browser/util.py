"""Shared helpers: paths, formatting, remote paths, name filter, background work."""
from __future__ import annotations

import fnmatch
import os
import re
import sys
import urllib.parse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from pathlib import Path

from PySide6.QtCore import QLocale, QObject, Qt, QUrl, Signal
from PySide6.QtGui import QDesktopServices

APP_NAME = "nasse-browser"


# ---------------------------------------------------------------- XDG paths

def _xdg(var: str, default: str) -> Path:
    return Path(os.environ.get(var) or os.path.expanduser(default)) / APP_NAME


CONFIG_DIR = _xdg("XDG_CONFIG_HOME", "~/.config")
STATE_DIR = _xdg("XDG_STATE_HOME", "~/.local/state")
CACHE_DIR = _xdg("XDG_CACHE_HOME", "~/.cache")
RESOURCES = Path(__file__).resolve().parent / "resources"


# ---------------------------------------------------------------- background work

class _Invoker(QObject):
    """Runs callables on the thread it lives on (the GUI thread)."""
    call = Signal(object)

    def __init__(self) -> None:
        super().__init__()
        self.call.connect(self._run, Qt.QueuedConnection)

    @staticmethod
    def _run(fn) -> None:
        fn()


_invoker: _Invoker | None = None
_pool = ThreadPoolExecutor(max_workers=24, thread_name_prefix="nasse")


def init_main_thread() -> None:
    """Call once, on the GUI thread, after QApplication exists."""
    global _invoker
    _invoker = _Invoker()


def on_main(fn) -> None:
    """Run `fn` on the GUI thread (safe to call from any thread)."""
    if _invoker is not None:
        _invoker.call.emit(fn)


def run_async(fn, on_done=None, on_error=None) -> None:
    """Run blocking `fn` in a worker thread; deliver its result or error on the GUI thread."""

    def task():
        try:
            result = fn()
        except Exception as e:  # noqa: BLE001 - handed to the caller
            if on_error is not None:
                on_main(lambda err=e: on_error(err))   # `e` is unbound once the except block ends
            return
        if on_done is not None:
            on_main(lambda: on_done(result))

    _pool.submit(task)


def with_port(url: str, port: int) -> str:
    """The same http://host:port/… URL with another port."""
    scheme, rest = url.split("://", 1)
    address, _, path = rest.partition("/")
    return f"{scheme}://{address.rsplit(':', 1)[0]}:{port}/{path}"


# ---------------------------------------------------------------- formatting

def fmt_bytes(n: int) -> str:
    """Finder/Nautilus style (1000-based), e.g. 12.3 MB."""
    if n < 0:
        return "--"
    units = ["bytes", "KB", "MB", "GB", "TB", "PB"]
    v = float(n)
    i = 0
    while v >= 1000 and i < len(units) - 1:
        v /= 1000
        i += 1
    if i == 0:
        return f"{int(v)} {'byte' if n == 1 else 'bytes'}"
    return f"{QLocale().toString(v, 'f', 1)} {units[i]}"


def fmt_bytes_fixed(n: int) -> str:
    """Always two decimals, so numbers don't jump around: 0.00 B, 12.30 MB."""
    units = ["B", "KB", "MB", "GB", "TB", "PB"]
    v = float(max(0, n))
    i = 0
    while v >= 999.995 and i < len(units) - 1:  # 999.995 would round to "1000.00"
        v /= 1000
        i += 1
    return f"{QLocale().toString(v, 'f', 2)} {units[i]}"


def fmt_speed_fixed(bps: float) -> str:
    return fmt_bytes_fixed(int(bps)) + "/s"


def fmt_duration_fixed(seconds: float) -> str:
    s = max(0.0, seconds)
    loc = QLocale()
    if s < 60:
        return f"{loc.toString(s, 'f', 2)} s"
    if s < 3600:
        return f"{loc.toString(s / 60, 'f', 2)} min"
    return f"{loc.toString(s / 3600, 'f', 2)} h"


def fmt_date(d: datetime | None) -> str:
    if d is None:
        return "--"
    local = d.astimezone()
    today = datetime.now().astimezone().date()
    time = local.strftime("%H:%M")
    if local.date() == today:
        return f"Today, {time}"
    if (today - local.date()).days == 1:
        return f"Yesterday, {time}"
    return QLocale().toString(local.date(), QLocale.ShortFormat) + f", {time}"


_frac = re.compile(r"\.\d+")


def parse_rfc3339(s: str | None) -> datetime | None:
    """rclone timestamps, sometimes with nanoseconds: 2026-12-22T12:03:48.123456789+02:00."""
    if not s:
        return None
    try:
        t = _frac.sub("", s).replace("Z", "+00:00")
        return datetime.fromisoformat(t)
    except ValueError:
        return None


# ---------------------------------------------------------------- remote paths
# Paths are relative to the WebDAV root, no leading/trailing slash; "" is the root.

REMOTE = "nas"


def rfs(path: str = "") -> str:
    return f"{REMOTE}:{path}"


def rjoin(directory: str, name: str) -> str:
    return name if not directory else f"{directory}/{name}"


def rparent(path: str) -> str:
    return path.rsplit("/", 1)[0] if "/" in path else ""


def rname(path: str) -> str:
    return path.rsplit("/", 1)[-1]


def rdisplay(path: str) -> str:
    return "/" + path


def rwithin(path: str, ancestor: str) -> bool:
    return ancestor == "" or path == ancestor or path.startswith(ancestor + "/")


def url_encode_path(path: str) -> str:
    return "/".join(urllib.parse.quote(part, safe="") for part in path.split("/"))


# ---------------------------------------------------------------- hidden names

DEFAULT_HIDE_PATTERNS = ".*, #*"


def parse_patterns(text: str) -> list[str]:
    return [p.strip() for p in text.split(",") if p.strip()]


def name_hidden(name: str, patterns: list[str]) -> bool:
    low = name.lower()
    return any(fnmatch.fnmatchcase(low, p.lower()) for p in patterns)


# ---------------------------------------------------------------- local files

def unique_path(directory: Path, name: str) -> Path:
    """dir/name, or dir/name (2).ext … if it exists (like browsers do)."""
    candidate = directory / name
    if not candidate.exists():
        return candidate
    stem, dot, ext = name.rpartition(".")
    if not dot or not stem:
        stem, ext = name, ""
    n = 2
    while True:
        new = f"{stem} ({n}).{ext}" if ext else f"{stem} ({n})"
        candidate = directory / new
        if not candidate.exists():
            return candidate
        n += 1


def reveal_in_file_manager(path: Path) -> None:
    """Show a file selected in the file manager (freedesktop FileManager1), else open its folder."""
    import subprocess
    if sys.platform == "darwin":
        subprocess.Popen(["open", "-R", str(path)])
        return
    uri = QUrl.fromLocalFile(str(path)).toString()
    try:
        r = subprocess.run(
            ["gdbus", "call", "--session", "--dest", "org.freedesktop.FileManager1",
             "--object-path", "/org/freedesktop/FileManager1",
             "--method", "org.freedesktop.FileManager1.ShowItems", f"['{uri}']", ""],
            capture_output=True, timeout=5)
        if r.returncode == 0:
            return
    except (OSError, subprocess.SubprocessError):
        pass
    QDesktopServices.openUrl(QUrl.fromLocalFile(str(path.parent)))


def now_utc() -> datetime:
    return datetime.now(timezone.utc)
