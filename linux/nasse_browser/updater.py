""""Check for Updates…": finds the latest release on GitHub, and downloads and installs it when asked."""
from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path

from PySide6.QtCore import Qt, QUrl, Signal
from PySide6.QtGui import QDesktopServices, QIcon
from PySide6.QtWidgets import (QDialog, QHBoxLayout, QLabel, QMessageBox, QProgressBar, QPushButton, QTextBrowser,
                               QVBoxLayout)

from . import __version__, applog
from .util import RESOURCES, Cancel, fmt_bytes, on_main, run_thread

LATEST = "https://api.github.com/repos/lagipallero/nasse-browser/releases/latest"
PAGE = "https://github.com/lagipallero/nasse-browser/releases/latest"
DOWNLOADS = "https://github.com/lagipallero/nasse-browser/releases/download/"
PREFIX = Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share") / "nasse-browser"     # as in install.sh
LAUNCHER = Path.home() / ".local/bin/nasse-browser"
MAX_SIZE = 200_000_000


class UpdateError(Exception):
    pass


def version_of(text: str) -> tuple[int, ...] | None:
    """"1.4" or "v1.4.2". Missing parts count as 0."""
    if not re.fullmatch(r"v?[0-9]{1,6}(\.[0-9]{1,6}){0,3}", text):
        return None
    parts = [int(p) for p in text.lstrip("v").split(".")]
    return tuple(parts + [0] * (4 - len(parts)))


@dataclass
class Release:
    version: str
    notes: str
    url: str
    size: int
    sha256: str

    @classmethod
    def from_json(cls, data: bytes) -> "Release":
        """Reads GitHub's answer. Drafts and pre-releases are never the "latest" release."""
        try:
            r = json.loads(data)
            tag = r["tag_name"]
            assets = [a for a in r["assets"] if a["name"].endswith("-linux.tar.gz") and a.get("state", "uploaded") == "uploaded"]
            notes = r.get("body") or ""
        except (ValueError, KeyError, TypeError, AttributeError):
            raise UpdateError("GitHub’s answer wasn’t understood.") from None
        if version_of(tag) is None:
            raise UpdateError("GitHub’s answer wasn’t understood.")
        version = tag.lstrip("v")
        a = assets[0] if assets else {}
        url, digest = a.get("browser_download_url") or "", a.get("digest") or ""
        if not url.startswith(DOWNLOADS) or not digest.startswith("sha256:"):
            raise UpdateError(f"Version {version} has no download for Linux (yet). Try again later.")
        # (The rest of the notes is about downloading and installing by hand.)
        notes = notes.replace("\r\n", "\n").split("\n## Downloads")[0].strip()
        return cls(version, notes, url, int(a.get("size") or 0), digest[7:].lower())


def latest_release() -> Release:
    request = urllib.request.Request(LATEST, headers={"Accept": "application/vnd.github+json", "User-Agent": "nasse-browser"})
    try:
        with urllib.request.urlopen(request, timeout=15) as r:
            return Release.from_json(r.read(5_000_000))
    except urllib.error.HTTPError as e:
        raise UpdateError("GitHub doesn’t answer more requests from your network right now. Try again in an hour."
                          if e.code in (403, 429) else f"GitHub didn’t answer as expected (HTTP {e.code}).") from None
    except OSError as e:
        raise UpdateError(f"GitHub can’t be reached: {getattr(e, 'reason', e)}") from None


def obstacle() -> str:
    """Why this copy can't be replaced, or "" if it can."""
    if Path(__file__).resolve().parent.parent != (PREFIX / "app").resolve():
        return "This copy of nasse-browser wasn’t installed with install.sh, so it can’t update itself. Download the new " \
               "version and run its install.sh."
    if not os.access(PREFIX, os.W_OK):
        return f"Your account isn’t allowed to replace nasse-browser in “{PREFIX}”."
    return ""


def download(release: Release, to: Path, progress, cancel: Cancel) -> None:
    digest, done = hashlib.sha256(), 0
    request = urllib.request.Request(release.url, headers={"User-Agent": "nasse-browser"})
    try:
        with urllib.request.urlopen(request, timeout=30) as r, open(to, "wb") as f:
            while True:
                block = r.read(1 << 16)
                if not block or cancel.is_set():
                    break
                done += len(block)
                if done > MAX_SIZE:
                    raise UpdateError("The download is much larger than expected.")
                digest.update(block)
                f.write(block)
                progress(done)
    except OSError as e:
        raise UpdateError(f"The download failed: {getattr(e, 'reason', e)}") from None
    if not cancel.is_set() and digest.hexdigest() != release.sha256:
        raise UpdateError("The download is damaged (its checksum is wrong). Try again.")


