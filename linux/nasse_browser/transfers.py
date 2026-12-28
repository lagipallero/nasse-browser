"""Transfers: rclone jobs and resumable downloads, their progress, resuming after a lost
connection, and the Transfers window."""
from __future__ import annotations

import time
import uuid
from pathlib import Path

from PySide6.QtCore import QObject, QSize, Qt, QTimer, Signal
from PySide6.QtGui import QPainter, QPalette
from PySide6.QtWidgets import (QCheckBox, QFrame, QHBoxLayout, QLabel, QProgressBar, QPushButton,
                               QScrollArea, QSizePolicy, QStyle, QToolButton, QVBoxLayout, QWidget)

from . import applog
from .connection import Connection
from .httpdownload import HTTPDownload, NetworkError, discard_partial
from .icons import file_icon, theme_icon
from .rclone import RcError, tidy
from .settings import Settings
from .util import (fmt_bytes, fmt_bytes_fixed, fmt_duration_fixed, fmt_speed_fixed, on_main, rdisplay,
                   reveal_in_file_manager, rname, run_async)

UPLOAD, DOWNLOAD, MOVE, COPY = "upload", "download", "move", "copy"
RUNNING, WAITING, COMPLETED, CANCELLED, FAILED = "running", "waiting", "completed", "cancelled", "failed"
_VERBS = {UPLOAD: "Upload", DOWNLOAD: "Download", MOVE: "Move", COPY: "Copy"}


class Transfer:
    def __init__(self, kind: str, name: str, is_folder: bool, source: str, destination: str,
                 local_path: Path | None, engine: tuple) -> None:
        self.id = uuid.uuid4().hex
        self.kind, self.name, self.is_folder = kind, name, is_folder
        self.source, self.destination, self.local_path = source, destination, local_path
        self.engine = engine            # ("job", method, params) or ("http", remote_path)
        self.started = time.time()
        self.finished: float | None = None
        self.status = RUNNING
        self.error = ""
        self.bytes = self.total = 0
        self.speed = 0.0
        self.eta: int | None = None
        self.files_done = self.files_total = 0
        self.current_file: str | None = None
        self.attempts = 1
        self.job_id: int | None = None
        self.http: HTTPDownload | None = None
        self.cancel_requested = self.restart_requested = self.paused_for_connection = False
        self.poll_failures = 0
        self.auto_retries = 0
        self.polling = False
        self.last_progress = time.monotonic()
        self._sample: tuple[float, int] | None = None
        self.callbacks: list = []       # fn(ok: bool) after each outcome

    @property
    def is_http(self) -> bool:
        return self.engine[0] == "http"

    @property
    def running(self) -> bool:
        return self.status == RUNNING

    @property
    def active(self) -> bool:
        return self.status in (RUNNING, WAITING)

    @property
    def can_resume(self) -> bool:
        return self.status in (FAILED, CANCELLED)

    def describe(self) -> str:
        return f"{_VERBS[self.kind]} “{self.name}” → {self.destination}"

    def prepare_run(self) -> None:
        self.status = RUNNING
        self.job_id, self.http = None, None
        self.cancel_requested = self.restart_requested = self.paused_for_connection = False
        self.poll_failures = 0
        self.speed, self.eta, self.current_file, self.finished = 0.0, None, None, None
        self.last_progress = time.monotonic()
        self._sample = None
        if not self.is_http:  # a re-run rclone job reports only the work that is left
            self.bytes = self.total = self.files_done = self.files_total = 0

    def apply_stats(self, s: dict) -> None:
        b = int(s.get("bytes") or 0)
        if b != self.bytes:
            self.last_progress = time.monotonic()
        self.bytes = b
        self.total = max(int(s.get("totalBytes") or 0), b)
        self.files_done = int(s.get("transfers") or 0) + int(s.get("serverSideMoves") or 0) + \
            int(s.get("serverSideCopies") or 0)
        self.files_total = max(int(s.get("totalTransfers") or 0), self.files_done)
        transferring = s.get("transferring") or []
        self.speed = float(sum(float(t.get("speed") or 0) for t in transferring))
        self.eta = s.get("eta")
        self.current_file = transferring[0].get("name") if transferring else None

    def apply_http(self, received: int, total: int) -> None:
        if not self.running:
            return
        now = time.monotonic()
        if received != self.bytes:
            self.last_progress = now
        if self._sample and now - self._sample[0] >= 0.2:
            instant = (received - self._sample[1]) / (now - self._sample[0])
            self.speed = instant if self.speed == 0 else self.speed * 0.7 + instant * 0.3
            self._sample = (now, received)
        elif self._sample is None:
            self._sample = (now, received)
        self.bytes = received
        self.total = max(total, received)
        self.eta = int((total - received) / self.speed) if self.speed > 0 and total > 0 else None
        self.files_total = 1

    @property
    def fraction(self) -> float | None:
        return min(1.0, self.bytes / self.total) if self.total > 0 else None


