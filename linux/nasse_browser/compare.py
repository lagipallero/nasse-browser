"""Compare & Verify: compares a file or folder on the server with one on this computer (names, sizes, contents by
MD5, modified dates), and copies what is missing or different. Nothing is ever deleted."""
from __future__ import annotations

import os
import re
import time
import uuid
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path

from PySide6.QtCore import QObject, QTimer, Signal

from . import applog
from .checks import (BOTH, LOCAL, OFFLINE, SERVER, UNAVAILABLE, UNKNOWN, Checksums, Copies, Place, Progress, local_copies)
from .connection import Connection, describe
from .copyplan import CopyPlan, Part, ignores_case
from .dsm import Stopped
from .rclone import RcError
from .settings import Settings
from .transfers import CANCELLED, DOWNLOAD, FAILED, UPLOAD, Transfer, TransferManager
from .util import (CACHE_DIR, Cancel, fmt_bytes, fmt_count, fmt_date, in_parallel, nfc, on_main, parse_rfc3339, rdisplay,
                   rfs, rjoin, rname, rparent, run_thread, rwithin, tilde)

LISTS = CACHE_DIR / "lists"             # which files to copy, for rclone; emptied when the app starts
# Kinds of differences, in the order they are listed.
CONTENTS, SIZE, KIND, ONLY_SERVER, ONLY_LOCAL, NOT_COMPARED = range(6)
# What the buttons copy.
TO_SERVER, SYNC_BOTH, TO_LOCAL = "server", "both", "local"
WAITING, LISTING, COMPARING, DONE, PROBLEM = "waiting", "listing", "comparing", "done", "problem"
# What a file takes besides reading it (requests to the server), as if it were that much larger.
EXTRA = 6_000_000.0


def natural_key(s: str) -> list:
    return [(0, int(p), "") if p.isdigit() else (1, 0, p.casefold()) for p in re.split(r"([0-9]+)", s) if p]


@dataclass(frozen=True)
class Item:
    is_dir: bool
    size: int
    modified: float | None
    path: str                   # as it's written there; for the server from the server's root


@dataclass(frozen=True)
class Difference:
    kind: int
    path: str                   # inside the compared folder
    is_dir: bool
    detail: str


@dataclass
class Report:
    names: bool = True          # what was compared
    sizes: bool = True
    contents: bool = True
    compared_dates: bool = True
    differences: list[Difference] = field(default_factory=list)
    # (path, on the server, here). These don't make the items different: most servers set the date when a file is
    # uploaded.
    dates: list[tuple[str, float, float]] = field(default_factory=list)
    name_differs: bool = False      # the items themselves have different names
    files: int = 0                  # files that are on both sides
    bytes: int = 0
    no_checksums: str = ""          # why the contents weren't compared
    links: set[str] = field(default_factory=set)        # symbolic links here, which aren't followed
    server_md5: str = ""            # of a single file
    local_md5: str = ""
    on_server: dict[str, Item] = field(default_factory=dict)        # everything, by the path inside the folder
    on_local: dict[str, Item] = field(default_factory=dict)         # ("" is a compared file itself)
    unreadable: set[str] = field(default_factory=set)
    ignores_case: bool = False      # this computer's disk takes "Photo.JPG" and "photo.jpg" for the same file

    @property
    def really_different(self) -> int:
        return sum(1 for d in self.differences if d.kind != NOT_COMPARED)

    @property
    def verdict(self) -> str:
        if self.name_differs or self.really_different:
            return "different"
        nothing = "" in self.on_local and not (self.names or self.sizes or self.contents)
        return "unsure" if self.no_checksums or self.differences or nothing else "same"


# ===================================================================== what would be copied