def unpack(package: Path, release: Release, folder: Path) -> Path:
    """Unpacks the package into the (empty) folder and checks it. Returns the folder with install.sh."""
    damaged = UpdateError("The download isn’t a nasse-browser package.")
    total = 0
    try:
        with tarfile.open(package, "r:gz") as tar:
            for m in tar:
                parts = m.name.rstrip("/").split("/")
                total += m.size
                # Only plain files and folders, in the package's own folder.
                if parts[0] != "nasse-browser-linux" or {"", ".", ".."} & set(parts) or not (m.isfile() or m.isdir()) \
                        or total > MAX_SIZE:
                    raise damaged
                path = folder.joinpath(*parts)
                if m.isdir():
                    path.mkdir(parents=True, exist_ok=True)
                    continue
                path.parent.mkdir(parents=True, exist_ok=True)
                with tar.extractfile(m) as src, open(path, "xb") as dst:
                    shutil.copyfileobj(src, dst)
                if m.mode & 0o100:
                    path.chmod(0o755)
        root = folder / "nasse-browser-linux"
        text = (root / "nasse_browser/__init__.py").read_text(encoding="utf-8")
        if not (root / "install.sh").is_file():
            raise damaged
    except (tarfile.TarError, OSError, EOFError, UnicodeDecodeError):
        raise damaged from None
    found = re.search(r'^__version__ = "([^"]+)"', text, re.M)
    new = version_of(found.group(1)) if found else None
    if new is None or new != version_of(release.version) or new <= version_of(__version__):
        raise UpdateError(f"The package doesn’t contain version {release.version}.")
    return root


def run_installer(root: Path) -> None:
    command = ["bash", str(root / "install.sh")]
    if Path(sys.prefix).resolve() == (PREFIX / "venv").resolve():
        command.append("--venv")                    # keeps its own Python environment
    env = {k: v for k, v in os.environ.items() if k not in ("PYTHONPATH", "NASSE_RCLONE")}
    r = subprocess.run(command, cwd=root, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                       stderr=subprocess.STDOUT, text=True, errors="replace", timeout=1800)
    if r.returncode != 0:
        lines = [re.sub(r"\x1b\[[0-9;]*m", "", line) for line in r.stdout.strip().splitlines()]
        raise UpdateError("The installer stopped: " + (" ".join(lines[-3:]) or f"exit code {r.returncode}"))


def restart_after_quit() -> None:
    """Starts the new version once this process has ended."""
    env = {k: v for k, v in os.environ.items() if k not in ("PYTHONPATH", "NASSE_RCLONE")}
    subprocess.Popen(["sh", "-c", 'n=0; while kill -0 "$1" 2>/dev/null && [ $n -lt 150 ]; do sleep 0.2; n=$((n+1)); done; '
                      'exec "$2"', "sh", str(os.getpid()), str(LAUNCHER)],
                     env=env, start_new_session=True, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                     stderr=subprocess.DEVNULL)


CHECKING, UP_TO_DATE, AVAILABLE, DOWNLOADING, INSTALLING, FAILED = range(6)


