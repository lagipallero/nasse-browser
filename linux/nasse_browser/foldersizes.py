"""Sizes of folders on the server that were asked for ("Get Folder Size"). They are kept in a file on this
computer, and calculated again after every transfer or change in the app that involves the folder. (Changes
that others make on the server aren't noticed.)"""
from __future__ import annotations

import json
import time
from dataclasses import asdict, dataclass

from PySide6.QtCore import QObject, QTimer, Signal

from . import applog
from .checks import wait_for_job
from .dsm import Stopped
from .rclone import RcError, tidy
from .util import STATE_DIR, fmt_bytes, rdisplay, rfs, run_thread, rwithin, write_private

FILE = STATE_DIR / "folder-sizes.json"


@dataclass
class Size:
    bytes: int
    files: int
    date: float                 # seconds since 1970
    outdated: bool = False      # something changed since, and it hasn't been calculated again yet


class FolderSizes(QObject):
    changed = Signal()              # the sizes, or what is being calculated
    problem = Signal(str, str)      # path, why a size that was asked for couldn't be calculated

    def __init__(self, conn) -> None:
        super().__init__()
        self.conn = conn
        self._all: dict[str, dict[str, Size]] = {}      # by server, then by path
        self._queue: list[str] = []         # still to do; the first one is being calculated
        self._asked: set[str] = set()       # those in the queue that the user asked for
        self._changed_meanwhile = self._stopped = self._working = False
        self._timer = QTimer(self)
        self._timer.setSingleShot(True)
        self._timer.setInterval(2000)
        self._timer.timeout.connect(self._update_now)
        conn.connected.connect(self.update)
        try:
            saved = json.loads(FILE.read_text(encoding="utf-8"))
            self._all = {server: {path: Size(int(s["bytes"]), int(s["files"]), float(s["date"]), bool(s.get("outdated")))
                                  for path, s in sizes.items()} for server, sizes in saved.items()}
        except FileNotFoundError:
            pass
        except (OSError, ValueError, KeyError, TypeError, AttributeError) as e:
            applog.log.warn(f"The saved folder sizes can’t be read: {e}")

    @property
    def _server(self) -> str:
        return f"{self.conn.server.username}@{self.conn.server.url}"

    @property
    def _known(self) -> dict[str, Size]:
        return self._all.setdefault(self._server, {})

    def _save(self) -> None:
        data = {server: {p: asdict(s) for p, s in sizes.items()} for server, sizes in self._all.items() if sizes}
        try:
            write_private(FILE, json.dumps(data, ensure_ascii=False, indent=1, sort_keys=True).encode("utf-8", "replace"))
        except OSError as e:
            applog.log.warn(f"The folder sizes can’t be saved: {e}")

    # ---------------------------------------------------------------- for the browser

    def size(self, path: str) -> Size | None:
        return self._known.get(path)

    def is_calculating(self, path: str) -> bool:
        """The user is waiting for it (not when it's only being updated in the background)."""
        return path in self._asked

    def calculate(self, paths: list[str]) -> None:
        for p in paths:
            if p in self._asked:
                continue
            self._asked.add(p)
            # Before those that are only updated, but the first one is already going on.
            if p in self._queue:
                if self._queue[0] == p:
                    continue
                self._queue.remove(p)
            at = next((i for i, q in enumerate(self._queue) if i > 0 and q not in self._asked), len(self._queue))
            self._queue.insert(at, p)
        self.changed.emit()
        self._work()

    def stop(self, paths: list[str]) -> None:
        for p in paths:
            if p in self._asked:
                self._asked.discard(p)
                if self._queue[:1] == [p]:
                    self._stopped = True
                elif p in self._queue:
                    self._queue.remove(p)
        self.changed.emit()

    # ---------------------------------------------------------------- changes on the server

    def touched(self, paths: list[str]) -> None:
        """Something was copied to or from these places, or deleted there."""
        if not paths:
            return

        def affected(folder: str) -> bool:
            return any(rwithin(p, folder) or rwithin(folder, p) for p in paths)

        if self._queue and affected(self._queue[0]):
            self._changed_meanwhile = True
        old = [s for p, s in self._known.items() if not s.outdated and affected(p)]
        for s in old:
            s.outdated = True
        if old:
            self._save()
            self.changed.emit()
        self.update()

    def moved(self, path: str, dest: str) -> None:
        self._all[self._server] = {dest + p[len(path):] if rwithin(p, path) else p: s for p, s in self._known.items()}
        self._save()
        self.changed.emit()

    def deleted(self, path: str) -> None:
        self._all[self._server] = {p: s for p, s in self._known.items() if not rwithin(p, path)}
        self._save()
        self.changed.emit()

    def update(self) -> None:
        """Calculates the outdated ones again, a moment after the last change."""
        self._timer.start()

    def _update_now(self) -> None:
        # Deepest first: those are done soonest.
        outdated = sorted((p for p, s in self._known.items() if s.outdated), key=len, reverse=True)
        self._queue += [p for p in outdated if p not in self._queue]
        self._work()

    # ---------------------------------------------------------------- calculating

    def _work(self) -> None:
        if self._working or not self._queue:
            return
        path, server, client = self._queue[0], self._server, self.conn.client
        self._working, self._changed_meanwhile, self._stopped = True, False, False

        def calculate():
            if client is None or not self.conn.is_connected:
                raise RcError("Not connected to the server.")
            job = client.call("operations/size", {"fs": rfs(path), "_async": True}).get("jobid")
            status = wait_for_job(client, job, lambda: self._stopped)
            if not status.get("success"):
                raise RcError(tidy(status.get("error") or "Unknown error"))
            out = status.get("output") or {}
            return int(out.get("bytes") or 0), int(out.get("count") or 0)

        def next_one():
            self._asked.discard(path)
            if self._queue[:1] == [path]:
                self._queue.pop(0)
            self._working = False
            self.changed.emit()
            self._work()

        def done(result):
            size, files = result
            # (Not if it was deleted or moved meanwhile, or this is another server by now.)
            if server == self._server and (path in self._asked or path in self._known):
                self._known[path] = Size(size, files, time.time(), self._changed_meanwhile)
                self._save()
                applog.log.info(f"Size of “{rdisplay(path)}”: {fmt_bytes(size)} in {files} files")
                if self._changed_meanwhile:
                    self.update()
            next_one()

        def failed(e: Exception):
            asked = path in self._asked
            if not isinstance(e, Stopped):
                applog.log.warn(f"Can’t calculate the size of “{rdisplay(path)}”: {e}")
                if server == self._server and "directory not found" in str(e):
                    self._known.pop(path, None)
                    self._save()
                if not self.conn.is_connected:
                    # The outdated ones stay marked; update() runs once connected again.
                    self._queue, self._asked = [], set()
            next_one()
            if asked and not isinstance(e, Stopped):
                self.problem.emit(path, str(e))

        run_thread(calculate, done, failed)