class TransferManager(QObject):
    added = Signal(object)
    changed = Signal(object)
    removed = Signal(object)
    totals_changed = Signal()
    show_window = Signal()
    connection_restored = Signal()

    def __init__(self, conn: Connection, settings: Settings) -> None:
        super().__init__()
        self.conn, self.settings = conn, settings
        self.transfers: list[Transfer] = []
        self.waiting_for_connection = False
        self._poll = QTimer(self)
        self._poll.setInterval(500)
        self._poll.timeout.connect(self._poll_all)
        self._monitor = QTimer(self)
        self._monitor.setInterval(5000)
        self._monitor.timeout.connect(self._check_connection)
        self._monitor_busy = False
        conn.server_unreachable.connect(self._pause_stalled)
        conn.data_flowing = self.moving_data
        conn.active_transfers = lambda: self.active_count
        conn.cancel_transfers = self.cancel_all

    # ---------------------------------------------------------------- totals

    @property
    def active_count(self) -> int:
        return sum(1 for t in self.transfers if t.active)

    @property
    def total_speed(self) -> float:
        return sum(t.speed for t in self.transfers if t.running)

    # Live speeds of running downloads / uploads (moves on the server don't pass through here).
    @property
    def download_speed(self) -> float:
        return sum(t.speed for t in self.transfers if t.running and t.kind == DOWNLOAD)

    @property
    def upload_speed(self) -> float:
        return sum(t.speed for t in self.transfers if t.running and t.kind == UPLOAD)

    @property
    def transferring_data(self) -> bool:
        return any(t.running and t.kind in (DOWNLOAD, UPLOAD) for t in self.transfers)

    # ---------------------------------------------------------------- starting

    def start_job(self, kind: str, name: str, is_folder: bool, source: str, destination: str,
                  method: str, params: dict, local_path: Path | None = None, on_finish=None) -> Transfer:
        return self._add(Transfer(kind, name, is_folder, source, destination, local_path,
                                  ("job", method, params)), on_finish)

    def start_file_download(self, remote_path: str, dest: Path, on_finish=None) -> Transfer:
        """Single file to exactly `dest`, resumable byte by byte. Falls back to an rclone copy
        job if this rclone can't stream (older than 1.70)."""
        if not self.conn.streaming_supported:
            return self.start_job(DOWNLOAD, rname(remote_path), False, rdisplay(remote_path), str(dest),
                                  "operations/copyfile",
                                  {"srcFs": "nas:", "srcRemote": remote_path, "dstFs": str(dest.parent),
                                   "dstRemote": dest.name}, local_path=dest, on_finish=on_finish)
        return self._add(Transfer(DOWNLOAD, rname(remote_path), False, rdisplay(remote_path),
                                  _home_tilde(dest), dest, ("http", remote_path)), on_finish)

    def _add(self, t: Transfer, on_finish) -> Transfer:
        if on_finish:
            t.callbacks.append(on_finish)
        self.transfers.insert(0, t)
        applog.log.info(f"{t.describe()}: started")
        self.added.emit(t)
        if self.settings.get("auto_show_transfers") and t.kind != MOVE:
            self.show_window.emit()
        self._run(t)
        return t

    def _run(self, t: Transfer) -> None:
        t.prepare_run()
        self._changed(t)
        if t.engine[0] == "job":
            _, method, params = t.engine
            client = self.conn.client
            if client is None:
                self._handle_failure(t, "Not connected to rclone.")
                return

            def start():
                return client.call(method, {**params, "_async": True})

            def started(r):
                t.job_id = r.get("jobid")
                if t.cancel_requested or t.restart_requested:
                    run_async(lambda: client.call("job/stop", {"jobid": t.job_id}, quiet=True))
                self._poll.start()
                # Check once right away: server-side moves often finish within milliseconds.
                QTimer.singleShot(100, lambda: t.running and not t.polling and t.job_id and self._poll_job(t))

            run_async(start, started, lambda e: self._handle_failure(t, str(e)))
        else:
            remote_path = t.engine[1]

            def got_url(url):
                if not t.running:
                    return
                d = HTTPDownload(
                    url, t.local_path,
                    on_progress=lambda r, total: on_main(lambda: self._http_progress(t, d, r, total)),
                    on_finish=lambda err: on_main(lambda: self._http_finished(t, d, err)))
                t.http = d
                d.start()
                if t.cancel_requested or t.restart_requested:
                    d.cancel()
                self._poll.start()

            run_async(lambda: self.conn.stream_url(remote_path), got_url,
                      lambda e: self._handle_failure(t, str(e)))

    def _http_progress(self, t: Transfer, d: HTTPDownload, received: int, total: int) -> None:
        if t.http is d:
            t.apply_http(received, total)

    def _http_finished(self, t: Transfer, d: HTTPDownload, err) -> None:
        if t.http is not d:
            return
        t.http = None
        if t.paused_for_connection and not t.cancel_requested:
            self._enter_waiting(t, "Connection lost")
        elif t.restart_requested and not t.cancel_requested:
            self._rerun(t)
        elif err is None:
            self._finish(t, COMPLETED)
        elif t.cancel_requested:
            self._finish(t, CANCELLED)
        elif isinstance(err, NetworkError) and t.auto_retries < 3:
            t.auto_retries += 1        # a dropped connection that may be back right away
            self._handle_failure(t, str(err), retry_if_reachable=True)
        else:
            self._handle_failure(t, str(err))

    # ---------------------------------------------------------------- control

    def cancel(self, t: Transfer) -> None:
        if t.status == WAITING:
            self._finish(t, CANCELLED)
        elif t.running:
            t.cancel_requested = True
            if t.http:
                t.http.cancel()
            self._stop_job(t)

    def cancel_all(self) -> None:
        for t in list(self.transfers):
            if t.active:
                self.cancel(t)

    def resume(self, t: Transfer) -> None:
        if t.can_resume or t.status == WAITING:
            self._rerun(t)

    def restart(self, t: Transfer) -> None:
        """Manual resume: a running transfer drops its connection and continues from where it
        is; a waiting, stopped or failed one is retried now."""
        if t.running:
            if t.cancel_requested or t.restart_requested:
                return
            t.restart_requested = True
            t.speed = 0
            if t.http:
                t.http.cancel()
            self._stop_job(t)
            self._changed(t)
        elif t.status in (WAITING, FAILED, CANCELLED):
            self._rerun(t)

    def _rerun(self, t: Transfer) -> None:
        if t.kind in (MOVE, COPY) and self.settings.get("read_only"):
            message = "Read-only mode is on, so this can’t continue. Turn it off in Settings → Browser, then resume."
            if t.active:
                self._finish(t, FAILED, message)
            else:
                t.status, t.error = FAILED, message
                self._changed(t)
            return
        t.attempts += 1
        applog.log.info(f"{t.describe()}: resuming (attempt {t.attempts})")
        self._run(t)

    def _stop_job(self, t: Transfer) -> None:
        client, job = self.conn.client, t.job_id
        if client is not None and job is not None:
            run_async(lambda: client.call("job/stop", {"jobid": job}, quiet=True))

    def remove(self, t: Transfer) -> None:
        if t.active:
            return
        self._discard_partial(t)
        self.transfers.remove(t)
        self.removed.emit(t)
        self._totals()

    def clear_finished(self) -> None:
        for t in [t for t in self.transfers if not t.active]:
            self.remove(t)

    def remove_completed(self) -> None:
        for t in [t for t in self.transfers if t.status == COMPLETED]:
            self.remove(t)

    def _discard_partial(self, t: Transfer) -> None:
        if t.is_http and t.status != COMPLETED and t.local_path:
            discard_partial(t.local_path)

    # ---------------------------------------------------------------- lost connections

    def _handle_failure(self, t: Transfer, message: str, retry_if_reachable: bool = False) -> None:
        """If the server can't be reached, wait for it and resume; otherwise it's a real failure."""
        if not t.running:
            return
        if t.cancel_requested:
            self._finish(t, CANCELLED)
            return
        t.status, t.error, t.speed, t.eta = WAITING, message, 0.0, None
        applog.log.warn(f"{t.describe()}: interrupted ({message}). Checking the connection…")
        self._changed(t)

        def checked(ms):
            if t.status != WAITING:
                return
            if ms is not None:
                if retry_if_reachable:
                    self.resume(t)
                else:
                    self._finish(t, FAILED, message)
            else:
                self._start_monitor()

        run_async(self.conn.probe, checked, lambda e: checked(None))

    def _enter_waiting(self, t: Transfer, message: str) -> None:
        if not t.running:
            return
        t.status, t.error, t.speed, t.eta = WAITING, message, 0.0, None
        self._changed(t)
        self._start_monitor()

    def moving_data(self) -> bool:
        """True while some transfer received or sent data in the last few seconds: the server is
        clearly reachable, even if a status check is slow because the link is busy."""
        now = time.monotonic()
        return any(t.running and t.status != WAITING and now - t.last_progress < 8 for t in self.transfers)

    def _pause_stalled(self) -> None:
        """The server stopped answering: transfers that also stopped moving data wait for the
        connection now (and resume by themselves) instead of hanging until long timeouts."""
        now = time.monotonic()
        for t in self.transfers:
            if t.running and not (t.cancel_requested or t.restart_requested or t.paused_for_connection) \
                    and now - t.last_progress > 8:
                t.paused_for_connection = True
                applog.log.warn(f"{t.describe()}: no data and the server isn't answering. Waiting for the connection…")
                if t.http:
                    t.http.cancel()
                self._stop_job(t)
                if t.http is None and t.job_id is None:
                    self._enter_waiting(t, "Connection lost")

    def _start_monitor(self) -> None:
        self.waiting_for_connection = True
        self._totals()
        if not self._monitor.isActive():
            self._monitor.start()

    def _check_connection(self) -> None:
        waiting = [t for t in self.transfers if t.status == WAITING]
        if not waiting:
            self._monitor.stop()
            self.waiting_for_connection = False
            self._totals()
            return
        if self._monitor_busy:
            return
        self._monitor_busy = True

        def checked(ms):
            self._monitor_busy = False
            if ms is None:
                return
            still = [t for t in self.transfers if t.status == WAITING]
            applog.log.info(f"Connection is back: resuming {len(still)} transfer{'s' if len(still) != 1 else ''}")
            self._monitor.stop()
            for t in still:
                self.resume(t)
            self.waiting_for_connection = False
            self._totals()
            self.connection_restored.emit()

        run_async(self.conn.probe, checked, lambda e: checked(None))

    # ---------------------------------------------------------------- polling rclone jobs

    def _poll_all(self) -> None:
        busy = False
        for t in self.transfers:
            if not t.running:
                continue
            busy = True
            if t.is_http or t.job_id is None or t.polling:
                self._changed(t)
                continue
            self._poll_job(t)
        self._totals()
        if not busy:
            self._poll.stop()

    def _poll_job(self, t: Transfer) -> None:
        client, job = self.conn.client, t.job_id
        if client is None:
            self._handle_failure(t, "rclone stopped.")
            return
        t.polling = True
        group = {"group": f"job/{job}"}

        def fetch():
            status = client.call("job/status", {"jobid": job}, quiet=True)
            try:
                stats = client.call("core/stats", group, quiet=True)
            except RcError:
                stats = None
            if status.get("finished"):
                try:
                    client.call("core/stats-delete", group, quiet=True)
                except RcError:
                    pass
            return status, stats

        def done(result):
            t.polling = False
            status, stats = result
            if t.job_id != job or not t.running:
                return
            if stats:
                t.apply_stats(stats)
            t.poll_failures = 0
            if not status.get("finished"):
                self._changed(t)
                return
            if status.get("success"):
                self._finish(t, COMPLETED)
            elif t.paused_for_connection and not t.cancel_requested:
                self._enter_waiting(t, "Connection lost")
            elif t.restart_requested and not t.cancel_requested:
                self._rerun(t)
            elif t.cancel_requested:
                self._finish(t, CANCELLED)
            else:
                self._handle_failure(t, tidy(status.get("error") or "Transfer failed."))

        def failed(e):
            t.polling = False
            t.poll_failures += 1
            if (isinstance(e, RcError) and e.not_found) or t.poll_failures > 20:
                self._handle_failure(t, str(e))

        run_async(fetch, done, failed)

    # ---------------------------------------------------------------- finishing

    def _finish(self, t: Transfer, status: str, message: str = "") -> None:
        if not t.active:
            return
        t.status, t.finished = status, time.time()
        t.speed, t.eta, t.current_file = 0.0, None, None
        if status == COMPLETED:
            t.error = ""
            if t.total:
                t.bytes = t.total
            if t.files_total:
                t.files_done = t.files_total
            applog.log.info(f"{t.describe()}: done" + (f" ({fmt_bytes(t.total)})" if t.total else ""))
            if self.settings.get("auto_remove_completed"):
                QTimer.singleShot(1500, lambda: t.status == COMPLETED and t in self.transfers and self.remove(t))
        elif status == CANCELLED:
            applog.log.info(f"{t.describe()}: stopped")
        elif status == FAILED:
            t.error = message
            applog.log.error(f"{t.describe()}: failed: {message}")
        self._changed(t)
        for cb in list(t.callbacks):  # e.g. refresh the browser; a resumed transfer runs them again
            cb(status == COMPLETED)
        self.waiting_for_connection = any(x.status == WAITING for x in self.transfers)
        self._totals()

    def _changed(self, t: Transfer) -> None:
        self.changed.emit(t)

    def _totals(self) -> None:
        self.totals_changed.emit()