class UpdatePlan:
    """What "All to server", "Sync Both" or "All to local" would copy."""
    TITLES = {TO_SERVER: "All to server", SYNC_BOTH: "Sync Both", TO_LOCAL: "All to local"}

    def __init__(self, direction: str, report: Report) -> None:
        self.direction = direction
        # Files and folders by their path inside the compared folder.
        self.uploads: list[str] = []
        self.downloads: list[str] = []
        # Folders without files in them, which copying files doesn't create.
        self.folders_on_server: list[str] = []
        self.folders_on_local: list[str] = []
        self.replaced_on_server: list[str] = []
        self.replaced_on_local: list[str] = []
        self.skipped = 0
        self.bytes = 0
        self.touched: set[str] = set()      # everything that is copied, and the folders it's in
        self.item: str | None = None        # only this difference: a file, or a folder with all that's in it
        # Files of the same size may differ, but it couldn't be told.
        self.contents_unknown = bool(report.no_checksums or not report.contents) and report.files > 0
        server, local = report.on_server, report.on_local

        def blocked(key: str) -> bool:
            """In a place that's a file on one side and a folder on the other, or that couldn't be read: counted
            already."""
            while True:
                if key in report.unreadable or (key in server and key in local and server[key].is_dir != local[key].is_dir):
                    return True
                if not key:
                    return False
                key = rparent(key)

        for d in report.differences:
            if d.kind in (KIND, NOT_COMPARED):
                self.skipped += 1
            elif d.kind in (CONTENTS, SIZE):
                a, b = server[d.path].modified, local[d.path].modified
                # The newer one wins. If the dates don't tell, neither does.
                if _unlistable(d.path) or blocked(d.path) or \
                        (direction == SYNC_BOTH and (a is None or b is None or abs(a - b) <= 2)):
                    self.skipped += 1
                elif direction == TO_SERVER or (direction == SYNC_BOTH and b > a):
                    self.uploads.append(d.path)
                    self.replaced_on_server.append(d.path)
                else:
                    self.downloads.append(d.path)
                    self.replaced_on_local.append(d.path)

        # On such a disk, don't overwrite "photo.jpg" with "Photo.JPG", and don't look for a folder "Data" where there's
        # a file or link "data".
        links = {k.casefold() for k in report.links}
        taken = {k.casefold() for k in local} | links
        not_folders = {k.casefold() for k, i in local.items() if not i.is_dir} | links

        def can_add(key: str) -> bool:
            if not report.ignores_case:
                return True
            k = key.casefold()
            if k in taken or any(p in not_folders for p in _parents(k)):
                return False
            taken.add(k)
            return True

        def missing(items: dict[str, Item], other: dict[str, Item]) -> tuple[list[str], list[str]]:
            files, folders = [], []
            for key in sorted(items):
                if key in other or blocked(key):
                    continue
                if _unlistable(key) or (other is local and not can_add(key)):
                    self.skipped += 1
                else:
                    (folders if items[key].is_dir else files).append(key)
            filled = {p for f in files for p in _parents(f)}
            return files, [f for f in folders if f not in filled]

        if direction != TO_LOCAL:
            files, self.folders_on_server = missing(local, server)
            self.uploads += files
        if direction != TO_SERVER:
            files, self.folders_on_local = missing(server, local)
            self.downloads += files
        self._add_up(report)

    @property
    def files(self) -> int:
        return len(self.uploads) + len(self.downloads)

    @property
    def is_empty(self) -> bool:
        return not (self.files or self.folders_on_server or self.folders_on_local)

    @property
    def changes_server(self) -> bool:
        return bool(self.uploads or self.folders_on_server)

    def only(self, path: str, report: Report) -> "UpdatePlan":
        """The part of the plan for one difference."""
        p = UpdatePlan.__new__(UpdatePlan)
        p.__dict__.update(self.__dict__)
        for name in ("uploads", "downloads", "folders_on_server", "folders_on_local", "replaced_on_server",
                     "replaced_on_local"):
            setattr(p, name, [k for k in getattr(self, name) if rwithin(k, path)])
        p.item, p.skipped, p.contents_unknown = path, 0, False
        p._add_up(report)
        return p

    def _add_up(self, report: Report) -> None:
        self.bytes = sum(report.on_local[k].size for k in self.uploads) + sum(report.on_server[k].size for k in self.downloads)
        self.touched = set()
        for key in self.uploads + self.downloads + self.folders_on_server + self.folders_on_local:
            self.touched.update((key, *_parents(key), ""))

    @property
    def question(self) -> str:
        if self.item is not None:
            place = "on the server" if self.direction == TO_SERVER else "on this computer"
            return f"Replace “{rname(self.item)}” {place}?"
        return {TO_SERVER: "Update the server from this computer?", SYNC_BOTH: "Sync the server and this computer?",
                TO_LOCAL: "Update this computer from the server?"}[self.direction]

    def explanation(self, name: str) -> str:
        """`name`: of a compared file."""
        def names(keys: list[str]) -> str:
            shown = ", ".join(f"“{k or name}”" for k in keys[:3])
            return f"{shown} and {fmt_count(len(keys) - 3)} more" if len(keys) > 3 else shown

        lines = []
        if self.uploads:
            lines.append(f"Copies {fmt_count(len(self.uploads), 'file')} to the server.")
        if self.downloads:
            lines.append(f"Copies {fmt_count(len(self.downloads), 'file')} to this computer.")
        folders = len(self.folders_on_server) + len(self.folders_on_local)
        if folders:
            lines.append(f"Creates {fmt_count(folders, 'empty folder')}.")
        if self.files:
            lines.append(f"In all {fmt_bytes(self.bytes)}.")
        out = [" ".join(lines)]
        for keys, place in ((self.replaced_on_server, "on the server"), (self.replaced_on_local, "on this computer")):
            if keys:
                out.append(f"Replaces {fmt_count(len(keys), 'file')} {place}: {names(keys)}.")
        if self.replaced_on_server or self.replaced_on_local:
            if self.direction == SYNC_BOTH:
                out.append("The newer version is kept. On the server, a file’s date is usually when it was uploaded, so "
                           "check that these are right.")
            out.append("nasse-browser can’t bring replaced versions back.")
        if self.skipped:
            out.append(f"Skips {fmt_count(self.skipped, 'item')} that can’t be copied safely" + (
                " or where the dates don’t tell which one is newer." if self.direction == SYNC_BOTH else "."))
        if self.contents_unknown:
            out.append("Files that are on both sides and look the same aren’t copied: their contents weren’t compared.")
        out.append("Nothing is deleted on either side.")
        return "\n\n".join(out)


