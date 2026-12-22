"""In-memory + on-disk log of server messages, rclone output and app errors, and the Log window."""
from __future__ import annotations

import html
import os
from collections import deque
from dataclasses import dataclass
from datetime import datetime

from PySide6.QtCore import QObject, QUrl, Signal
from PySide6.QtGui import QDesktopServices, QFont, QGuiApplication
from PySide6.QtWidgets import (QCheckBox, QComboBox, QFileDialog, QHBoxLayout, QLineEdit,
                               QPlainTextEdit, QPushButton, QVBoxLayout, QWidget)

from .util import STATE_DIR, on_main

INFO, WARNING, ERROR = 0, 1, 2
LEVEL_NAMES = {INFO: "INFO", WARNING: "WARN", ERROR: "ERROR"}


@dataclass
class Entry:
    date: datetime
    level: int
    source: str  # "App", "Server", "rclone"
    message: str

    def line(self) -> str:
        return (f"{self.date:%Y-%m-%d %H:%M:%S}  {LEVEL_NAMES[self.level]:<5}  "
                f"{self.source:<6}  {self.message}")


class AppLog(QObject):
    added = Signal(object)
    cleared = Signal()

    FILE = STATE_DIR / "nasse-browser.log"
    MAX_ENTRIES = 5000

    def __init__(self) -> None:
        super().__init__()
        self.entries: deque[Entry] = deque(maxlen=self.MAX_ENTRIES)
        STATE_DIR.mkdir(parents=True, exist_ok=True)
        try:  # keep it small: start a new file past 5 MB, keeping one old copy
            if self.FILE.exists() and self.FILE.stat().st_size > 5_000_000:
                os.replace(self.FILE, self.FILE.with_suffix(".log.old"))
        except OSError:
            pass
        try:
            self._file = open(self.FILE, "a", encoding="utf-8", buffering=1)
        except OSError:
            self._file = None

    def add(self, level: int, source: str, message: str, date: datetime | None = None) -> None:
        """GUI thread only; use add_threadsafe from workers."""
        text = message.strip()
        if not text:
            return
        e = Entry(date or datetime.now(), level, source, text)
        self.entries.append(e)
        if self._file:
            try:
                self._file.write(e.line() + "\n")
            except OSError:
                pass
        self.added.emit(e)

    def add_threadsafe(self, level: int, source: str, message: str, date: datetime | None = None) -> None:
        on_main(lambda: self.add(level, source, message, date))

    def clear(self) -> None:
        self.entries.clear()
        self.cleared.emit()

    # Shorthands
    def info(self, msg: str, source: str = "App") -> None:
        self.add(INFO, source, msg)

    def warn(self, msg: str, source: str = "App") -> None:
        self.add(WARNING, source, msg)

    def error(self, msg: str, source: str = "App") -> None:
        self.add(ERROR, source, msg)


log: AppLog = None  # type: ignore[assignment]  # set by init_log() once Qt is up; use as applog.log


def init_log() -> AppLog:
    global log
    log = AppLog()
    return log


_COLORS = {INFO: None, WARNING: "#d97706", ERROR: "#dc2626"}


class LogWindow(QWidget):
    def __init__(self) -> None:
        super().__init__()
        self.setWindowTitle("Log — nasse-browser")
        self.resize(900, 460)

        self.show_what = QComboBox()
        self.show_what.addItems(["Everything", "Warnings & Errors"])
        self.filter = QLineEdit()
        self.filter.setPlaceholderText("Filter")
        self.filter.setClearButtonEnabled(True)
        self.follow = QCheckBox("Follow")
        self.follow.setChecked(True)
        self.follow.setToolTip("Keep scrolled to the newest messages")
        copy_btn = QPushButton("Copy")
        save_btn = QPushButton("Save…")
        clear_btn = QPushButton("Clear")
        folder_btn = QPushButton("Open Log Folder")
        folder_btn.setToolTip(str(AppLog.FILE))

        top = QHBoxLayout()
        top.addWidget(self.show_what)
        top.addWidget(self.filter, 1)
        top.addWidget(self.follow)
        top.addWidget(copy_btn)
        top.addWidget(save_btn)
        top.addWidget(clear_btn)
        top.addWidget(folder_btn)

        self.view = QPlainTextEdit()
        self.view.setReadOnly(True)
        self.view.setLineWrapMode(QPlainTextEdit.NoWrap)
        mono = QFont("monospace")
        mono.setStyleHint(QFont.Monospace)
        mono.setPointSize(max(8, self.font().pointSize() - 1))
        self.view.setFont(mono)

        lay = QVBoxLayout(self)
        lay.addLayout(top)
        lay.addWidget(self.view)

        self.show_what.currentIndexChanged.connect(self.render)
        self.filter.textChanged.connect(self.render)
        copy_btn.clicked.connect(lambda: QGuiApplication.clipboard().setText(self._text()))
        save_btn.clicked.connect(self._save)
        clear_btn.clicked.connect(log.clear)
        folder_btn.clicked.connect(lambda: QDesktopServices.openUrl(QUrl.fromLocalFile(str(AppLog.FILE.parent))))
        log.added.connect(self._on_added)
        log.cleared.connect(self.render)
        self.render()

    def _matches(self, e: Entry) -> bool:
        if self.show_what.currentIndex() == 1 and e.level < WARNING:
            return False
        q = self.filter.text().strip().lower()
        return not q or q in e.message.lower() or q in e.source.lower()

    def _html(self, e: Entry) -> str:
        color = _COLORS[e.level]
        text = html.escape(e.line())
        return f'<span style="color:{color}">{text}</span>' if color else text

    def _shown(self) -> list[Entry]:
        return [e for e in log.entries if self._matches(e)]

    def _text(self) -> str:
        return "\n".join(e.line() for e in self._shown())

    def render(self) -> None:
        self.view.clear()
        for e in self._shown():
            self.view.appendHtml(self._html(e))
        self._scroll()

    def _on_added(self, e: Entry) -> None:
        if self._matches(e):
            self.view.appendHtml(self._html(e))
            self._scroll()

    def _scroll(self) -> None:
        if self.follow.isChecked():
            sb = self.view.verticalScrollBar()
            sb.setValue(sb.maximum())

    def _save(self) -> None:
        path, _ = QFileDialog.getSaveFileName(self, "Save Log", "nasse-browser log.txt", "Text files (*.txt)")
        if path:
            with open(path, "w", encoding="utf-8") as f:
                f.write(self._text() + "\n")