class UpdateDialog(QDialog):
    restart = Signal()              # the new version is in place

    def __init__(self, active_transfers, parent=None) -> None:
        super().__init__(parent)
        self.active_transfers = active_transfers
        self.setWindowTitle("Software Update")
        self.state = CHECKING
        self.release: Release | None = None
        self.error = ""
        self._cancel = Cancel()

        icon = QLabel()
        icon.setPixmap(QIcon(str(RESOURCES / "nasse-browser.png")).pixmap(56, 56))
        self.title = QLabel()
        font = self.title.font()
        font.setBold(True)
        self.title.setFont(font)
        self.text = QLabel()
        self.text.setTextFormat(Qt.PlainText)
        self.text.setWordWrap(True)
        self.text.setTextInteractionFlags(Qt.TextSelectableByMouse)
        self.bar = QProgressBar()
        self.bar.setTextVisible(False)
        self.bar.setMaximumHeight(10)
        self.notes = QTextBrowser()
        self.notes.setOpenExternalLinks(True)
        self.notes.setMinimumHeight(220)
        self.page = QPushButton("Open Download Page")
        self.page.clicked.connect(lambda: QDesktopServices.openUrl(QUrl(PAGE)))
        self.close_button = QPushButton()
        self.close_button.clicked.connect(self.reject)
        self.go = QPushButton()
        self.go.clicked.connect(lambda: self.install() if self.state == AVAILABLE else self.check())
        self.go.setDefault(True)
        buttons = QHBoxLayout()
        buttons.addStretch()
        for b in (self.page, self.close_button, self.go):
            buttons.addWidget(b)
        right = QVBoxLayout()
        for w in (self.title, self.text, self.bar, self.notes):
            right.addWidget(w)
        right.addStretch()
        right.addLayout(buttons)
        outer = QHBoxLayout(self)
        outer.addWidget(icon, 0, Qt.AlignTop)
        outer.addLayout(right, 1)
        self.setMinimumWidth(500)

    def _set(self, state: int, error: str = "") -> None:
        self.state, self.error = state, error
        r = self.release
        blocked = obstacle() if state == AVAILABLE else ""
        self.title.setText({CHECKING: "Checking for updates…", UP_TO_DATE: "nasse-browser is up to date",
                            FAILED: "The update didn’t work"}.get(state) or
                           {AVAILABLE: "nasse-browser {} is available", DOWNLOADING: "Downloading version {}…",
                            INSTALLING: "Installing version {}…"}[state].format(r.version))
        self.text.setText({UP_TO_DATE: f"Version {__version__} is the latest version.", FAILED: error,
                           INSTALLING: "nasse-browser restarts by itself.", DOWNLOADING: " "}.get(state, "") if state != AVAILABLE
                          else f"You have version {__version__}. The download is {fmt_bytes(r.size)}."
                               + (f"\n\n{blocked}" if blocked else ""))
        self.text.setVisible(bool(self.text.text()))
        self.bar.setVisible(state in (CHECKING, DOWNLOADING, INSTALLING))
        self.bar.setRange(0, 1000 if state == DOWNLOADING else 0)
        self.bar.setValue(0)
        self.notes.setVisible(state == AVAILABLE and bool(r.notes))
        if state == AVAILABLE:
            self.notes.setMarkdown(r.notes)
        self.page.setVisible(state == FAILED or bool(blocked))
        self.close_button.setText({UP_TO_DATE: "OK", AVAILABLE: "Later", FAILED: "Close"}.get(state, "Cancel"))
        self.close_button.setVisible(state != INSTALLING)
        self.go.setText("Install and Restart" if state == AVAILABLE else "Try Again")
        self.go.setVisible(state == FAILED or (state == AVAILABLE and not blocked))
        self.adjustSize()

    def _failed(self, what: str, cancel: Cancel):
        def failed(e: Exception):
            if not cancel.is_set():
                applog.log.error(f"{what}: {e}")
                self._set(FAILED, f"{what}. {e}")
        return failed

    def check(self) -> None:
        self.show()
        self.raise_()
        self.activateWindow()
        if self.state in (DOWNLOADING, INSTALLING):
            return                          # already on it
        self._cancel.set()
        self._cancel = cancel = Cancel()
        self._set(CHECKING)

        def done(release: Release):
            if cancel.is_set():
                return
            self.release = release
            applog.log.info(f"Checked for updates: the latest version is {release.version}, this is {__version__}")
            self._set(AVAILABLE if version_of(release.version) > version_of(__version__) else UP_TO_DATE)

        run_thread(latest_release, done, self._failed("Couldn’t check for updates", cancel))

    def install(self) -> None:
        if self.state != AVAILABLE or obstacle():
            return
        release, cancel = self.release, self._cancel
        self._set(DOWNLOADING)
        applog.log.info(f"Downloading version {release.version}")
        # In its own new folder: what is in there isn't trusted before it's checked.
        folder = Path(tempfile.mkdtemp(prefix="nasse-browser-update-"))

        def show(done: int) -> None:
            if self.state == DOWNLOADING:
                self.bar.setValue(int(1000 * done / max(release.size, done, 1)))
                self.text.setText(f"{fmt_bytes(done)} of {fmt_bytes(release.size)}")

        shown = [0]

        def progress(done: int) -> None:
            if done - shown[0] >= 100_000 or done == release.size:
                shown[0] = done
                on_main(lambda: show(done))

        def fetch() -> Path | None:
            package = folder / "package.tar.gz"
            download(release, package, progress, cancel)
            if cancel.is_set():
                return None
            (folder / "new").mkdir()
            return unpack(package, release, folder / "new")

        complain = self._failed("Couldn’t install the update", cancel)

        def failed(e: Exception):
            shutil.rmtree(folder, ignore_errors=True)
            complain(e)

        def fetched(root: Path | None):
            if root is None or cancel.is_set():
                shutil.rmtree(folder, ignore_errors=True)
            elif not self._confirm_stopping_transfers():
                shutil.rmtree(folder, ignore_errors=True)
                self._set(AVAILABLE)
            else:
                self._set(INSTALLING)
                run_thread(lambda: run_installer(root), installed, failed)

        def installed(_):
            shutil.rmtree(folder, ignore_errors=True)
            applog.log.info(f"Installed version {release.version}; restarting")
            try:
                restart_after_quit()
            except OSError as e:
                applog.log.warn(f"Couldn’t prepare the restart: {e}")
            self.restart.emit()

        run_thread(fetch, fetched, failed)

    def _confirm_stopping_transfers(self) -> bool:
        n = self.active_transfers()
        if not n:
            return True
        box = QMessageBox(QMessageBox.Warning, "Software Update",
                          f"{n} transfer{' is' if n == 1 else 's are'} still running.", parent=self)
        box.setInformativeText(f"Installing the update restarts nasse-browser and stops {'it' if n == 1 else 'them'}. "
                               "Partially transferred files may be left behind.")
        later = box.addButton("Later", QMessageBox.RejectRole)
        anyway = box.addButton("Install Anyway", QMessageBox.AcceptRole)
        box.setDefaultButton(later)
        box.exec()
        return box.clickedButton() is anyway

    def reject(self) -> None:
        """Stops a check or download. (Once it's installing, it finishes.)"""
        if self.state == INSTALLING:
            return
        self._cancel.set()
        self.state = CHECKING
        super().reject()