def _home_tilde(p: Path) -> str:
    home = str(Path.home())
    s = str(p)
    return "~" + s[len(home):] if s.startswith(home) else s


# ===================================================================== window

class ElidedLabel(QLabel):
    """One line, shortened in the middle with … when it doesn't fit (full text in the tooltip)."""

    def __init__(self, text: str, muted: bool = False) -> None:
        super().__init__(text)
        self.muted = muted
        self.setSizePolicy(QSizePolicy.Ignored, QSizePolicy.Preferred)
        self.setMinimumWidth(20)
        self.setToolTip(text)

    def paintEvent(self, e) -> None:
        p = QPainter(self)
        role = QPalette.PlaceholderText if self.muted else QPalette.WindowText
        p.setPen(self.palette().color(role))
        p.setFont(self.font())
        p.drawText(self.rect(), Qt.AlignLeft | Qt.AlignVCenter,
                   self.fontMetrics().elidedText(self.text(), Qt.ElideMiddle, self.width()))


class TransferRow(QFrame):
    def __init__(self, t: Transfer, manager: TransferManager) -> None:
        super().__init__()
        self.t, self.m = t, manager
        self.setFrameShape(QFrame.NoFrame)

        self.icon = QLabel()
        self.icon.setPixmap(file_icon(t.name, t.is_folder).pixmap(32, 32))
        self.badge = QLabel()
        self.title = ElidedLabel(t.name)
        f = self.title.font()
        f.setBold(True)
        self.title.setFont(f)
        self.route = ElidedLabel(f"{t.source}  →  {t.destination}", muted=True)
        self.bar = QProgressBar()
        self.bar.setTextVisible(False)
        self.bar.setMaximumHeight(8)
        self.detail = QLabel()
        self.detail.setTextInteractionFlags(Qt.TextSelectableByMouse)
        self.detail.setWordWrap(True)
        for lbl in (self.route, self.detail):
            sf = lbl.font()
            sf.setPointSizeF(max(7.5, sf.pointSizeF() - 1))
            lbl.setFont(sf)

        self.stop_btn = self._button("process-stop", QStyle.SP_BrowserStop, "Stop", lambda: self.m.cancel(self.t))
        self.restart_btn = self._button("view-refresh", QStyle.SP_BrowserReload, "", lambda: self.m.restart(self.t))
        self.reveal_btn = self._button("folder-open", QStyle.SP_DirOpenIcon, "Show in file manager",
                                       lambda: self.t.local_path and reveal_in_file_manager(self.t.local_path))
        self.remove_btn = self._button("list-remove", QStyle.SP_DialogDiscardButton, "Remove from list",
                                       lambda: self.m.remove(self.t))

        text = QVBoxLayout()
        text.setSpacing(2)
        text.addWidget(self.title)
        text.addWidget(self.route)
        text.addWidget(self.bar)
        text.addWidget(self.detail)
        buttons = QVBoxLayout()
        buttons.setSpacing(2)
        for b in (self.stop_btn, self.restart_btn, self.reveal_btn, self.remove_btn):
            buttons.addWidget(b)
        buttons.addStretch()
        row = QHBoxLayout(self)
        row.addWidget(self.icon, 0, Qt.AlignTop)
        row.addLayout(text, 1)
        row.addLayout(buttons)
        self.update_view()

    def _button(self, theme: str, fallback, tip: str, fn) -> QToolButton:
        b = QToolButton()
        b.setIcon(theme_icon(theme, fallback))
        b.setToolTip(tip)
        b.setAutoRaise(True)
        b.setIconSize(QSize(18, 18))
        b.clicked.connect(fn)
        return b

    def update_view(self) -> None:
        t = self.t
        active = t.active
        self.bar.setVisible(active)
        if active:
            if t.fraction is None:
                self.bar.setRange(0, 0)
            else:
                self.bar.setRange(0, 1000)
                self.bar.setValue(int(t.fraction * 1000))
        self.detail.setText(self._detail())
        color = {FAILED: "#dc2626", WAITING: "#d97706"}.get(t.status)
        self.detail.setStyleSheet(f"color: {color};" if color else "color: palette(placeholder-text);")
        self.stop_btn.setVisible(active)
        self.restart_btn.setVisible(active or t.can_resume)
        self.restart_btn.setToolTip(self._restart_tip())
        self.reveal_btn.setVisible(t.status == COMPLETED and t.kind == DOWNLOAD and t.local_path is not None)
        self.remove_btn.setVisible(not active)

    def _restart_tip(self) -> str:
        t = self.t
        if t.status == WAITING:
            return "Try to resume now"
        if t.can_resume:
            return "Resume where it stopped" if t.is_http else "Resume (files already transferred are skipped)"
        if t.is_http:
            return "Reset the connection and continue from where it is"
        if t.kind == UPLOAD and not t.is_folder:
            return "Reset the connection and resume (the file is uploaded again from the beginning)"
        return "Reset the connection and resume (files already transferred are skipped)"

    def _detail(self) -> str:
        t = self.t
        if t.status == RUNNING:
            parts = [f"{fmt_bytes_fixed(t.bytes)} of {fmt_bytes_fixed(t.total)}" if t.total > 0
                     else ("Moving…" if t.kind == MOVE else "Preparing…")]
            if t.speed > 0:
                parts.append(fmt_speed_fixed(t.speed))
            if t.eta:
                parts.append(f"{fmt_duration_fixed(float(t.eta))} left")
            if t.is_folder and t.files_total > 0:
                parts.append(f"{t.files_done} of {t.files_total} files")
            if t.attempts > 1:
                parts.append("restarted" if t.kind == UPLOAD and not t.is_folder else "resumed")
            s = " · ".join(parts)
            if t.is_folder and t.current_file:
                s += "\n" + t.current_file
            return s
        if t.status == WAITING:
            return "Connection lost. Resumes automatically when the server is reachable." + \
                (f" ({fmt_bytes_fixed(t.bytes)} done)" if t.bytes > 0 else "")
        if t.status == COMPLETED:
            elapsed = (t.finished or time.time()) - t.started
            s = "Moved" if t.kind == MOVE else "Done"
            if t.total > 0:
                s += f" · {fmt_bytes_fixed(t.total)}"
            if t.is_folder and t.files_total > 0:
                s += f" · {t.files_total} files"
            s += f" in {fmt_duration_fixed(elapsed)}"
            if t.total > 0 and elapsed > 0:
                s += f" · {fmt_speed_fixed(t.total / elapsed)} average"
            return s
        if t.status == CANCELLED:
            return "Stopped" + (f" after {fmt_bytes_fixed(t.bytes)}" if t.bytes > 0 else "") + " · can be resumed"
        return f"Failed: {t.error}"


