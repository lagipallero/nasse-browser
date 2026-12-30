"""Deep Search: walks the whole server by name (WebDAV has no server-side search)."""
from __future__ import annotations

import re
import threading
import unicodedata
import time
from collections import deque
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from dataclasses import dataclass
from datetime import datetime

from PySide6.QtCore import QEvent, QObject, Qt, Signal
from PySide6.QtWidgets import (QAbstractItemView, QCheckBox, QHBoxLayout, QHeaderView, QLabel, QLineEdit,
                               QPushButton, QTableWidget, QTableWidgetItem, QVBoxLayout, QWidget)

from .icons import file_icon
from .preview import Preview, PreviewFile
from .rclone import RcError
from .settings import Settings
from .util import fmt_bytes, fmt_date, fmt_duration_fixed, on_main, parse_rfc3339, rdisplay, rfs, \
    rjoin, rparent

RESULT_LIMIT = 10_000
PARALLEL = 8


def _fold(s: str) -> str:
    """Case- and accent-insensitive form of a name."""
    return "".join(c for c in unicodedata.normalize("NFKD", s.casefold()) if not unicodedata.combining(c))


def name_matcher(query: str):
    """Deep Search name matching: "contains", ignoring case and accents. A space in the query
    matches any one character, so "you can" finds "you can", "you.can" and "you_can"."""
    parts = [_fold(p) for p in query.split()]
    if len(parts) <= 1:
        needle = "".join(parts)
        return lambda name: needle in _fold(name)
    rx = re.compile(".".join(re.escape(p) for p in parts), re.S)
    return lambda name: rx.search(_fold(name)) is not None


@dataclass
class Result:
    path: str
    name: str
    is_dir: bool
    size: int
    mtime: datetime | None


class DeepSearch(QObject):
    results_added = Signal(list)
    state_changed = Signal()

    def __init__(self, conn, settings: Settings) -> None:
        super().__init__()
        self.conn, self.settings = conn, settings
        self.query = ""
        self.results: list[Result] = []
        self.running = False
        self.folders_scanned = 0
        self.unreadable = 0
        self.duration: float | None = None
        self.hit_limit = False
        self._cancel: threading.Event | None = None

    def start(self, text: str) -> None:
        self.stop()
        q = text.strip()
        self.query = q
        self.results = []
        self.folders_scanned = self.unreadable = 0
        self.duration, self.hit_limit = None, False
        client = self.conn.client
        if not q or client is None or not self.conn.is_connected:
            self.state_changed.emit()
            return
        self.running = True
        self.state_changed.emit()
        cancel = threading.Event()
        self._cancel = cancel
        hidden = self.settings.active_hidden()
        matches = name_matcher(q)
        started = time.monotonic()

        def list_dir(path):
            return path, client.call("operations/list", {"fs": rfs(), "remote": path}, quiet=True).get("list") or []

        def crawl():
            pending, buffer, found = deque([""]), [], 0
            last_flush = time.monotonic()
            with ThreadPoolExecutor(PARALLEL, thread_name_prefix="nasse-search") as pool:
                running = set()
                while not cancel.is_set():
                    while pending and len(running) < PARALLEL:
                        running.add(pool.submit(list_dir, pending.popleft()))
                    if not running:
                        break
                    done, running = wait(running, return_when=FIRST_COMPLETED)
                    for fut in done:
                        on_main(self._scanned)
                        try:
                            directory, entries = fut.result()
                        except RcError:
                            on_main(self._unreadable)
                            continue
                        for e in entries:
                            name = e.get("Name") or ""
                            path, is_dir = rjoin(directory, name), bool(e.get("IsDir"))
                            if not name or hidden.contains(name, path, is_dir):
                                continue
                            if is_dir:
                                pending.append(path)
                            if matches(name):
                                buffer.append(Result(path, name, is_dir, -1 if is_dir else int(e.get("Size") or 0),
                                                     parse_rfc3339(e.get("ModTime"))))
                                found += 1
                    if buffer and time.monotonic() - last_flush > 0.3:   # publish in batches
                        batch, buffer = buffer, []
                        on_main(lambda b=batch: self._add(b, cancel))
                        last_flush = time.monotonic()
                    if found >= RESULT_LIMIT:
                        on_main(self._limit)
                        break
                for fut in running:
                    fut.cancel()
            batch = buffer
            on_main(lambda: self._finish(batch, cancel, time.monotonic() - started))

        threading.Thread(target=crawl, daemon=True, name="nasse-deepsearch").start()

    def stop(self) -> None:
        if self._cancel is not None:
            self._cancel.set()
            self._cancel = None
        if self.running:
            self.running = False
            self.state_changed.emit()

    def _scanned(self) -> None:
        self.folders_scanned += 1

    def _unreadable(self) -> None:
        self.unreadable += 1

    def _limit(self) -> None:
        self.hit_limit = True

    def _add(self, batch: list[Result], cancel) -> None:
        if cancel is not self._cancel:
            return
        self.results.extend(batch)
        self.results_added.emit(batch)
        self.state_changed.emit()

    def _finish(self, batch: list[Result], cancel, seconds: float) -> None:
        if cancel is not self._cancel:
            return
        batch = batch[: max(0, RESULT_LIMIT - len(self.results))]
        if batch:
            self.results.extend(batch)
            self.results_added.emit(batch)
        self.duration = seconds
        self.running = False
        self._cancel = None
        self.state_changed.emit()


