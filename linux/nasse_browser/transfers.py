"""Transfers: rclone jobs and resumable downloads, their progress, resuming after a lost
connection, streams to media players, and the Transfers window."""
from __future__ import annotations

import subprocess
import time
import uuid
from dataclasses import replace
from pathlib import Path

from PySide6.QtCore import QObject, QSize, Qt, QTimer, Signal
from PySide6.QtGui import QColor, QLinearGradient, QPainter, QPainterPath, QPalette
from PySide6.QtWidgets import (QCheckBox, QFrame, QHBoxLayout, QLabel, QProgressBar, QPushButton,
                               QScrollArea, QSizePolicy, QStyle, QToolButton, QVBoxLayout, QWidget)

from . import applog
from .checks import (BOTH, OFFLINE, STOPPED, UNAVAILABLE, UNKNOWN, Checksums, CopiedFile, Copies, finished_runs, is_replaced, is_skipped,
                     list_differences, local_files, modification_dates, modified, server_files, start_runs, symbolic_links, walk)
from .connection import Connection
from .copyplan import CopyPlan, LocalLinks, NameTree, Part, inside, link_rules, takes_names_for_same
from .dsm import Stopped
from .foldersizes import FolderSizes
from .httpdownload import HTTPDownload, NetworkError, discard_partial
from .icons import file_icon, theme_icon
from .rclone import RcClient, RcError, tidy
from .settings import Settings
from .streamrelay import StreamRelay
from .util import (Cancel, fmt_bytes, fmt_bytes_fixed, fmt_count, fmt_duration, fmt_duration_fixed, fmt_speed_fixed,
                   in_parallel, nfc, on_main, rdisplay, reveal_in_file_manager, rfs, rname, run_async, run_thread,
                   tilde, with_port)

UPLOAD, DOWNLOAD, MOVE, COPY = "upload", "download", "move", "copy"
STREAM = "stream"       # a file playing in a media player: it runs while the player reads
RUNNING, WAITING, COMPLETED, CANCELLED, FAILED = "running", "waiting", "completed", "cancelled", "failed"
VERIFYING = "verifying"     # copied; the copy is being compared with the original
_VERBS = {UPLOAD: "Upload", DOWNLOAD: "Download", MOVE: "Move", COPY: "Copy", STREAM: "Stream"}
# How long a player may have no connection open before its stream counts as finished:
CONNECT_LIMIT = 120     # starting, or reconnecting after a reset (players first use up what they have buffered)
CLOSED_LIMIT = 10       # after it closed the file (some players pause between requests)


class Transfer:
    def __init__(self, kind: str, name: str, is_folder: bool, source: str, destination: str,
                 local_path: Path | None, engine: tuple, is_preview: bool = False) -> None:
        self.id = uuid.uuid4().hex
        self.kind, self.name, self.is_folder = kind, name, is_folder
        self.source, self.destination, self.local_path = source, destination, local_path
        # ("job", method, params), ("http", remote_path) or ("stream", remote_path, player_command)
        self.engine = engine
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
        self.job_group = ""             # where rclone counts what it copies
        self.next_jobs: list[tuple[str, dict]] = []     # what to start when the job is done (see start_runs())
        self.http: HTTPDownload | None = None
        self.cancel_requested = self.restart_requested = self.paused_for_connection = False
        self.poll_failures = 0
        self.auto_retries = 0
        self.polling = False
        self.last_progress = time.monotonic()
        self._sample: tuple[float, int] | None = None
        self.callbacks: list = []       # fn(ok: bool) after each outcome
        self.is_preview = is_preview    # downloaded to a temporary folder for a space-bar preview
        self.remove_when_stopped = False
        self.run_number = 0             # changes with every run
        self.run_started = time.time()
        # Comparing the copy with the original afterwards.
        self.copies: Copies | None = None       # (None for moves: then the original is gone)
        self.copied: float | None = None        # when everything was copied (None: it has to be done, or done again)
        self.announced = False                  # the callbacks have run already, before verifying
        self.verify_cancel: Cancel | None = None
        self.checking_list = False              # folders: comparing which files are there
        self.is_complete = False                # folders: all files are there, with the right size
        # Symbolic links in an uploaded folder; those are never copied. When a download is merged: those
        # that were on this computer, which it doesn't look behind.
        self.skipped_links = 0
        self.verified: set[CopiedFile] = set()  # already compared, and the same
        self.different: list[str] = []          # not the same: only these are copied again
        self.verified_files = self.files_to_verify = self.verified_bytes = self.bytes_to_verify = 0
        self.is_verified = False                # compared, and all the same
        self.not_verified = ""                  # copied, but why it couldn't be compared
        # Merging: the files that weren't there before, which are the ones it copies (None: not known yet),
        # and those that were there and aren't the same. The latter are left alone.
        self.added: set[str] | None = None
        self.looking_for_missing = False
        # Replacing: when the files were modified that were there before. Resuming skips those that aren't the same
        # ones any more. (None: not known yet.)
        self.before: dict[str, str] | None = None
        self.existing_differ: list[str] = []
        # Folders: which parts are copied by themselves (None: not known yet), and files that can't be in the copy,
        # because another one's name looks the same (see CopyPlan).
        self.plan: CopyPlan | None = None
        self.given_plan: CopyPlan | None = None
        self.left_out: list[str] = []
        # Streams. The relay stays open after the stream goes idle, so pressing play again in the
        # player just works.
        self.relay: StreamRelay | None = None
        self.connections = 0            # the player's open connections
        self.interrupted = False        # the server can't be reached at the moment
        self.idle_since = time.monotonic()
        self.idle_limit = CONNECT_LIMIT

    @property
    def is_http(self) -> bool:
        return self.engine[0] == "http"

    @property
    def is_stream(self) -> bool:
        return self.kind == STREAM

    @property
    def running(self) -> bool:
        return self.status == RUNNING

    @property
    def active(self) -> bool:
        return self.status in (RUNNING, WAITING, VERIFYING)

    @property
    def is_folder_copy(self) -> bool:
        """Afterwards the original is still there to compare with (not so for moves)."""
        return self.is_folder and self.kind in (UPLOAD, DOWNLOAD, COPY)

    @property
    def adds_only(self) -> bool:
        """Only adds files that aren't there yet ("Merge"). Those that are may differ."""
        return self.engine[0] == "job" and bool((self.engine[2].get("_config") or {}).get("IgnoreExisting"))

    @property
    def replaces(self) -> bool:
        """Overwrites the files of a folder that is there ("Replace"), also those with the same size, which rclone
        would skip."""
        return (self.is_folder_copy and self.given_plan is None and self.engine[0] == "job"
                and bool((self.engine[2].get("_config") or {}).get("IgnoreTimes")))

    @property
    def needs_attention(self) -> bool:
        """Done, but there's something to look at."""
        return bool(self.not_verified or self.existing_differ or self.left_out)

    @property
    def server_paths(self) -> list[str]:
        """What it copies to or from on the server."""
        if self.is_http:
            return [] if self.is_preview else [self.engine[1]]
        if self.is_stream:
            return []
        params, out = self.engine[2], []
        for side in ("dst",) if self.kind == COPY else ("src", "dst"):
            fs = params.get(side + "Fs") or ""
            if fs.startswith(rfs()):
                out.append("/".join(p for p in (fs[len(rfs()):], params.get(side + "Remote")) if p))
        return out

    @property
    def can_resume(self) -> bool:
        # A finished stream (the player closed it) can be opened again.
        return self.status in (FAILED, CANCELLED) or (self.is_stream and self.status == COMPLETED)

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
        self.run_number += 1
        self.run_started = time.time()
        self.copied, self.announced = None, False
        self.is_verified = self.is_complete = self.looking_for_missing = self.checking_list = False
        self.not_verified, self.existing_differ, self.left_out = "", [], []
        self.next_jobs = []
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

    def apply_stream(self, received: int, interval: float) -> None:
        """Adds what the player has read since the last call, `interval` seconds ago."""
        if received:
            self.last_progress = time.monotonic()
        self.bytes += received
        average = self.speed * 0.7 + received / interval * 0.3
        self.speed = 0.0 if average < 1000 else average    # fades out while the player has enough buffered

    @property
    def fraction(self) -> float | None:
        if self.status == VERIFYING:        # (how far a single file is, the server doesn't tell)
            return min(1.0, self.verified_bytes / self.bytes_to_verify) \
                if self.files_to_verify > 1 and self.bytes_to_verify > 0 else None
        return min(1.0, self.bytes / self.total) if self.total > 0 else None