class TransfersWindow(QWidget):
    def __init__(self, manager: TransferManager, settings: Settings) -> None:
        super().__init__()
        self.m, self.settings = manager, settings
        self.setWindowTitle("Transfers — nasse-browser")
        self.resize(560, 420)
        self.rows: dict[str, TransferRow] = {}

        self.list_widget = QWidget()
        self.list_layout = QVBoxLayout(self.list_widget)
        self.list_layout.setContentsMargins(6, 6, 6, 6)
        self.list_layout.addStretch()
        scroll = QScrollArea()
        scroll.setWidgetResizable(True)
        scroll.setHorizontalScrollBarPolicy(Qt.ScrollBarAlwaysOff)
        scroll.setWidget(self.list_widget)
        self.empty = QLabel("No transfers\n\nUploads, downloads and moves show up here.")
        self.empty.setAlignment(Qt.AlignCenter)
        self.empty.setStyleSheet("color: palette(placeholder-text);")

        self.auto_remove = QCheckBox("Remove completed automatically")
        self.auto_remove.setChecked(settings.get("auto_remove_completed"))
        self.summary = QLabel()
        self.stop_all = QPushButton("Stop All")
        self.clear = QPushButton("Clear")
        footer = QHBoxLayout()
        footer.addWidget(self.auto_remove)
        footer.addStretch()
        footer.addWidget(self.summary)
        footer.addWidget(self.stop_all)
        footer.addWidget(self.clear)

        lay = QVBoxLayout(self)
        lay.addWidget(self.empty, 1)
        lay.addWidget(scroll, 1)
        lay.addLayout(footer)
        self.scroll = scroll

        self.auto_remove.toggled.connect(self._toggle_auto_remove)
        self.stop_all.clicked.connect(manager.cancel_all)
        self.clear.clicked.connect(manager.clear_finished)
        manager.added.connect(self._add)
        manager.changed.connect(self._update)
        manager.removed.connect(self._remove)
        manager.totals_changed.connect(self._footer)
        settings.changed.connect(lambda key: key == "hide_moves" and self._refilter())
        for t in reversed(manager.transfers):
            self._add(t)
        self._footer()

    def _toggle_auto_remove(self, on: bool) -> None:
        self.settings.set("auto_remove_completed", on)
        if on:
            self.m.remove_completed()

    def _visible(self, t: Transfer) -> bool:
        return not (self.settings.get("hide_moves") and t.kind == MOVE)

    def _add(self, t: Transfer) -> None:
        row = TransferRow(t, self.m)
        self.rows[t.id] = row
        self.list_layout.insertWidget(0, row)
        row.setVisible(self._visible(t))
        self._footer()

    def _update(self, t: Transfer) -> None:
        row = self.rows.get(t.id)
        if row is not None and self.isVisible():
            row.update_view()

    def _remove(self, t: Transfer) -> None:
        row = self.rows.pop(t.id, None)
        if row is not None:
            row.deleteLater()
        self._footer()

    def _refilter(self) -> None:
        for t in self.m.transfers:
            if t.id in self.rows:
                self.rows[t.id].setVisible(self._visible(t))
        self._footer()

    def showEvent(self, e) -> None:
        for row in self.rows.values():
            row.update_view()
        super().showEvent(e)

    def _footer(self) -> None:
        shown = [t for t in self.m.transfers if self._visible(t)]
        self.empty.setVisible(not shown)
        self.scroll.setVisible(bool(shown))
        if self.m.waiting_for_connection:
            self.summary.setText("Waiting for connection…")
        elif self.m.active_count:
            self.summary.setText(f"{self.m.active_count} active · {fmt_speed_fixed(self.m.total_speed)}")
        else:
            self.summary.setText("")
        self.stop_all.setVisible(self.m.active_count > 1)
        self.clear.setEnabled(any(not t.active for t in shown))