class _SortItem(QTableWidgetItem):
    """Sorts by a hidden key instead of the displayed text."""

    def __init__(self, text: str, key) -> None:
        super().__init__(text)
        self.key = key

    def __lt__(self, other) -> bool:
        return self.key < getattr(other, "key", other.text())


class DeepSearchWindow(QWidget):
    reveal = Signal(str, bool)  # path, activate the browser

    def __init__(self, search: DeepSearch, settings: Settings, preview: Preview) -> None:
        super().__init__()
        self.s, self.settings, self.preview = search, settings, preview
        self._shown: dict[str, Result] = {}
        self.setWindowTitle("Deep Search — nasse-browser")
        self.resize(820, 500)

        self.field = QLineEdit()
        self.field.setPlaceholderText("Deep search: the whole server by name")
        self.field.setClearButtonEnabled(True)
        self.folders = QCheckBox("Search folders")
        self.files = QCheckBox("Search files")
        self.folders.setChecked(settings.get("deep_search_folders"))
        self.files.setChecked(settings.get("deep_search_files"))
        self.button = QPushButton("Search")
        self.button.setDefault(True)
        top = QHBoxLayout()
        top.addWidget(self.field, 1)
        top.addWidget(self.folders)
        top.addWidget(self.files)
        top.addWidget(self.button)

        self.table = QTableWidget(0, 4)
        self.table.setHorizontalHeaderLabels(["Name", "Folder", "Size", "Date Modified"])
        self.table.setSelectionBehavior(QAbstractItemView.SelectRows)
        self.table.setSelectionMode(QAbstractItemView.SingleSelection)
        self.table.setEditTriggers(QAbstractItemView.NoEditTriggers)
        self.table.verticalHeader().hide()
        self.table.setSortingEnabled(True)
        self.table.setAlternatingRowColors(True)
        h = self.table.horizontalHeader()
        h.setSectionResizeMode(0, QHeaderView.Stretch)
        h.setSectionResizeMode(1, QHeaderView.Stretch)
        h.setSectionResizeMode(2, QHeaderView.ResizeToContents)
        h.setSectionResizeMode(3, QHeaderView.ResizeToContents)

        self.status = QLabel()
        self.hint = QLabel("Click a result to show it in the browser; double-click to switch to it.")
        self.hint.setStyleSheet("color: palette(placeholder-text);")
        bottom = QHBoxLayout()
        bottom.addWidget(self.status, 1)
        bottom.addWidget(self.hint)

        lay = QVBoxLayout(self)
        lay.addLayout(top)
        lay.addWidget(self.table, 1)
        lay.addLayout(bottom)

        self.field.returnPressed.connect(self._run)
        self.button.clicked.connect(self._button)
        self.folders.toggled.connect(lambda on: (settings.set("deep_search_folders", on), self._rebuild()))
        self.files.toggled.connect(lambda on: (settings.set("deep_search_files", on), self._rebuild()))
        self.table.itemSelectionChanged.connect(self._selected)
        self.table.installEventFilter(self)
        self.table.itemDoubleClicked.connect(lambda item: self._reveal_row(item.row(), True))
        search.results_added.connect(self._add_results)
        search.state_changed.connect(self._update_state)
        self._update_state()

    def start(self, text: str) -> None:
        self.field.setText(text)
        self._run()

    def _button(self) -> None:
        if self.s.running:
            self.s.stop()
        else:
            self._run()

    def _run(self) -> None:
        q = self.field.text().strip()
        if not q or not (self.folders.isChecked() or self.files.isChecked()):
            return
        self.table.setRowCount(0)
        self.s.start(q)

    def _wanted(self, r: Result) -> bool:
        return self.folders.isChecked() if r.is_dir else self.files.isChecked()

    def _rebuild(self) -> None:
        self.table.setRowCount(0)
        self._add_results(self.s.results)
        self._update_state()

    def _add_results(self, batch: list[Result]) -> None:
        rows = [r for r in batch if self._wanted(r)]
        if not rows:
            return
        self.table.setSortingEnabled(False)
        for r in rows:
            self._shown[r.path] = r
            i = self.table.rowCount()
            self.table.insertRow(i)
            name = _SortItem(r.name, r.name.casefold())
            name.setIcon(file_icon(r.name, r.is_dir))
            name.setData(Qt.UserRole, r.path)
            name.setToolTip(rdisplay(r.path))
            self.table.setItem(i, 0, name)
            folder = rdisplay(rparent(r.path))
            self.table.setItem(i, 1, _SortItem(folder, folder.casefold()))
            size = _SortItem("--" if r.is_dir else fmt_bytes(r.size), r.size)
            size.setTextAlignment(Qt.AlignRight | Qt.AlignVCenter)
            self.table.setItem(i, 2, size)
            self.table.setItem(i, 3, _SortItem(fmt_date(r.mtime), r.mtime.timestamp() if r.mtime else 0))
        self.table.setSortingEnabled(True)

    def _visible_count(self) -> int:
        return sum(1 for r in self.s.results if self._wanted(r))

    def _update_state(self) -> None:
        s = self.s
        self.button.setText("Stop" if s.running else "Search")
        self.button.setEnabled(s.running or self.folders.isChecked() or self.files.isChecked())
        n = self._visible_count()
        found = f"{n} result{'s' if n != 1 else ''}"
        folders = f"{s.folders_scanned} folder{'s' if s.folders_scanned != 1 else ''}"
        if not (self.folders.isChecked() or self.files.isChecked()):
            text = "Turn on “Search folders”, “Search files”, or both."
        elif s.running:
            text = f"Searching… {found} in {folders}"
        elif s.duration is not None:
            text = f"{found} in {folders} · {fmt_duration_fixed(s.duration)}"
            if s.hit_limit:
                text += f" · stopped at {RESULT_LIMIT} results"
        elif s.query:
            text = f"Stopped · {found} in {folders}"
        else:
            text = "Searches every folder on the server. Hidden items are skipped."
        if s.unreadable:
            text += f" · {s.unreadable} folders couldn’t be read"
        self.status.setText(text)

    def _selected(self) -> None:
        rows = self.table.selectionModel().selectedRows()
        if rows:
            self._reveal_row(rows[0].row(), False)
            self.preview.selection_changed(self._preview_file(), self.table)

    def _preview_file(self) -> PreviewFile | None:
        rows = self.table.selectionModel().selectedRows()
        item = self.table.item(rows[0].row(), 0) if rows else None
        r = self._shown.get(item.data(Qt.UserRole)) if item else None
        return PreviewFile(r.path, r.name, r.is_dir, r.size, r.mtime) if r else None

    def eventFilter(self, watched, event) -> bool:
        if watched is self.table and event.type() == QEvent.KeyPress and event.key() == Qt.Key_Space \
                and not event.modifiers() & (Qt.ControlModifier | Qt.ShiftModifier | Qt.AltModifier):
            if not event.isAutoRepeat():
                self.preview.toggle(self._preview_file(), self.table)
            return True
        return super().eventFilter(watched, event)

    def _reveal_row(self, row: int, activate: bool) -> None:
        item = self.table.item(row, 0)
        if item is not None:
            self.reveal.emit(item.data(Qt.UserRole), activate)