class TransferManager(QObject):
    added = Signal(object)
    changed = Signal(object)
    removed = Signal(object)
    totals_changed = Signal()
    show_window = Signal()
    connection_restored = Signal()

    def __init__(self, conn: Connection, settings: Settings, sizes: FolderSizes, checksums: Checksums) -> None:
        super().__init__()
        self.conn, self.settings, self.sizes, self.checksums = conn, settings, sizes, checksums
        self.transfers: list[Transfer] = []
        self.waiting_for_connection = False
        self._poll = QTimer(self)
        self._poll.setInterval(500)
        self._poll.timeout.connect(self._poll_all)
        self._monitor = QTimer(self)
        self._monitor.setInterval(5000)
        self._monitor.timeout.connect(self._check_connection)
        self._monitor_busy = False
        self._streams_updated = time.monotonic()
        conn.server_unreachable.connect(self._pause_stalled)
        conn.data_flowing = self.moving_data
        conn.active_transfers = lambda: sum(1 for t in self.transfers if t.active and not (t.is_stream or t.is_preview))
        conn.cancel_transfers = self.cancel_all

    # ---------------------------------------------------------------- totals

    @property
    def active_count(self) -> int:
        """Running or waiting transfers. Streams are counted separately: nothing is lost by quitting."""
        return sum(1 for t in self.transfers if t.active and not t.is_stream)

    @property
    def stream_count(self) -> int:
        return sum(1 for t in self.transfers if t.active and t.is_stream)

    @property
    def active_summary(self) -> str:
        """"2 transfers, 1 stream" for the status bar."""
        counts = ((self.active_count, "transfer"), (self.stream_count, "stream"))
        return ", ".join(f"{n} {word}{'s' if n != 1 else ''}" for n, word in counts if n)

    @property
    def total_speed(self) -> float:
        return sum(t.speed for t in self.transfers if t.running)

    # Live speeds of running downloads / uploads (moves on the server don't pass through here).
    @property
    def download_speed(self) -> float:
        return sum(t.speed for t in self.transfers if t.running and t.kind in (DOWNLOAD, STREAM))

    @property
    def upload_speed(self) -> float:
        return sum(t.speed for t in self.transfers if t.running and t.kind == UPLOAD)

    @property
    def only_verifying(self) -> bool:
        """Nothing is moving any more: copies are only being compared."""
        return any(t.status == VERIFYING for t in self.transfers) and not any(t.running for t in self.transfers)

    @property
    def transferring_data(self) -> bool:
        return any(t.running and t.kind in (DOWNLOAD, UPLOAD) for t in self.transfers)

    # ---------------------------------------------------------------- starting

    def start_job(self, kind: str, name: str, is_folder: bool, source: str, destination: str,
                  method: str, params: dict, local_path: Path | None = None, on_finish=None,
                  copies: Copies | None = None, quietly: bool = False, is_preview: bool = False,
                  plan: CopyPlan | None = None) -> Transfer:
        """`copies`: what to compare afterwards. `quietly`: doesn't open the Transfers window. `plan`: how to copy the
        folder, if that's known already."""
        t = Transfer(kind, name, is_folder, source, destination, local_path, ("job", method, params), is_preview)
        t.copies, t.given_plan = copies, plan
        return self._add(t, on_finish, quietly)

    def start_file_download(self, remote_path: str, dest: Path, on_finish=None, copies: Copies | None = None,
                            quietly: bool = False, is_preview: bool = False) -> Transfer:
        """Single file to exactly `dest`, resumable byte by byte. Falls back to an rclone copy
        job if this rclone can't stream (older than 1.70)."""
        destination = "Preview" if is_preview else tilde(dest)
        if not self.conn.streaming_supported:
            return self.start_job(DOWNLOAD, rname(remote_path), False, rdisplay(remote_path), destination,
                                  "operations/copyfile",
                                  {"srcFs": rfs(), "srcRemote": remote_path, "dstFs": str(dest.parent),
                                   "dstRemote": dest.name}, dest, on_finish, copies, quietly, is_preview)
        t = Transfer(DOWNLOAD, rname(remote_path), False, rdisplay(remote_path), destination, dest,
                     ("http", remote_path), is_preview)
        t.copies = copies
        return self._add(t, on_finish, quietly)

    def is_taken(self, dest: Path, remote_path: str) -> bool:
        """Whether another download uses this name: it's only there when it's complete. One that was stopped keeps its
        name too, unless it's the same file: then the new one continues it."""
        def key(p) -> str:
            return nfc(nfc(str(p)).casefold())
        return any(t.kind == DOWNLOAD and t.local_path is not None and key(t.local_path) == key(dest)
                   and (t.active or (t.can_resume and t.source != rdisplay(remote_path))) for t in self.transfers)

    def cancel_and_remove(self, t: Transfer) -> None:
        """For previews that aren't wanted any more."""
        t.remove_when_stopped = True
        self.cancel(t)

    def _add(self, t: Transfer, on_finish, quietly: bool = False) -> Transfer:
        if on_finish:
            t.callbacks.append(on_finish)
        self.transfers.insert(0, t)
        applog.log.info(f"{t.describe()}: started")
        self.added.emit(t)
        # (A preview's window would take the keyboard away from the list.)
        if self.settings.get("auto_show_transfers") and t.kind != MOVE and not t.is_preview and not quietly:
            self.show_window.emit()
        self._run(t)
        return t

    # ---------------------------------------------------------------- streams

    def stream(self, remote_paths: list[str], command: list[str], on_error=None) -> None:
        """Opens files in a media player and lists them as streams. Files that are already listed
        are used again and move to the top."""
        streams: list[Transfer] = []
        for path in reversed(remote_paths):    # so the first file, which plays first, ends up on top
            engine = ("stream", path, command)
            t = next((t for t in self.transfers if t.engine == engine), None)
            if t is None:
                t = Transfer(STREAM, rname(path), False, rdisplay(path), player_name(command), None, engine)
            else:
                self.transfers.remove(t)
                self.removed.emit(t)
            self.transfers.insert(0, t)
            self.added.emit(t)
            streams.insert(0, t)
        if self.settings.get("auto_show_transfers"):
            self.show_window.emit()
        self._open_streams(streams, command, on_error)

    def _open_streams(self, streams: list[Transfer], command: list[str], on_error=None) -> None:
        had_relay = {t.id for t in streams if t.relay}
        for t in streams:
            t.prepare_run()
            t.error = ""
            t.idle_since, t.idle_limit = time.monotonic(), CONNECT_LIMIT
            applog.log.info(f"{t.describe()}: started")
            self._changed(t)
        self._start_polling()
        self._totals()

        def failed(e) -> None:
            # A file that was opened before may still be playing: leave its connection alone.
            for t in streams:
                if t.running and t.connections == 0:
                    if t.id not in had_relay:
                        self._close_relay(t)
                    self._finish(t, FAILED, str(e))
            if on_error:
                on_error(e)

        def got_urls(urls) -> None:
            # Streams may have been ended meanwhile.
            args = [self._player_url(t, url) for t, url in zip(streams, urls) if t.running]
            if not args:
                return
            try:
                subprocess.Popen(command + args, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                 stderr=subprocess.DEVNULL, start_new_session=True)
            except OSError as e:
                failed(e)

        run_async(lambda: [self.conn.stream_url(t.engine[1]) for t in streams], got_urls, failed)

    def _player_url(self, t: Transfer, url: str) -> str:
        """The URL the player gets: rclone's stream URL, but through the app's own relay."""
        if t.relay is None:
            path = t.engine[1]
            # The relay and the transfer keep each other alive until _close_relay(), also when the
            # row is removed from the list: the player may still come back to the file.
            t.relay = StreamRelay(lambda: self.conn.stream_url(path),
                                  lambda n: on_main(lambda: self._player_connections(t, n)))
        return with_port(url, t.relay.port)

    @staticmethod
    def _close_relay(t: Transfer) -> None:
        if t.relay:
            t.relay.stop()
        t.relay, t.connections = None, 0

    def _player_connections(self, t: Transfer, count: int) -> None:
        if t.relay is None:
            return
        before, t.connections = t.connections, count
        if count == 0 and before > 0:
            t.idle_since = time.monotonic()
        elif count > before:
            t.idle_limit = CLOSED_LIMIT
            if not t.running:                  # played again after it went idle
                t.status, t.finished, t.error = RUNNING, None, ""
                if t not in self.transfers:
                    self.transfers.insert(0, t)
                    self.added.emit(t)
                self._start_polling()
        self._changed(t)
        self._totals()

    def _update_streams(self) -> None:
        """Updates the running streams, and marks those the player has closed as finished."""
        now = time.monotonic()
        interval, self._streams_updated = max(0.1, now - self._streams_updated), now
        c = self.conn
        online = c.is_connected and c.reachable
        for t in [t for t in self.transfers if t.is_stream and t.running]:
            if t.relay:
                t.apply_stream(t.relay.take_received(), interval)
            t.interrupted = not online
            if t.connections:
                continue
            if not online:
                # Interrupted, not finished: the player gets time to come back once the server does.
                t.idle_since, t.idle_limit = now, CONNECT_LIMIT
            elif now - t.idle_since > t.idle_limit and c.last_check and time.time() - c.last_check < now - t.idle_since:
                # (The server has answered since the player left, so it wasn't a lost connection.)
                self._finish(t, COMPLETED)

    def _start_polling(self) -> None:
        if not self._poll.isActive():
            self._streams_updated = time.monotonic()
            self._poll.start()

    def _run(self, t: Transfer) -> None:
        if t.is_stream:
            self._open_streams([t], t.engine[2])       # a failure shows in the list
            return
        if t.copied is not None:            # only the comparison was interrupted
            self._start_verifying(t)
            return
        t.prepare_run()
        self._changed(t)
        run = t.run_number
        if t.engine[0] == "job":
            _, method, params = t.engine
            client = self.conn.client
            if client is None:
                self._handle_failure(t, "Not connected to rclone.")
                return

            looks_first = t.adds_only and t.added is None
            t.looking_for_missing = looks_first and t.is_folder

            def not_wanted() -> bool:
                return t.run_number != run or not t.running or t.cancel_requested or t.restart_requested

            def start():
                plan = CopyPlan()
                if t.is_folder:
                    plan = t.given_plan or self._make_plan(t, method, params, client, not_wanted)
                    if not_wanted():
                        raise Stopped()
                    t.plan, t.left_out = plan, list(plan.left_out)
                if looks_first:
                    added = set(list_differences(plan, params, client, not_wanted)[0])
                    if not_wanted():
                        raise Stopped()
                    t.added = added
                t.looking_for_missing = False
                not_replaced = None
                if t.replaces and not t.different:
                    now = modification_dates(params, client, not_wanted)
                    if t.before is not None:
                        same_size = list_differences(plan, params, client, not_wanted, matching=True)[2]
                        not_replaced = [f for f in same_size if not is_replaced(f, t.before, now)]
                    if not_wanted():
                        raise Stopped()
                    if t.before is None:
                        t.before = now
                # Damaged copies can have the right size, and then rclone would skip them.
                config = {"IgnoreTimes": True} if t.different else dict(params.get("_config") or {})
                if plan.standard_names:
                    config["NameTransform"] = ["all,nfc"]
                p = {**params, "_config": config} if config else params
                runs = plan.runs(p, t.different) if t.is_folder else [(Part(), p)]
                if not_replaced is not None:
                    # First the files that aren't there or have another size, and then the rest of the others.
                    others = plan.runs(p, not_replaced) if not_replaced else []
                    skipping = {k: v for k, v in config.items() if k != "IgnoreTimes"}
                    runs = plan.runs({**params, "_config": skipping}) + others
                if not runs:
                    raise RcError("What’s left to copy is behind symbolic links on this computer. They aren’t followed.")
                return start_runs(client, method, runs)

            def started(r):
                job, following = r
                if t.run_number != run or not t.running:       # waiting for the connection meanwhile
                    run_async(lambda: client.call("job/stop", {"jobid": job}, quiet=True))
                    return
                t.job_id, t.next_jobs = job, following
                t.job_group = following[0][1]["_group"] if following else f"job/{job}"
                if t.cancel_requested or t.restart_requested:
                    run_async(lambda: client.call("job/stop", {"jobid": t.job_id}, quiet=True))
                self._poll.start()
                # Check once right away: server-side moves often finish within milliseconds.
                QTimer.singleShot(100, lambda: t.running and not t.polling and t.job_id and self._poll_job(t))

            def failed(e):
                if t.run_number != run or not t.running:
                    return
                if t.restart_requested and not t.cancel_requested:
                    self._rerun(t)
                else:
                    self._handle_failure(t, str(e))

            (run_thread if t.is_folder else run_async)(start, started, failed)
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
        elif t.remove_when_stopped:         # not wanted any more, even if it just finished
            self._finish(t, CANCELLED)
        elif err is None:
            self._copy_finished(t)
        elif t.cancel_requested:
            self._finish(t, CANCELLED)
        elif isinstance(err, NetworkError) and t.auto_retries < 3:
            t.auto_retries += 1        # a dropped connection that may be back right away
            self._handle_failure(t, str(err), retry_if_reachable=True)
        else:
            self._handle_failure(t, str(err))

    # ---------------------------------------------------------------- control

    def cancel(self, t: Transfer) -> None:
        if t.status == VERIFYING or (t.status == WAITING and t.copied is not None):
            t.not_verified = "stopped"
            self._finish(t, COMPLETED)          # the copying itself is done
        elif t.status == WAITING:
            self._finish(t, CANCELLED)
        elif t.running and t.is_stream:
            self._close_relay(t)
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
        if t.is_stream:
            if t.running:
                applog.log.info(f"{t.describe()}: connection reset")
                t.speed, t.idle_since, t.idle_limit = 0.0, time.monotonic(), CONNECT_LIMIT
                if t.relay:
                    t.relay.reset()
                self._changed(t)
            else:
                self._run(t)
        elif t.running:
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
        overwrites = t.kind == UPLOAD and t.engine[0] == "job" and bool((t.engine[2].get("_config") or {}).get("IgnoreTimes"))
        if (t.kind in (MOVE, COPY) or overwrites) and t.copied is None and self.settings.get("read_only"):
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
        for t in [t for t in self.transfers if t.status == COMPLETED and not t.needs_attention]:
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
        if not t.running and t.status != VERIFYING:
            return
        if t.verify_cancel:
            t.verify_cancel.set()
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
            if t.running and not t.is_stream and not (t.cancel_requested or t.restart_requested or t.paused_for_connection) \
                    and now - t.last_progress > 8:
                t.paused_for_connection = True
                applog.log.warn(f"{t.describe()}: no data and the server isn't answering. Waiting for the connection…")
                if t.http:
                    t.http.cancel()
                self._stop_job(t)
                if t.http is None and t.job_id is None:
                    self._enter_waiting(t, "Connection lost")
        for t in self.transfers:
            if t.status == VERIFYING and t.checking_list:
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
        self._update_streams()
        for t in self.transfers:
            if not t.running:
                continue
            busy = True
            if t.is_http or t.is_stream or t.job_id is None or t.polling:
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
        group = {"group": t.job_group}

        def fetch():
            status = client.call("job/status", {"jobid": job}, quiet=True)
            try:
                stats = client.call("core/stats", group, quiet=True)
            except RcError:
                stats = None
            if status.get("finished") and not t.next_jobs:
                try:
                    client.call("core/stats-delete", group, quiet=True)
                except RcError:
                    pass
            return status, stats

        def done(result, moved=None):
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
            # (Several runs together are a success even if none of them was.)
            results = (status.get("output") or {}).get("results") or []
            error = status.get("error") or next((r["error"] for r in results if isinstance(r.get("error"), str)), "")
            stopping = t.cancel_requested or t.restart_requested or t.paused_for_connection
            # rclone calls it a success too when it was stopped while it was still listing the files. If it's really
            # done, Resume finds out quickly. But a folder that has been moved isn't there any more to resume.
            unsure = bool(stopping and t.is_folder and status.get("success"))
            if unsure and moved is None:
                self._is_moved(t, lambda moved: done(result, moved))
                return
            succeeded = status.get("success") and not error and (moved or not unsure)
            if t.remove_when_stopped:
                self._finish(t, CANCELLED)
            elif succeeded and t.next_jobs and not stopping:
                self._start_next(t)
            elif succeeded and not t.next_jobs:
                self._remove_empty(t, lambda: self._copy_finished(t))
            elif t.paused_for_connection and not t.cancel_requested:
                self._enter_waiting(t, "Connection lost")
            elif t.restart_requested and not t.cancel_requested:
                self._rerun(t)
            elif t.cancel_requested:
                self._finish(t, CANCELLED)
            else:
                self._handle_failure(t, tidy(error or "Transfer failed."))

        def failed(e):
            t.polling = False
            t.poll_failures += 1
            if (isinstance(e, RcError) and e.not_found) or t.poll_failures > 20:
                self._handle_failure(t, str(e))

        run_async(fetch, done, failed)

    def _start_next(self, t: Transfer) -> None:
        """The next part of a folder, with versions of rclone that can't run several at once."""
        client, (method, params), run = self.conn.client, t.next_jobs.pop(0), t.run_number
        t.polling = True

        def started(r):
            t.polling = False
            job = r.get("jobid")
            if t.run_number == run and t.running:
                t.job_id = job
            if t.run_number != run or not t.running or t.cancel_requested or t.restart_requested or t.paused_for_connection:
                run_async(lambda: client.call("job/stop", {"jobid": job}, quiet=True))

        def failed(e):
            t.polling = False
            if t.run_number == run and t.running:
                self._handle_failure(t, str(e))

        run_async(lambda: client.call(method, params), started, failed)

    def _is_moved(self, t: Transfer, then) -> None:
        """Whether a folder that is moved isn't in its old place any more."""
        source, client = t.engine[2].get("srcFs") or "", self.conn.client
        folder = source[len(rfs()):]
        if t.kind != MOVE or t.next_jobs or not folder or client is None:
            then(False)
            return
        t.polling = True
        run_async(lambda: not client.call("operations/stat", {"fs": rfs(), "remote": folder}, timeout=15,
                                      quiet=True).get("item"),
                  then, lambda e: then(False))

    def _remove_empty(self, t: Transfer, then) -> None:
        """After moving a folder in parts, empty folders can be left of it. (Only empty ones are removed.)"""
        source = t.engine[2].get("srcFs") or ""
        folder, client, job = source[len(rfs()):], self.conn.client, t.job_id
        if t.kind != MOVE or not t.plan or len(t.plan.parts) < 2 or not folder or client is None:
            then()
            return
        t.polling = True

        def done(_):
            t.polling = False
            if t.job_id == job and t.running:
                then()

        run_async(lambda: client.call("operations/rmdirs", {"fs": rfs(), "remote": folder}, quiet=True), done, done)

    # ---------------------------------------------------------------- folders whose names are written differently

    @staticmethod
    def _make_plan(t: Transfer, method: str, params: dict, client: RcClient, stopped) -> CopyPlan:
        """Blocks. Looks for folders whose names are written differently on the two sides."""
        source, copy, root = params["srcFs"], params["dstFs"], rfs()

        def on_server(fs: str, folders_only: bool) -> list[tuple[str, bool]] | None:
            """None: the folder isn't there."""
            folder = fs[len(root):]
            if folder and not client.call("operations/stat", {"fs": root, "remote": folder}).get("item"):
                return None
            out = finished_runs(client, "operations/list", [(Part(), {
                "fs": root, "remote": folder, "_config": {"Checkers": 16},
                "opt": {"recurse": True, "dirsOnly": folders_only, "noModTime": True, "noMimeType": True}})], stopped)[0]
            if out.get("error"):
                raise RcError(tidy(out["error"]))
            return [(inside(folder, e["Path"]), bool(e.get("IsDir"))) for e in out.get("list") or [] if e.get("Path")]

        if source.startswith(root):
            # A move to a new place just renames the folder.
            if method == "sync/move" and on_server(copy, True) is None:
                return CopyPlan()
            items = on_server(source, False) or []
            if all(p.isascii() for p, _ in items):
                return CopyPlan()
        else:
            items = [(n, e.is_dir(follow_symlinks=False)) for n, e in walk(source)
                     if not e.is_symlink() and not is_skipped(e.name)]
            # (Files with a different name are found by rclone.)
            if all(p.isascii() for p, is_dir in items if is_dir) and not NameTree(p for p, _ in items).has_lookalikes:
                return CopyPlan(standard_names=True)
        same_names = False
        files: list[str] = []           # (uploads replace the one with the standard name anyway)
        if copy.startswith(root):
            found = on_server(copy, t.kind == UPLOAD) or []
            there, files = [p for p, is_dir in found if is_dir], [p for p, _ in found]
        else:
            same_names = NameTree(p for p, _ in items).has_lookalikes and takes_names_for_same(copy)
            # (With the links to folders: what's behind them is left out, see download_to().)
            found = [(n, e.is_dir()) for n, e in walk(copy)]
            there, files = [n for n, is_dir in found if same_names or is_dir], [n for n, _ in found]
        plan = CopyPlan.make(items, NameTree(there), t.kind == UPLOAD, same_names, NameTree(files))
        n = len(plan.parts) - 1
        if n:
            applog.log.add_threadsafe(applog.INFO, "App", f"“{t.name}”: {n} folder{' has a name' if n == 1 else 's have names'} "
                                      "with letters like “ä” stored in another way in the source or the copy, or twice. "
                                      f"Copying {'it' if n == 1 else 'them'} separately")
        for f in plan.left_out[:20]:
            applog.log.add_threadsafe(applog.WARNING, "App", f"“{f}” in “{t.name}” isn’t copied: another file’s name looks the "
                                      "same, and this disk can’t have both")
        return plan

    # ---------------------------------------------------------------- comparing copies with the originals

    def _copy_finished(self, t: Transfer) -> None:
        self.sizes.touched(t.server_paths)
        if not (self._compares_lists(t) or self._compares_checksums(t)):
            self._finish(t, COMPLETED)
            return
        t.copied, t.different = time.time(), []
        # The files are there: show them in the browser. (Of a folder download, first check that they are.)
        if t.kind != DOWNLOAD or not self._compares_lists(t):
            self._announce(t)
        self._start_verifying(t)

    @staticmethod
    def _announce(t: Transfer) -> None:
        if not t.announced:
            t.announced = True
            for cb in list(t.callbacks):
                cb(True)

    def _compares_lists(self, t: Transfer) -> bool:
        return t.is_folder_copy and (t.adds_only or self.settings.get("verify_folders"))

    def _compares_checksums(self, t: Transfer) -> bool:
        return t.copies is not None and self.settings.get("verify_transfers")

    def _start_verifying(self, t: Transfer) -> None:
        t.cancel_requested = t.restart_requested = t.paused_for_connection = False
        t.error, t.finished, t.speed, t.eta, t.current_file = "", None, 0.0, None, None
        t.verified_files = t.files_to_verify = t.verified_bytes = t.bytes_to_verify = 0
        t.checking_list = self._compares_lists(t)
        t.status = VERIFYING
        t.verify_cancel = cancel = Cancel()
        applog.log.info(f"{t.describe()}: copied, verifying…")
        self._changed(t)
        self._totals()

        def crashed(e: Exception) -> None:
            if self._still_verifying(t, cancel):
                t.not_verified = str(e) or type(e).__name__
                self._finish(t, COMPLETED)

        run_thread(lambda: self._verify(t, cancel), None, crashed)

    @staticmethod
    def _still_verifying(t: Transfer, cancel: Cancel) -> bool:
        return t.verify_cancel is cancel and not cancel.is_set() and t.status == VERIFYING

    def _verify(self, t: Transfer, cancel: Cancel) -> None:
        """Runs in a thread of its own; everything it finds is written down in the main thread."""

        def later(fn) -> None:
            on_main(lambda: self._still_verifying(t, cancel) and fn())

        def end(status: str, not_verified: str = "", message: str = "") -> None:
            def do():
                t.not_verified = not_verified
                self._finish(t, status, message)
            later(do)

        def offline() -> None:
            later(lambda: self._enter_waiting(t, "Connection lost"))

        existing_differ: list[str] = []
        if t.checking_list:
            result, value, existing_differ = self._compare_lists(t, cancel)
            if cancel.is_set():
                return
            if result == OFFLINE:
                offline()
                return
            if result == "gone":
                end(COMPLETED, "The copy isn’t there any more. It was moved, renamed or deleted.")
                return
            if result == UNKNOWN:
                end(COMPLETED, f"The list of files couldn’t be compared: {value}")
                return
            if result == "missing":
                def missing(names=value):
                    t.copied = None
                    if t.adds_only:         # (merging again would leave incomplete ones as they are)
                        t.different = names
                    for name in names[:20]:
                        applog.log.warn(f"“{name}” in “{t.name}” is missing or incomplete in the copy")
                    # (Not copied again automatically: someone may have deleted or moved them just now.)
                    self._finish(t, FAILED, f"“{names[0]}” is missing or incomplete in the copy. Resume copies it again."
                                 if len(names) == 1 else f"{fmt_count(len(names))} files are missing or incomplete in the "
                                 f"copy, e.g. “{names[0]}”. Resume copies them again.")
                later(missing)
                return

            def complete():
                t.checking_list, t.is_complete, t.existing_differ = False, not t.left_out, existing_differ
                if self._compares_checksums(t):
                    self._announce(t)
                self._changed(t)
            later(complete)

        if not self._compares_checksums(t):
            end(COMPLETED)
            return
        try:
            files = self._copied_files(t)
        except RcError as e:
            if self.conn.probe() is None:
                offline()
            else:
                end(COMPLETED, f"The files couldn’t be listed: {e}")
            return
        self._verify_checksums(t, cancel, files, set(existing_differ), later, end, offline)

    def _verify_checksums(self, t: Transfer, cancel: Cancel, files: list[CopiedFile], other_size: set[str],
                          later, end, offline) -> None:
        left = [f for f in files if f not in t.verified and f.name not in other_size]
        total = sum(f.size for f in files)

        def begin():
            t.files_to_verify, t.verified_files = len(files), len(files) - len(left)
            t.bytes_to_verify, t.verified_bytes = total, total - sum(f.size for f in left)
            self._changed(t)
        later(begin)

        started, added = t.run_started, t.added or set()
        different: list[str] = []
        differ_before: list[str] = []       # merging: these were there already
        unknown: list[tuple[str, str]] = []
        edited = 0
        no_more = Cancel(cancel)            # nothing can be compared (now)
        why: list[tuple] = []

        def handle(f: CopiedFile, result: tuple) -> None:
            nonlocal edited
            if result[0] == "same":
                pass
            elif result[0] == "different" and t.adds_only and f.name not in added:
                differ_before.append(f.name)
            elif result[0] == "different":
                different.append(f.name)
                edited += result[1]
                applog.log.add_threadsafe(applog.ERROR, "App", f"The copy “{f.copy.display}” isn’t the same as the original" + (
                    ", which was changed after the upload began" if result[1] else ": the MD5 checksums differ"))
            elif result[0] == UNKNOWN:
                unknown.append((f.name, result[1]))
                applog.log.add_threadsafe(applog.WARNING, "App", f"“{f.copy.display}” couldn’t be verified: {result[1]}")
            elif result[0] in (UNAVAILABLE, OFFLINE):
                why.append(result)
                no_more.set()
                return
            else:
                return

            def progress():
                if result[0] == "same":
                    t.verified.add(f)
                t.verified_files += 1
                t.verified_bytes += f.size
                t.current_file = f.name
                self._changed(t)
            later(progress)

        in_parallel(left, 3, lambda f: self._check(f, started, no_more), handle, no_more.is_set)
        if cancel.is_set():
            return
        if any(r[0] == OFFLINE for r in why):
            offline()
            return
        if different:
            verb = {UPLOAD: "uploads", DOWNLOAD: "downloads"}.get(t.kind, "copies")
            local = t.copies.copy.is_local
            place = "on this computer" if local else "on the server"
            if not t.is_folder:
                what = f"The copy {place} isn’t the same as the original"
            elif len(different) == 1:
                what = f"The copy of “{different[0]}” {place} isn’t the same as the original"
            else:
                what = f"{len(different)} of {len(files)} copies {place} aren’t the same as the originals"
            if edited:
                what += f" ({'' if edited == len(different) else f'{edited} '}changed on this computer after the upload began)"

            def differs():
                t.copied, t.different = None, different
                self._finish(t, FAILED, f"{what}. Resume {verb} {'it' if len(different) == 1 else 'them'} again.")
            later(differs)
            return

        def same():
            t.existing_differ = t.existing_differ + sorted(differ_before)
            if why:
                t.not_verified = why[0][1]
            elif unknown:
                name, reason = unknown[0]
                t.not_verified = f"{len(unknown)} of {len(files)} files, e.g. “{name}”: {reason}" if t.is_folder else reason
            else:
                t.is_verified = bool(files) and not t.existing_differ
            self._finish(t, COMPLETED)
        later(same)

    def _compare_lists(self, t: Transfer, cancel: Cancel) -> tuple:
        """Whether every file of a folder is in the copy, with the same size. (Other files in the copy don't
        matter.) Returns the result, the names or the reason, and what differed before a merge."""
        params = t.engine[2]
        if t.copies and t.copies.original.is_local:
            t.skipped_links = len(symbolic_links(t.copies.original.path))
        elif t.kind == DOWNLOAD:
            t.skipped_links = len({nfc(r) for r in (params.get("_filter") or {}).get("ExcludeRule") or []
                                   if r.endswith("/**")})         # see link_rules()
        tries = 0
        while True:
            try:
                client = self.conn.client
                if client is None:
                    raise RcError("Not connected to rclone.")
                missing, differ, _ = list_differences(t.plan or CopyPlan(), params, client, cancel.is_set)
                before: list[str] = []
                if t.adds_only:
                    # What was there before the merge may differ, but what it copied may not.
                    added = t.added or set()
                    before = sorted(n for n in differ if n not in added)
                    differ = [n for n in differ if n in added]
                missing = sorted(missing + differ)
                if not missing:
                    return "complete", None, before
                if self.conn.probe() is None:
                    return OFFLINE, None, before
                if not self._copy_exists(params):
                    return "gone", None, before
                return "missing", missing, before
            except Stopped:
                return STOPPED, None, []
            except RcError as e:
                if self.conn.probe() is None:
                    return OFFLINE, None, []
                tries += 1
                if tries > 2:
                    return UNKNOWN, str(e), []
                if cancel.wait(2):
                    return STOPPED, None, []

    def _copy_exists(self, params: dict) -> bool:
        copy, client = params.get("dstFs") or "", self.conn.client
        if not copy.startswith(rfs()):
            return Path(copy).exists()
        try:
            return client is None or bool(client.call(
                "operations/stat", {"fs": rfs(), "remote": copy[len(rfs()):]}, quiet=True).get("item"))
        except RcError:
            return True

    def _copied_files(self, t: Transfer) -> list[CopiedFile]:
        c = t.copies
        if not t.is_folder:
            # (If the file is gone, reading it fails later with a clear message.)
            local = c.original if c.original.is_local else c.copy if c.copy.is_local else None
            try:
                size = Path(local.path).stat().st_size if local else t.total
            except OSError:
                size = t.total
            date = modified(c.original.path) if c.original.is_local else None
            return [CopiedFile(t.name, c.original, c.copy, size, date or 0)]
        client = self.conn.client
        if client is None:
            raise RcError("Not connected to rclone.")
        files = local_files(c.original.path, c.copy) if c.original.is_local else server_files(client, c.original.path, c.copy)
        left_out = set(t.left_out)
        files = [f for f in files if f.name not in left_out and (c.only is None or nfc(f.name) in c.only)]
        if not all(f.name.isascii() for f in files):
            # Where they are, as it's written there.
            there = NameTree([n for n, _ in walk(c.copy.path)] if c.copy.is_local else
                             [f.name for f in server_files(client, c.copy.path, c.copy)])
            standard = bool(t.plan and t.plan.standard_names)
            files = [replace(f, copy=c.copy.inside(there.resolve(f.name, standard))) for f in files]
        if c.copy.is_local:
            # What's behind a symbolic link on this computer was skipped.
            ignore_case = LocalLinks(t.engine[2].get("_filter")).ignore_case
            links = LocalLinks({"ExcludeRule": link_rules(symbolic_links(c.copy.path)), "IgnoreCase": ignore_case})
            files = [f for f in files if not links.cover(f.name)]
        return files

    def _check(self, f: CopiedFile, started: float, cancel: Cancel) -> tuple:
        copy_date = modified(f.copy.path) if f.copy.is_local else None
        result = self.checksums.pair(f.original, f.copy, f.size, cancel)
        if result[0] != BOTH:
            return result
        if result[1] == result[2]:
            return ("same",)
        if f.original.is_local:
            return "different", f.modified > started or modified(f.original.path) != f.modified
        # A download may be open in an app already: copying it again would lose what was changed.
        if f.copy.is_local and (modified(f.copy.path) != copy_date or (copy_date or 0) > started):
            return UNKNOWN, "It was changed on this computer after the download."
        return "different", False

    # ---------------------------------------------------------------- finishing

    def _finish(self, t: Transfer, status: str, message: str = "") -> None:
        if not t.active:
            return
        t.status, t.finished = status, time.time()
        t.speed, t.eta, t.current_file = 0.0, None, None
        if t.verify_cancel:
            t.verify_cancel.set()
        if t.copied is None:
            self.sizes.touched(t.server_paths)      # some of it may have been copied
        if status == COMPLETED:
            t.error = ""
            if t.total:
                t.bytes = t.total
            if t.files_total:
                t.files_done = t.files_total
            applog.log.info(f"{t.describe()}: done" + (f" ({fmt_bytes(t.total)})" if t.total else "")
                            + (", all files copied" if t.is_complete else "") + (", verified" if t.is_verified else ""))
            for name in t.existing_differ[:20]:
                applog.log.warn(f"“{name}” in “{t.name}” was there before the merge and is different. It was left alone.")
            if t.not_verified:
                applog.log.warn(f"{t.describe()}: not verified: {t.not_verified}")
            if self.settings.get("auto_remove_completed") and not t.needs_attention:
                QTimer.singleShot(1500, lambda: t.status == COMPLETED and t in self.transfers and self.remove(t))
        elif status == CANCELLED:
            applog.log.info(f"{t.describe()}: stopped")
        elif status == FAILED:
            t.error = message
            applog.log.error(f"{t.describe()}: failed: {message}")
        self._changed(t)
        if not t.announced:
            for cb in list(t.callbacks):  # e.g. refresh the browser; a resumed transfer runs them again
                cb(status == COMPLETED)
        if t.remove_when_stopped and status != COMPLETED and t in self.transfers:
            self.remove(t)
        self.waiting_for_connection = any(x.status == WAITING for x in self.transfers)
        self._totals()

    def _changed(self, t: Transfer) -> None:
        self.changed.emit(t)

    def _totals(self) -> None:
        self.totals_changed.emit()


