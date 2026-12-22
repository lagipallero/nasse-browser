"""nasse-browser for Linux: browse and transfer files on a WebDAV server, built on rclone.

Run with:  python3 -m nasse_browser
"""
from __future__ import annotations

import shutil
import signal
import sys
import time

from PySide6.QtCore import QTimer
from PySide6.QtGui import QIcon
from PySide6.QtWidgets import QApplication

from . import applog, util
from .applog import LogWindow
from .browser import BrowserWindow
from .connection import CONNECTING, Connection
from .prefs import SettingsDialog
from .search import DeepSearch, DeepSearchWindow
from .settings import Settings
from .splash import Splash
from .transfers import TransferManager, TransfersWindow


def _clean_temp_opened() -> None:
    """Copies opened with the default app are removed after a day."""
    root = util.CACHE_DIR / "opened"
    if not root.is_dir():
        return
    cutoff = time.time() - 24 * 3600
    for d in root.iterdir():
        try:
            if d.stat().st_mtime < cutoff:
                shutil.rmtree(d, ignore_errors=True)
        except OSError:
            pass


class App:
    def __init__(self, qapp: QApplication) -> None:
        self.qapp = qapp
        self.settings = Settings()
        self.conn = Connection(self.settings)
        self.transfers = TransferManager(self.conn, self.settings)
        self.search = DeepSearch(self.conn, self.settings)
        self.browser = BrowserWindow(self.conn, self.settings, self.transfers)
        self.splash = Splash(self.conn)
        self._transfers_window: TransfersWindow | None = None
        self._log_window: LogWindow | None = None
        self._search_window: DeepSearchWindow | None = None
        self._settings_dialog: SettingsDialog | None = None

        self.browser.show_transfers.connect(self.show_transfers)
        self.browser.show_log.connect(self.show_log)
        self.browser.show_settings.connect(self.show_settings)
        self.browser.deep_search.connect(self.show_deep_search)
        self.transfers.show_window.connect(self._auto_show_transfers)
        self.splash.finished.connect(self.show_browser)
        self.splash.show_browser.connect(self.show_browser)
        self.splash.open_settings.connect(self.show_settings)
        self.conn.state_changed.connect(self._on_state)
        qapp.aboutToQuit.connect(self.conn.shutdown)

    def start(self) -> None:
        if self.conn.server.is_complete:
            self.splash.start()
            self.conn.connect()
        else:
            self.show_browser()
            self.show_settings()

    def _on_state(self, state: str) -> None:
        # Any manual (re)connect shows the splash; automatic retries stay quiet.
        if state == CONNECTING and not self.splash.isVisible():
            self.splash.start()

    def show_browser(self) -> None:
        self.browser.show()
        self.browser.raise_()
        self.browser.activateWindow()

    def show_settings(self) -> None:
        if self._settings_dialog is None:
            self._settings_dialog = SettingsDialog(self.conn, self.settings, self.browser)
            self._settings_dialog.saved_and_connecting.connect(
                lambda: None if self.splash.isVisible() else self.show_browser())
        d = self._settings_dialog
        d.show()
        d.raise_()
        d.activateWindow()

    def show_transfers(self) -> None:
        if self._transfers_window is None:
            self._transfers_window = TransfersWindow(self.transfers, self.settings)
        w = self._transfers_window
        w.show()
        w.raise_()
        w.activateWindow()

    def _auto_show_transfers(self) -> None:
        if self._transfers_window is None or not self._transfers_window.isVisible():
            self.show_transfers()
            self.browser.activateWindow()

    def show_log(self) -> None:
        if self._log_window is None:
            self._log_window = LogWindow()
        w = self._log_window
        w.show()
        w.raise_()
        w.activateWindow()

    def show_deep_search(self, text: str) -> None:
        if self._search_window is None:
            self._search_window = DeepSearchWindow(self.search, self.settings)
            self._search_window.reveal.connect(self.browser.reveal)
        w = self._search_window
        w.show()
        w.raise_()
        w.activateWindow()
        if text:
            w.start(text)
        else:
            w.field.setFocus()


def main() -> int:
    qapp = QApplication(sys.argv)
    qapp.setApplicationName("nasse-browser")
    qapp.setApplicationDisplayName("nasse-browser")
    qapp.setDesktopFileName("nasse-browser")       # matches nasse-browser.desktop (taskbar icon on Wayland)
    qapp.setWindowIcon(QIcon(str(util.RESOURCES / "nasse-browser.png")))
    qapp.setQuitOnLastWindowClosed(False)          # the browser decides when to quit
    util.init_main_thread()
    applog.init_log().info("nasse-browser started")
    _clean_temp_opened()

    app = App(qapp)
    app.start()

    # Let Ctrl+C in a terminal quit cleanly (Python only sees signals between Qt events).
    signal.signal(signal.SIGINT, lambda *_: qapp.quit())
    tick = QTimer()
    tick.start(500)
    tick.timeout.connect(lambda: None)
    return qapp.exec()


if __name__ == "__main__":
    sys.exit(main())