def _parents(key: str):
    key = rparent(key)
    while key:
        yield key
        key = rparent(key)


def _unlistable(key: str) -> bool:
    """The list of files for rclone has one on each line: a line break in a name would make it two others."""
    return "\n" in key or "\r" in key


# ===================================================================== listing

def _ignored(name: str) -> bool:
    """What macOS and DSM add to folders by themselves."""
    return name == ".DS_Store" or name.startswith("._") or name == "@eaDir"


def by_key(items: list[Item], root: str) -> tuple[dict[str, Item], set[str]]:
    """By the path inside `root`, and the names that are there in both ways of writing "ä"."""
    out: dict[str, Item] = {}
    twice = set()
    for i in items:
        inside = i.path[len(root) + 1:] if root else i.path
        if any(_ignored(p) for p in inside.split("/")):
            continue
        key = nfc(inside)
        if key in out:
            twice.add(key)
        out[key] = i
    return out, twice


def list_local(path: str, is_dir: bool, cancel: Cancel) -> tuple[dict[str, Item], dict[str, str], set[str]]:
    """Returns the items, what can't be compared (and why), and the symbolic links."""
    items: list[Item] = []
    unreadable: dict[str, str] = {}
    links: set[str] = set()

    def item(p: str, st: os.stat_result, folder: bool) -> Item:
        return Item(folder, 0 if folder else st.st_size, st.st_mtime, p)

    if not is_dir:
        return {"": item(path, os.stat(path), False)}, {}, set()
    stack = [path]
    while stack:
        if cancel.is_set():
            raise Stopped()
        folder = stack.pop()
        inside = folder[len(path) + 1:]
        try:
            entries = list(os.scandir(folder))
        except OSError as e:
            unreadable[nfc(inside)] = f"This computer can’t read the folder: {e.strerror}"
            continue
        for e in entries:
            if _ignored(e.name):
                continue
            try:
                e.name.encode()
            except UnicodeEncodeError:
                shown = rjoin(inside, e.name).encode("utf-8", "replace").decode()
                unreadable[shown] = "Its name on this computer isn’t valid UTF-8."
                continue
            try:
                if e.is_symlink():
                    links.add(nfc(rjoin(inside, e.name)))
                elif e.is_dir() or e.is_file():         # (not sockets and the like)
                    items.append(item(e.path, e.stat(), e.is_dir()))
                    if e.is_dir():
                        stack.append(e.path)
            except OSError:
                continue            # just deleted
    out, twice = by_key(items, path)
    for key in twice:
        unreadable[key] = "This computer has two items with this name. They look the same, but are stored differently."
    return out, unreadable, links


# ===================================================================== the comparison

class Changed(Exception):
    def __str__(self) -> str:
        return "Something changed after the comparison, so it wasn’t copied. This is a new comparison."


@dataclass
class Estimate:
    fraction: float | None      # None as long as it can't be told
    seconds_left: float | None
    local: float                # how far this computer is with a single file (0…1)
    elapsed: float
    file: str                   # being compared. A few are at the same time: the one that began first