def player_name(command: list[str]) -> str:
    """"VLC", "mpv"… for a player command like ["flatpak", "run", "org.videolan.VLC"]."""
    names = {"vlc": "VLC", "mpv": "mpv", "celluloid": "Celluloid", "totem": "Totem", "smplayer": "SMPlayer",
             "haruna": "Haruna"}
    words = [w.rsplit("/", 1)[-1] for w in command if not w.startswith("-")]
    for w in words:
        for part in w.lower().split("."):
            if part in names:
                return names[part]
    return words[0] if words else "the player"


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


class StreamBar(QWidget):
    """The bar of a stream: a yellow light that keeps moving. It shows activity, not progress, so a
    stream doesn't look like a regular file transfer."""
    COLOR = "#eab308"
    PERIOD = 1.8            # seconds from one end to the other

    def __init__(self) -> None:
        super().__init__()
        self.setFixedHeight(6)
        self._timer = QTimer(self)
        self._timer.setInterval(33)
        self._timer.timeout.connect(self.update)

    def showEvent(self, e) -> None:
        self._timer.start()
        super().showEvent(e)

    def hideEvent(self, e) -> None:
        self._timer.stop()
        super().hideEvent(e)

    def paintEvent(self, e) -> None:
        p = QPainter(self)
        p.setRenderHint(QPainter.Antialiasing)
        shape = QPainterPath()
        shape.addRoundedRect(self.rect(), self.height() / 2, self.height() / 2)
        track, clear = QColor(self.COLOR), QColor(self.COLOR)
        track.setAlphaF(0.25)
        clear.setAlphaF(0)
        p.fillPath(shape, track)
        light = self.width() * 0.4
        x = (self.width() + light) * (time.monotonic() % self.PERIOD) / self.PERIOD - light
        g = QLinearGradient(x, 0, x + light, 0)
        g.setColorAt(0, clear)
        g.setColorAt(0.5, QColor(self.COLOR))
        g.setColorAt(1, clear)
        p.fillPath(shape, g)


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
        self.stream_bar = StreamBar()
        self.stream_bar.hide()
        self.detail = QLabel()
        self.detail.setTextInteractionFlags(Qt.TextSelectableByMouse)
        self.detail.setWordWrap(True)
        for lbl in (self.route, self.detail):
            sf = lbl.font()
            sf.setPointSizeF(max(7.5, sf.pointSizeF() - 1))
            lbl.setFont(sf)

        self.stop_btn = self._button("process-stop", QStyle.SP_BrowserStop,
                                     "End the stream" if t.is_stream else "Stop", lambda: self.m.cancel(self.t))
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
        text.addWidget(self.stream_bar)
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
        self.bar.setVisible(active and not t.is_stream)
        self.stream_bar.setVisible(active and t.is_stream)
        if active and not t.is_stream:
            if t.fraction is None:
                self.bar.setRange(0, 0)
            else:
                self.bar.setRange(0, 1000)
                self.bar.setValue(int(t.fraction * 1000))
        self.detail.setText(self._detail())
        color = {FAILED: "#dc2626", WAITING: "#d97706"}.get(t.status)
        if (t.running and t.interrupted) or (t.status == COMPLETED and t.needs_attention):
            color = "#d97706"
        self.detail.setStyleSheet(f"color: {color};" if color else "color: palette(placeholder-text);")
        self.stop_btn.setVisible(active)
        self.stop_btn.setToolTip("End the stream" if t.is_stream else "Stop verifying (everything is copied)"
                                 if t.status == VERIFYING else "Stop")
        self.restart_btn.setVisible((active and t.status != VERIFYING) or t.can_resume)
        self.restart_btn.setToolTip(self._restart_tip())
        self.reveal_btn.setVisible(t.status == COMPLETED and t.kind == DOWNLOAD and t.local_path is not None
                                   and not t.is_preview)
        self.remove_btn.setVisible(not active)

    def _restart_tip(self) -> str:
        t = self.t
        if t.is_stream:
            return f"Open in {t.destination} again" if t.can_resume else \
                f"Reset the stream ({t.destination} reconnects and continues where it was)"
        if t.status == WAITING:
            return "Try to resume now"
        if t.can_resume:
            return "Resume where it stopped" if t.is_http else "Resume (files already transferred are skipped)"
        if t.is_http:
            return "Reset the connection and continue from where it is"
        if t.kind == UPLOAD and not t.is_folder:
            return "Reset the connection and resume (the file is uploaded again from the beginning)"
        return "Reset the connection and resume (files already transferred are skipped)"

    def _stream_detail(self) -> str:
        """Streams have no total to count towards: show whether the player is reading, and how much it got."""
        t = self.t
        amount = f" · {fmt_bytes_fixed(t.bytes)}" if t.bytes > 0 else ""
        if t.active:
            if t.interrupted:
                return f"Connection to the server lost{amount}"
            if t.connections == 0:
                return f"Waiting for {t.destination}…{amount}"
            return f"Streaming{amount} · {fmt_speed_fixed(t.speed)}"
        if t.status == COMPLETED:
            return f"Finished{amount} · continues if {t.destination} plays it again"
        if t.status == CANCELLED:
            return f"Ended{amount}"
        return f"Failed: {t.error}"

    def _detail(self) -> str:
        t = self.t
        if t.is_stream:
            return self._stream_detail()
        if t.is_preview and t.status == RUNNING:
            s = f"Opening for preview in {fmt_duration(max(1, t.eta))}" if t.eta is not None and t.speed > 0 else \
                "Opening for preview…"
            if t.total > 0:
                s += f" · {fmt_bytes_fixed(t.bytes)} of {fmt_bytes_fixed(t.total)}"
            return s + (f" · {fmt_speed_fixed(t.speed)}" if t.speed > 0 else "")
        if t.is_preview and t.status == COMPLETED:
            return f"Opened for preview · {fmt_bytes_fixed(t.total)} · deleted when you quit nasse-browser"
        if t.status == VERIFYING:
            if t.checking_list:
                return "Verifying… · Checking that all files " + ("are there" if t.adds_only else "were copied")
            s = "Verifying…"
            if t.is_folder and t.files_to_verify > 0:
                s += f" · {t.verified_files} of {t.files_to_verify} files" + (f"\n{t.current_file}" if t.current_file else "")
            elif t.total > 0:
                s += f" · {fmt_bytes_fixed(t.total)} copied"
            return s
        if t.status == RUNNING:
            parts = [f"{fmt_bytes_fixed(t.bytes)} of {fmt_bytes_fixed(t.total)}" if t.total > 0
                     else ("Moving…" if t.kind == MOVE else "Looking for missing files…" if t.looking_for_missing
                           else "Preparing…")]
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
            elapsed = (t.copied or t.finished or time.time()) - t.started
            s = "Moved" if t.kind == MOVE else "Done"
            if t.total > 0:
                s += f" · {fmt_bytes_fixed(t.total)}"
            if t.is_folder and t.files_total > 0:
                s += f" · {fmt_count(t.files_total, 'file')}"
            s += f" in {fmt_duration_fixed(elapsed)}"
            if t.total > 0 and elapsed > 0:
                s += f" · {fmt_speed_fixed(t.total / elapsed)} average"
            if t.is_complete:
                s += " · all files are there" if t.adds_only else " · all files copied"
            if t.is_verified:
                s += " and verified" if t.is_complete else " · verified"
            if t.skipped_links:
                n = t.skipped_links
                s += f"\n{fmt_count(n, 'symbolic link')} " + (
                    "in the folder on this computer skipped" if t.kind == DOWNLOAD else "wasn’t copied" if n == 1
                    else "weren’t copied")
            if len(t.existing_differ) == 1:
                s += f"\n“{t.existing_differ[0]}” was there already and is different. It was left alone."
            elif t.existing_differ:
                s += (f"\n{fmt_count(len(t.existing_differ))} files were there already and are different, e.g. "
                      f"“{t.existing_differ[0]}”. They were left alone.")
            if t.left_out:
                n, one = len(t.left_out), t.left_out[0]
                s += (f"\n“{one}” wasn’t copied: another file’s name looks the same, and this disk can’t have both." if n == 1
                      else f"\n{fmt_count(n)} files weren’t copied, e.g. “{one}”: other files’ names look the same, and this "
                      "disk can’t have both.")
            if t.not_verified:
                s += f"\nNot verified: {t.not_verified}"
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
        self.empty = QLabel("No transfers\n\nUploads, downloads, moves and streams show up here.")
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
        if self._visible(t):       # show the new row, once the list has made room for it
            QTimer.singleShot(0, lambda: self.scroll.verticalScrollBar().setValue(0))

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
        active = self.m.active_count + self.m.stream_count
        if self.m.waiting_for_connection:
            self.summary.setText("Waiting for connection…")
        elif self.m.only_verifying:
            self.summary.setText(f"{active} active · verifying")
        elif active:
            self.summary.setText(f"{active} active · {fmt_speed_fixed(self.m.total_speed)}")
        else:
            self.summary.setText("")
        self.stop_all.setVisible(active > 1)
        self.clear.setEnabled(any(not t.active for t in shown))
