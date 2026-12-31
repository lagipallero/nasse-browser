"""nasse-browser for Linux: browse and transfer files on a WebDAV server, built on rclone.

Run with:  python3 -m nasse_browser
"""
from __future__ import annotations

import fcntl
import os
import shutil
import signal
import sys
import time

from PySide6.QtCore import QTimer
from PySide6.QtGui import QIcon
from PySide6.QtWidgets import QApplication

from . import applog, util
from .about import AboutDialog
from .applog import LogWindow
from .browser import BrowserWindow
from .checks import Checksums
from .compare import LISTS, Comparison
from .comparewindow import CompareWindow
from .connection import CONNECTING, Connection
from .foldersizes import FolderSizes
from .prefs import SettingsDialog
from .preview import Preview, delete_temp_files
from .search import DeepSearch, DeepSearchWindow
from .settings import Settings
from .settingstransfer import SettingsTransfer
from .sharing import SynologySharing
from .splash import Splash
from .transfers import TransferManager, TransfersWindow
from .updater import UpdateDialog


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
        self.sharing = SynologySharing(self.conn, self.settings)
        self.sizes = FolderSizes(self.conn)
        self.checksums = Checksums(self.conn, self.sharing, self.settings)
        self.transfers = TransferManager(self.conn, self.settings, self.sizes, self.checksums)
        self.preview = Preview(self.transfers, self.settings)
        self.search = DeepSearch(self.conn, self.settings)
        self.browser = BrowserWindow(self.conn, self.settings, self.transfers, self.sizes, self.sharing, self.preview)
        self.settings_transfer = SettingsTransfer(self.conn, self.settings, self.sharing, self.browser, self.show_settings)
        self.splash = Splash(self.conn)
        self._transfers_window: TransfersWindow | None = None
        self._log_window: LogWindow | None = None
        self._search_window: DeepSearchWindow | None = None
        self._settings_dialog: SettingsDialog | None = None
        self._update_dialog: UpdateDialog | None = None
        self._compare_windows: list[CompareWindow] = []

        self.browser.show_transfers.connect(self.show_transfers)
        self.browser.show_log.connect(self.show_log)
        self.browser.show_settings.connect(self.show_settings)
        self.browser.deep_search.connect(self.show_deep_search)
        self.browser.compare.connect(self.show_compare)
        self.browser.check_for_updates.connect(self.check_for_updates)
        self.browser.import_settings.connect(lambda: self.settings_transfer.choose_and_import())
        self.browser.export_settings.connect(self.settings_transfer.export)
        self.browser.show_about.connect(lambda: AboutDialog(self.browser).exec())
        self.settings_transfer.imported.connect(self._settings_imported)
        self.transfers.show_window.connect(self._auto_show_transfers)
        self.splash.finished.connect(self.show_browser)
        self.splash.show_browser.connect(self.show_browser)
        self.splash.open_settings.connect(self.show_settings)
        self.conn.state_changed.connect(self._on_state)
        qapp.aboutToQuit.connect(self.conn.shutdown)
        qapp.aboutToQuit.connect(delete_temp_files)

    def start(self) -> None:
        if self.conn.server.is_complete:
            self.splash.start()
            self.conn.connect_server()
        else:
            self.show_browser()
            QTimer.singleShot(0, self.settings_transfer.ask_at_first_start)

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
            self._settings_dialog = SettingsDialog(self.conn, self.settings, self.sharing, self.browser)
            self._settings_dialog.saved_and_connecting.connect(
                lambda: None if self.splash.isVisible() else self.show_browser())
        d = self._settings_dialog
        d.show()
        d.raise_()
        d.activateWindow()

    def _settings_imported(self) -> None:
        """An open Settings window shows the old ones: it's made again the next time."""
        d, self._settings_dialog = self._settings_dialog, None
        if d is not None:
            d.close()
            d.deleteLater()

    def show_compare(self, path: str, name: str, is_dir: bool) -> None:
        c = Comparison(path, name, is_dir, self.conn, self.settings, self.transfers, self.checksums)
        c.refresh_browser.connect(self.browser.refresh_all)
        w = CompareWindow(c)
        self._compare_windows.append(w)
        # (The comparison stays with its window's entry until nothing is copied for it any more.)
        w.destroyed.connect(lambda: QTimer.singleShot(0, lambda: self._compare_windows.remove(w)))
        w.show()

    def check_for_updates(self) -> None:
        if self._update_dialog is None:
            self._update_dialog = UpdateDialog(self.conn.active_transfers, self.browser)
            self._update_dialog.restart.connect(self._restart)
        self._update_dialog.check()

    def _restart(self) -> None:
        self.browser.quit_without_asking = True
        self.browser.close()
        self.qapp.quit()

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
            self._search_window = DeepSearchWindow(self.search, self.settings, self.preview)
            self._search_window.reveal.connect(self.browser.reveal)
        w = self._search_window
        w.show()
        w.raise_()
        w.activateWindow()
        if text:
            w.start(text)
        else:
            w.field.setFocus()


def _only_one() -> bool:
    """Whether no other nasse-browser is running. Two would delete each other's files and stop each other's rclone. The
    lock ends with this process, also if it crashes."""
    global _lock
    try:
        util.STATE_DIR.mkdir(parents=True, exist_ok=True)
        _lock = open(util.STATE_DIR / "running.lock", "a+")
    except OSError:
        return True
    try:
        fcntl.flock(_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return False
    except OSError:             # a disk without locks
        return True
    _lock.truncate(0)
    _lock.write(str(os.getpid()))
    _lock.flush()
    return True


def _show_running() -> None:
    """Asks the one that is running to show its window."""
    try:
        _lock.seek(0)
        os.kill(int(_lock.read()), signal.SIGUSR1)
    except (OSError, ValueError):
        pass


_lock = None


def main() -> int:
    window = []
    # (Before the lock: without this, the signal would end the app.)
    signal.signal(signal.SIGUSR1, lambda *_: window and window[0]())
    if not _only_one():
        print("nasse-browser is already running.")
        _show_running()
        return 0
    qapp = QApplication(sys.argv)
    qapp.setApplicationName("nasse-browser")
    qapp.setApplicationDisplayName("nasse-browser")
    qapp.setDesktopFileName("nasse-browser")       # matches nasse-browser.desktop (taskbar icon on Wayland)
    qapp.setWindowIcon(QIcon(str(util.RESOURCES / "nasse-browser.png")))
    qapp.setQuitOnLastWindowClosed(False)          # the browser decides when to quit
    util.init_main_thread()
    applog.init_log().info("nasse-browser started")
    _clean_temp_opened()
    delete_temp_files()
    shutil.rmtree(LISTS, ignore_errors=True)

    app = App(qapp)
    window.append(app.show_browser)
    app.start()

    # Let Ctrl+C in a terminal quit cleanly (Python only sees signals between Qt events).
    signal.signal(signal.SIGINT, lambda *_: qapp.quit())
    tick = QTimer()
    tick.start(500)
    tick.timeout.connect(lambda: None)
    return qapp.exec()


if __name__ == "__main__":
    sys.exit(main())