class Comparison(QObject):
    changed = Signal()
    finished = Signal()         # everything is being copied: the window can close
    refresh_browser = Signal()

    def __init__(self, path: str, name: str, is_dir: bool, conn: Connection, settings: Settings, tm: TransferManager,
                 checksums: Checksums) -> None:
        super().__init__()
        self.path, self.name, self.is_dir = path, name, is_dir
        self.conn, self.settings, self.tm, self.checksums = conn, settings, tm, checksums
        self.local: str | None = None
        self.state, self.message = WAITING, ""
        self.report = Report()
        self.plans: dict[str, UpdatePlan] = {}
        self.problem = ""       # why what was dropped can't be used, or why nothing was updated
        # Copying single differences in the background, by their path: "copying", "done" or why it failed.
        self.fixes: dict[str, str] = {}
        self._fixing: dict[str, list[Transfer]] = {}
        self._fix_timer = QTimer(self)
        self._fix_timer.setInterval(300)
        self._fix_timer.timeout.connect(self._check_fixes)
        # Files whose contents were compared: not read again after an update, unless they have changed.
        self._known: dict[str, tuple[Item, Item, bool]] = {}
        self._cancel = Cancel()
        self._recheck_cancel = Cancel()
        self._generation = 0            # changes when something else is compared, or the window closes
        self._reset_progress()

    def _reset_progress(self) -> None:
        self.files_done = self.files_total = self.bytes_done = self.bytes_total = 0
        self._reading: dict[str, tuple[int, Progress]] = {}
        self._since = time.monotonic()
        self._last_fraction = 0.0
        self._last_done: tuple[float, float] | None = None      # when a file was last done, and how much was done then

    @property
    def is_running(self) -> bool:
        return self.state in (LISTING, COMPARING)

    @property
    def is_fixing(self) -> bool:
        return "copying" in self.fixes.values()

    def _set(self, state: str, message: str = "") -> None:
        self.state, self.message = state, message
        self.changed.emit()

    def use(self, paths: list[str]) -> bool:
        """False if they can't be compared with the item on the server."""
        what = "folder" if self.is_dir else "file"
        path = os.path.realpath(paths[0]) if len(paths) == 1 else ""
        if not path:
            self.problem = f"Drag only one {what} here."
        elif os.path.islink(paths[0].rstrip("/")) and not self.settings.get("follow_links"):
            self.problem = (f"“{os.path.basename(paths[0].rstrip('/'))}” is a symbolic link. Following them is turned off in "
                            "Settings → Transfers.")
        elif not os.path.exists(path):
            self.problem = f"“{os.path.basename(path)}” can’t be found."
        elif os.path.isdir(path) != self.is_dir:
            self.problem = f"“{os.path.basename(path)}” is a {'file' if self.is_dir else 'folder'}. Drag a {what} here."
        else:
            self.problem = ""
            self.local = path
            self._known = {}
            self.start()
            return True
        self.changed.emit()
        return False

    def start(self) -> None:
        if self.local is None:
            return
        self._cancel.set()
        self._recheck_cancel.set()
        self._generation += 1
        self.fixes, self._fixing = {}, {}
        self._reset_progress()
        self._cancel = cancel = Cancel()
        local = self.local
        what = f"“{rdisplay(self.path)}” with “{local}”"
        applog.log.info(f"Comparing {what}")
        self._set(LISTING)

        def done(report: Report):
            if cancel.is_set():
                return
            self._show(report)
            result = {"same": "the same", "different": "different"}.get(
                report.verdict, "nothing differs, but not everything could be compared")
            unknown = next((d for d in report.differences if d.kind == NOT_COMPARED), None)
            why = report.no_checksums or (unknown and f"“{unknown.path}”: {unknown.detail}")
            applog.log.info(f"Compared {what}: {result}" + (f" ({why})" if why else ""))

        def failed(e: Exception):
            if not cancel.is_set():
                applog.log.warn(f"Can’t compare “{rdisplay(self.path)}”: {e}")
                self._set(PROBLEM, describe(str(e) or type(e).__name__))

        run_thread(lambda: self._compare(local, cancel, quietly=False), done, failed)

    def _show(self, report: Report) -> None:
        self.report = report
        self.plans = {d: UpdatePlan(d, report) for d in UpdatePlan.TITLES}
        self._set(DONE)

    def stop(self) -> None:
        self._cancel.set()
        if self.is_running:
            self._set(WAITING)

    def leave(self) -> None:
        """The window has closed. What is being copied goes on in the Transfers window."""
        self.stop()
        self._recheck_cancel.set()
        self._fix_timer.stop()
        self._generation += 1

    # ---------------------------------------------------------------- updating

    def update(self, plan: UpdatePlan) -> None:
        """Copies everything in the plan as transfers, and closes the window."""
        if self.state != DONE or plan.is_empty or self.is_fixing:
            return
        self._recheck_cancel.set()
        self._cancel = cancel = Cancel()
        self.problem = ""
        local, report = self.local, self.report
        self._set(LISTING)

        def ready(_):
            if not cancel.is_set():
                try:
                    self._copy_all(plan, local, report, quietly=False)
                except OSError as e:            # the lists of files couldn't be saved
                    failed(e)
                    return
                self._set(WAITING)
                self.finished.emit()

        def failed(e: Exception):
            if cancel.is_set():
                return
            if isinstance(e, Changed):
                self.start()
                self.problem = str(e)
                self.changed.emit()
            else:
                self._log_problem(e)
                self._set(PROBLEM, describe(str(e) or type(e).__name__))

        run_thread(lambda: self._prepare(plan, local, report, cancel), ready, failed)

    def fix(self, plan: UpdatePlan) -> None:
        """Copies one difference in the background; the window stays. When nothing is being copied any more,
        everything is compared again to see whether it worked."""
        item = plan.item
        if self.state != DONE or item is None or plan.is_empty or self.fixes.get(item) == "copying":
            return
        self._recheck_cancel.set()
        self.problem = ""
        self.fixes[item] = "copying"
        self.changed.emit()
        generation, local, report = self._generation, self.local, self.report

        def ready(_):
            # (Also if the window has closed meanwhile: this was asked for.)
            try:
                transfers = self._copy_all(plan, local, report, quietly=True)
            except OSError as e:
                failed(e)
                return
            if generation == self._generation:
                self._fixing[item] = transfers
                self._fix_timer.start()

        def failed(e: Exception):
            if generation != self._generation:
                return
            if isinstance(e, Changed):
                self.fixes.pop(item, None)
                self.problem = str(e)
            else:
                self.fixes[item] = describe(str(e) or type(e).__name__)
                self._log_problem(e)
            self._fixed()

        run_thread(lambda: self._prepare(plan, local, report, Cancel()), ready, failed)

    def _check_fixes(self) -> None:
        for item, transfers in list(self._fixing.items()):
            if any(t.active for t in transfers):
                continue
            del self._fixing[item]
            self.fixes[item] = next((t.error for t in transfers if t.status == FAILED), None) or (
                "The copying was stopped." if any(t.status == CANCELLED for t in transfers) else "done")
            self._fixed()
        if not self._fixing:
            self._fix_timer.stop()

    def _fixed(self) -> None:
        self.changed.emit()
        if not self.is_fixing and self.state == DONE:
            self._recheck()

    def _recheck(self) -> None:
        """Compares again without hiding the report. Files that were the same aren't read again."""
        self._recheck_cancel = cancel = Cancel()
        local = self.local

        def done(report: Report):
            if not cancel.is_set() and self.state == DONE:
                self.fixes = {k: v for k, v in self.fixes.items() if v not in ("copying", "done")}
                self._show(report)

        run_thread(lambda: self._compare(local, cancel, quietly=True), done, lambda e: None)

    def _log_problem(self, e: Exception) -> None:
        applog.log.warn(f"Can’t update “{rdisplay(self.path)}” or its copy: {e}")

    def _prepare(self, plan: UpdatePlan, local: str, report: Report, cancel: Cancel) -> None:
        """Before copying (in a background thread): the plan is as old as the comparison, so don't replace anything that
        has changed since. Then makes the empty folders."""
        server, _ = self._list_server()
        here, _, _ = list_local(local, self.is_dir, cancel)
        if any(server.get(k) != report.on_server.get(k) or here.get(k) != report.on_local.get(k)
               for k in plan.uploads + plan.downloads):
            raise Changed()
        if plan.changes_server and self.settings.get("read_only"):
            raise RcError("Read-only mode is on. Turn it off in Settings → Browser first.")
        client = self.conn.client
        for folder in plan.folders_on_server:
            if client is None:
                raise RcError("Not connected to the server.")
            client.call("operations/mkdir", {"fs": rfs(), "remote": rjoin(self.path, self.new_path(
                folder, self.inside(local, here.get(folder)) or folder, self.path, server, True))})
        for folder in plan.folders_on_local:
            os.makedirs(rjoin(local, self.new_path(
                folder, self.inside(self.path, server.get(folder)) or folder, local, here, False)), exist_ok=True)
        if cancel.is_set():
            raise Stopped()
        # (The copies can have the same size and date as what they replace.)
        for key in plan.uploads + plan.downloads:
            self._known.pop(key, None)

    @staticmethod
    def inside(root: str, item: Item | None) -> str | None:
        """An item's path in the compared folder, as it's written there."""
        return None if item is None else item.path[len(root) + 1:] if root else item.path

    @staticmethod
    def new_path(key: str, source: str, root: str, there: dict[str, Item], to_server: bool) -> str:
        """Where an item is copied to, in the compared folder: into the folders as they're written there, or there
        would be a second one that looks the same. What's new is written as in the source, on the server in the
        standard way.
        `there`: what the other side has, in the folder `root`."""
        if not key:
            return ""
        if key in there:
            return Comparison.inside(root, there[key])
        name = nfc(rname(source)) if to_server else rname(source)
        return rjoin(Comparison.new_path(rparent(key), rparent(source), root, there, to_server), name)

    @staticmethod
    def parts(files: list[str], source: tuple[str, dict[str, Item]], dest: tuple[str, dict[str, Item]],
              to_server: bool) -> list[tuple[str, str, set[str]]]:
        """Files that rclone can copy at once: the two folders in the compared ones (usually "", the compared folders
        themselves), and the names as they're written on both sides. A folder that's written differently on the other
        side has to be copied by itself (see CopyPlan)."""
        out: dict[tuple[str, str], set[str]] = {}
        for key in files:
            path = Comparison.inside(source[0], source[1].get(key)) or key
            a, b = path.split("/"), Comparison.new_path(key, path, *dest, to_server).split("/")
            # The deepest folder that's written differently, and not just because new names are standard.
            n = min(len(a), len(b)) - 1
            while n > 0 and (nfc(a[n - 1]) if to_server else a[n - 1]) == b[n - 1]:
                n -= 1
            # (A file that's written differently is only found with both names.)
            out.setdefault(("/".join(a[:n]), "/".join(b[:n])), set()).update(("/".join(a[n:]), "/".join(b[n:])))
        return [(a, b, names) for (a, b), names in sorted(out.items(), key=lambda x: (len(x[0][0]), x[0]), reverse=True)]

    def _copy_all(self, plan: UpdatePlan, local: str, report: Report, quietly: bool) -> list[Transfer]:
        if plan.folders_on_server:
            self.refresh_browser.emit()
        out = []
        for files, to_server in ((plan.uploads, True), (plan.downloads, False)):
            if files:
                out.append(self._copy(files, to_server, local, report, quietly))
        return out

    def _copy(self, files: list[str], to_server: bool, local: str, report: Report, quietly: bool) -> Transfer:
        """Copies as a normal transfer, so it can be seen, stopped and resumed like any other."""
        config = {"IgnoreTimes": True}      # files that differ can have the same size, and then rclone would skip them

        def refresh(_ok):                   # (also if it stops halfway)
            self.refresh_browser.emit()

        if not self.is_dir:
            copies = local_copies(local, self.path, upload=to_server)
            if not to_server:
                return self.tm.start_file_download(self.path, Path(local), copies=copies, quietly=quietly)
            return self.tm.start_job(
                UPLOAD, self.name, False, tilde(local), rdisplay(rparent(self.path)), "operations/copyfile",
                {"srcFs": os.path.dirname(local), "srcRemote": os.path.basename(local), "dstFs": rfs(),
                 "dstRemote": self.path, "_config": config}, on_finish=refresh, copies=copies, quietly=quietly)
        sides = (local, report.on_local), (self.path, report.on_server)
        LISTS.mkdir(parents=True, exist_ok=True, mode=0o700)
        plan = CopyPlan(parts=[], standard_names=to_server)
        for a, b, names in self.parts(files, *(sides if to_server else sides[::-1]), to_server):
            listing = LISTS / f"{uuid.uuid4().hex}.txt"     # exactly these files; stays while the app runs, for Resume
            listing.write_text("\n".join(sorted(names)), encoding="utf-8")
            plan.parts.append(Part(a, b, list=str(listing)))
        source, dest = Place(LOCAL, local), Place(SERVER, self.path)
        if not to_server:
            source, dest = dest, source
        return self.tm.start_job(
            UPLOAD if to_server else DOWNLOAD, self.name, True, source.display,
            rdisplay(rparent(self.path)) if to_server else tilde(local), "sync/copy",
            {"srcFs": local if to_server else rfs(self.path), "dstFs": rfs(self.path) if to_server else local, "_config": config},
            local_path=None if to_server else Path(local), on_finish=refresh if to_server else None,
            copies=Copies(source, dest, frozenset(files)), quietly=quietly, plan=plan)

    # ---------------------------------------------------------------- progress

    def progress(self) -> Estimate:
        """An estimate: the server only tells when it's done with a file, so how far it is comes from its speed with
        earlier files."""
        now, speed = time.monotonic(), self.checksums.server_speed
        elapsed = now - self._since
        total = self.bytes_total + self.files_total * EXTRA
        done = self.bytes_done + self.files_done * EXTRA
        local, first = 0.0, None
        for key, (size, p) in list(self._reading.items()):
            if p.since is None:
                continue
            first = min(first or (p.since, key), (p.since, key))
            if size > 0:
                here = min(1.0, p.bytes / size)
                local = max(local, here)
                if speed:
                    there = (now - p.since) * speed / (size + EXTRA)
                    done += min(0.98, here, there) * (size + EXTRA)     # never complete before it is
        file = self.name if not self.is_dir else first[1] if first else ""
        if total <= 0 or done <= 0:
            return Estimate(None, None, local, elapsed, file)
        self._last_fraction = max(self._last_fraction, min(1.0, done / total))      # never backwards
        left = None
        if self.files_total == 1 and speed:
            left = total / speed - elapsed
        elif self._last_done and elapsed > 2:
            # Files finish several at a time: counts down from the last one instead of jumping about.
            when, amount = self._last_done
            left = (total - amount) / (amount / max(0.1, when - self._since)) - (now - when)
        elif elapsed > 2:
            left = (total - done) / (done / elapsed)
        # (Not above 0: it takes longer than expected, so there's nothing useful to say.)
        return Estimate(self._last_fraction, left if left and left > 0 else None, local, elapsed, file)

    # ---------------------------------------------------------------- comparing (background thread)

    def _list_server(self) -> tuple[dict[str, Item], set[str]]:
        client = self.conn.client
        if client is None or not self.conn.is_connected:
            raise RcError("Not connected to the server.")

        def item(e: dict, path: str) -> Item:
            folder, date = bool(e.get("IsDir")), parse_rfc3339(e.get("ModTime"))
            return Item(folder, 0 if folder else int(e.get("Size") or 0), date.timestamp() if date else None, path)

        if not self.is_dir:
            e = client.call("operations/stat", {"fs": rfs(), "remote": self.path}).get("item")
            if not e:
                raise RcError(f"“{self.name}” isn’t on the server any more.")
            return {"": item(e, self.path)}, set()
        r = client.call("operations/list", {"fs": rfs(), "remote": self.path, "opt": {"recurse": True, "noMimeType": True}})
        return by_key([item(e, e["Path"]) for e in r.get("list") or [] if e.get("Path")], self.path)

    def _compare(self, local: str, cancel: Cancel, quietly: bool) -> Report:
        """`quietly`: without showing how far it is."""
        server, twice = self._list_server()
        here, unreadable, links = list_local(local, self.is_dir, cancel)
        if cancel.is_set():
            raise Stopped()
        # (Links aren't followed, so what the server has there can't be compared.)
        for key in links & server.keys():
            unreadable[key] = "It’s a symbolic link on this computer."
        for key in twice:
            unreadable[key] = "The server has two items with this name. They look the same, but are stored differently."

        st = self.settings
        r = Report(st.get("compare_folder_names" if self.is_dir else "compare_names"), st.get("compare_sizes"),
                   st.get("compare_contents"), st.get("compare_dates"), on_server=server, on_local=here,
                   unreadable=set(unreadable), links=links, ignores_case=self.is_dir and ignores_case(local))
        r.name_differs = r.names and nfc(self.name) != nfc(os.path.basename(local))

        def different_contents(key: str) -> Difference:
            return Difference(CONTENTS, key, False, "same size, but the MD5 checksums differ")

        same: list[tuple[str, Item, Item]] = []
        for key, s in server.items():
            m = here.get(key)
            if m is None or key in unreadable:
                continue
            if s.is_dir != m.is_dir:
                r.differences.append(Difference(KIND, key, False, "folder on the server, file on this computer" if s.is_dir
                                                else "file on the server, folder on this computer"))
                continue
            if s.is_dir:
                continue
            r.files += 1
            r.bytes += m.size
            # (WebDAV has whole seconds, and some disks count in steps of two.)
            if r.compared_dates and s.modified is not None and abs(s.modified - m.modified) > 2:
                r.dates.append((key, s.modified, m.modified))
            if s.size != m.size:
                if r.sizes or r.contents:       # (then the contents differ too, without reading them)
                    exact = fmt_bytes(s.size) == fmt_bytes(m.size)      # the rounded sizes would look the same
                    a, b = (fmt_count(n, "byte") if exact else fmt_bytes(n) for n in (s.size, m.size))
                    r.differences.append(Difference(SIZE if r.sizes else CONTENTS, key, False,
                                                    f"{a} on the server, {b} on this computer"))
            elif not r.contents:
                continue
            elif self.is_dir and key in self._known and self._known[key][:2] == (s, m):
                if not self._known[key][2]:
                    r.differences.append(different_contents(key))
            else:
                same.append((key, s, m))
        r.differences += self._only(ONLY_SERVER, server, here, unreadable)
        r.differences += self._only(ONLY_LOCAL, here, server, unreadable)
        r.differences += [Difference(NOT_COMPARED, key, key not in server or server[key].is_dir, why)
                          for key, why in unreadable.items()]

        # Only files of the same size need a closer look.
        same.sort(key=lambda x: natural_key(x[0]))
        reading = {key: (m.size, Progress()) for key, _, m in same}
        if not quietly:
            def begin():
                if cancel.is_set():
                    return
                self._reset_progress()
                self.files_total, self.bytes_total = len(same), sum(m.size for _, _, m in same)
                self._reading = reading
                self._set(COMPARING)
            on_main(begin)
        no_more = Cancel(cancel)
        offline = []

        def check(item: tuple[str, Item, Item]) -> tuple:
            key, s, m = item
            return self.checksums.pair(Place(LOCAL, m.path), Place(SERVER, s.path), m.size, no_more, reading[key][1])

        def handle(item: tuple[str, Item, Item], result: tuple) -> None:
            key, s, m = item
            if result[0] == BOTH:
                if not self.is_dir:
                    r.local_md5, r.server_md5 = result[1:]
                if result[1] != result[2]:
                    r.differences.append(different_contents(key))
                self._known[key] = (s, m, result[1] == result[2])
            elif result[0] == UNKNOWN:
                r.differences.append(Difference(NOT_COMPARED, key, False, result[1]))
            elif result[0] == UNAVAILABLE:
                r.no_checksums = r.no_checksums or result[1]
                no_more.set()
            elif result[0] == OFFLINE:
                offline.append(True)
                no_more.set()
            if not quietly:
                def file_done():
                    if cancel.is_set():
                        return
                    self._reading.pop(key, None)
                    self.files_done += 1
                    self.bytes_done += m.size
                    self._last_done = (time.monotonic(), self.bytes_done + self.files_done * EXTRA)
                on_main(file_done)

        in_parallel(same, 3, check, handle, no_more.is_set)
        if cancel.is_set():
            raise Stopped()
        if offline:
            raise RcError("The connection to the server was lost.")
        r.differences.sort(key=lambda d: (d.kind, natural_key(d.path)))
        r.dates.sort(key=lambda d: natural_key(d[0]))
        return r

    @staticmethod
    def _only(kind: int, items: dict[str, Item], other: dict[str, Item], unreadable: dict[str, str]) -> list[Difference]:
        """Items that the other side doesn't have. Of a folder that's missing altogether, only the folder."""
        missing = {k: i for k, i in items.items() if k not in other}
        inside: dict[str, int] = {}
        for key, i in missing.items():
            if not i.is_dir:
                for p in _parents(key):
                    inside[p] = inside.get(p, 0) + 1
        out = []
        for key, i in missing.items():
            # (Under a file/folder mix-up, or in a folder that can't be read, it's already reported.)
            if key in unreadable or "" in unreadable or any(
                    p in missing or p in unreadable or (p in other and not other[p].is_dir) for p in _parents(key)):
                continue
            n = inside.get(key, 0)
            detail = fmt_bytes(i.size) if not i.is_dir else f"folder with {fmt_count(n, 'file')}" if n else "empty folder"
            out.append(Difference(kind, key, i.is_dir, detail))
        return out


def date_text(when: float | None) -> str:
    return "—" if when is None else fmt_date(datetime.fromtimestamp(when))
