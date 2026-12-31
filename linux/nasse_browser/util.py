"""Shared helpers: paths, formatting, remote paths, name filter, background work."""
from __future__ import annotations

import fnmatch
import os
import re
import sys
import threading
import unicodedata
import urllib.parse
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from pathlib import Path

from PySide6.QtCore import QLocale, QObject, Qt, QUrl, Signal
from PySide6.QtGui import QDesktopServices
from PySide6.QtWidgets import QFileDialog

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


def run_thread(fn, on_done=None, on_error=None) -> None:
    """Like run_async, but in a thread of its own that never holds up quitting. For work that can take
    minutes, or that waits for a server that may not answer."""

    def task():
        try:
            result = fn()
        except Exception as e:  # noqa: BLE001 - handed to the caller
            if on_error is not None:
                on_main(lambda err=e: on_error(err))
            return
        if on_done is not None:
            on_main(lambda: on_done(result))

    threading.Thread(target=task, daemon=True, name="nasse-work").start()


class Cancel:
    """Tells background work to stop. Work started with a child stops with its parent."""

    def __init__(self, parent: "Cancel | None" = None) -> None:
        self._event = threading.Event()
        self._children: list[Cancel] = []
        if parent is not None:
            parent._children.append(self)
            if parent.is_set():
                self.set()

    def set(self) -> None:
        self._event.set()
        for c in list(self._children):
            c.set()

    def is_set(self) -> bool:
        return self._event.is_set()

    def wait(self, seconds: float) -> bool:
        return self._event.wait(seconds)


def in_parallel(items, count: int, work, handle, stop) -> None:
    """Runs work(item) for each item, `count` at a time, and handle(item, result) here as they finish.
    No more are started once stop() is true."""
    import queue
    results: queue.Queue = queue.Queue()
    left = iter(items)
    running = 0

    def start() -> bool:
        if stop():
            return False
        item = next(left, None)
        if item is None:
            return False

        def run():
            try:
                results.put((item, work(item), None))
            except Exception as e:  # noqa: BLE001 - raised again below
                results.put((item, None, e))

        threading.Thread(target=run, daemon=True, name="nasse-parallel").start()
        return True

    for _ in range(count):
        running += start()
    while running:
        item, result, error = results.get()
        running -= 1
        if error is not None:
            raise error
        handle(item, result)
        running += start()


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


def fmt_duration(seconds: float) -> str:
    """For estimates: "12 s", "3 min 5 s", "1 h 20 min"."""
    s = max(0, int(seconds))
    if s < 60:
        return f"{s} s"
    if s < 3600:
        return f"{s // 60} min {s % 60} s"
    return f"{s // 3600} h {s % 3600 // 60} min"


def fmt_count(n: int, what: str = "") -> str:
    """"1,234", or "1,234 files" with `what` = "file"."""
    number = QLocale().toString(n)
    return f"{number} {what}{'' if n == 1 else 's'}" if what else number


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


def nfc(s: str) -> str:
    """"ä" can be stored as one character or as two (a + ¨), which look the same. Names are compared in
    this form."""
    return s if s.isascii() else unicodedata.normalize("NFC", s)


def has_lookalike(name: str, names: list[str]) -> bool:
    return any(n != name and nfc(n) == nfc(name) for n in names)


def new_name(name: str, names: list[str]) -> str:
    """How a new item's name is written on the server: in the standard way, as Windows, Linux and Synology's apps do.
    `names`: all that are copied at once. If two of them look the same, they stay two."""
    return name if has_lookalike(name, names) else nfc(name)


def url_encode_path(path: str) -> str:
    return "/".join(urllib.parse.quote(part, safe="") for part in path.split("/"))


# ---------------------------------------------------------------- hidden names

DEFAULT_HIDE_PATTERNS = ".*, #*"


def parse_patterns(text: str) -> list[str]:
    return [p.strip() for p in text.split(",") if p.strip()]


def name_hidden(name: str, patterns: list[str]) -> bool:
    low = name.lower()
    return any(fnmatch.fnmatchcase(low, p.lower()) for p in patterns)


class HiddenItems:
    """What the browser and Deep Search leave out: names matching the patterns, and folders hidden with
    the context menu."""

    def __init__(self, patterns: list[str] = (), folders: set[str] = frozenset()) -> None:
        self.patterns, self.folders = list(patterns), set(folders)

    def __eq__(self, other) -> bool:
        return isinstance(other, HiddenItems) and (self.patterns, self.folders) == (other.patterns, other.folders)

    def contains(self, name: str, path: str, is_dir: bool) -> bool:
        return (is_dir and path in self.folders) or (bool(self.patterns) and name_hidden(name, self.patterns))


# ---------------------------------------------------------------- local files

def tilde(p) -> str:
    """"~/Downloads/x" for a path in the home folder."""
    home, s = str(Path.home()), str(p)
    return "~" + s[len(home):] if s == home or s.startswith(home + "/") else s


def write_private(path: Path, data: bytes) -> None:
    """Writes a file that only this user can read, all of it or nothing."""
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        os.replace(temp, path)
    except OSError:
        temp.unlink(missing_ok=True)
        raise



def link_options(settings) -> QFileDialog.Options:
    """For choosing files: by itself, the dialog follows symbolic links."""
    return QFileDialog.Options() if settings.get("follow_links") else QFileDialog.DontResolveSymlinks


def unique_path(directory: Path, name: str, taken=lambda path: False) -> Path:
    """dir/name, or dir/name (2).ext … if it exists (like browsers do). `taken`: whether it will exist soon."""
    candidate = directory / name
    if not candidate.exists() and not taken(candidate):
        return candidate
    stem, dot, ext = name.rpartition(".")
    if not dot or not stem:
        stem, ext = name, ""
    n = 2
    while True:
        new = f"{stem} ({n}).{ext}" if ext else f"{stem} ({n})"
        candidate = directory / new
        if not candidate.exists() and not taken(candidate):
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
