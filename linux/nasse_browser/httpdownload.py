"""Resumable single-file downloads from rclone's local HTTP server.

Data goes to `<name>.nassepart`; an interrupted download continues with an HTTP Range request.
The server's Last-Modified is stored with the partial (extended attribute, or a small sidecar
file where xattrs aren't available) and sent back as If-Range, so a file that changed on the
server in the meantime is downloaded again from the start instead of being stitched together.
"""
from __future__ import annotations

import email.utils
import http.client
import os
import socket
import threading
import time
import urllib.parse
from pathlib import Path

from .rclone import RcError

_XATTR = "user.nasse-browser.last-modified"
IDLE_TIMEOUT = 90  # no data for this long → treat as a lost connection


def part_path(dest: Path) -> Path:
    return dest.with_name(dest.name + ".nassepart")


def _sidecar(part: Path) -> Path:
    return part.with_name(part.name + ".lm")


def _store_last_modified(part: Path, value: str) -> None:
    if hasattr(os, "setxattr"):
        try:
            os.setxattr(part, _XATTR, value.encode())
            return
        except OSError:
            pass
    try:
        _sidecar(part).write_text(value)
    except OSError:
        pass


def _stored_last_modified(part: Path) -> str | None:
    if hasattr(os, "getxattr"):
        try:
            return os.getxattr(part, _XATTR).decode()
        except OSError:
            pass
    try:
        return _sidecar(part).read_text().strip() or None
    except OSError:
        return None


def discard_partial(dest: Path) -> None:
    for p in (part_path(dest), _sidecar(part_path(dest))):
        try:
            p.unlink()
        except OSError:
            pass


class NetworkError(RcError):
    """Connection lost / timed out (worth retrying)."""


class HTTPDownload:
    def __init__(self, url: str, dest: Path, on_progress, on_finish) -> None:
        """on_progress(received, total) and on_finish(error|None) are called from the download thread."""
        self.url = url
        self.dest = dest
        self.part = part_path(dest)
        self.on_progress = on_progress
        self.on_finish = on_finish
        self._cancelled = False
        self._conn: http.client.HTTPConnection | None = None

    def start(self) -> None:
        threading.Thread(target=self._run, daemon=True, name="nasse-download").start()

    def cancel(self) -> None:
        self._cancelled = True
        conn = self._conn
        if conn is not None and conn.sock is not None:
            try:
                conn.sock.shutdown(socket.SHUT_RDWR)   # wakes up a blocked read
            except OSError:
                pass

    def _run(self) -> None:
        try:
            self._download()
            err = None
        except Exception as e:  # noqa: BLE001 - reported to the transfer
            err = e if not self._cancelled else RcError("Cancelled")
        try:
            if err is not None and self.part.exists() and self.part.stat().st_size == 0:
                discard_partial(self.dest)          # nothing worth keeping for a resume
        except OSError:
            pass
        self.on_finish(err)

    def _download(self) -> None:
        self.part.parent.mkdir(parents=True, exist_ok=True)
        received = self.part.stat().st_size if self.part.exists() else 0
        u = urllib.parse.urlsplit(self.url)
        headers = {}
        if received > 0:
            headers["Range"] = f"bytes={received}-"
            lm = _stored_last_modified(self.part)
            if lm:
                headers["If-Range"] = lm

        conn = http.client.HTTPConnection(u.hostname, u.port, timeout=IDLE_TIMEOUT)
        self._conn = conn
        try:
            try:
                conn.request("GET", u.path, headers=headers)
                resp = conn.getresponse()
            except (OSError, http.client.HTTPException) as e:
                raise NetworkError(str(e) or "Connection failed") from e
            total_header = resp.getheader("Content-Range", "")
            total_from_range = int(total_header.rsplit("/", 1)[-1]) if "/" in total_header and \
                total_header.rsplit("/", 1)[-1].isdigit() else None

            if resp.status == 206:
                length = resp.getheader("Content-Length")
                expected = total_from_range or (received + int(length) if length else -1)
                mode = "ab"
            elif resp.status == 200:
                received = 0                       # server sent the whole file: start over
                length = resp.getheader("Content-Length")
                expected = int(length) if length else -1
                mode = "wb"
            elif resp.status == 416 and total_from_range == received:
                expected, mode = received, None    # the partial already is the whole file
            elif resp.status == 404:
                raise RcError("The file was not found on the server.", 404)
            else:
                raise RcError(f"Server responded {resp.status} {resp.reason}.", resp.status)

            last_modified = resp.getheader("Last-Modified")
            if mode is not None:
                if mode == "wb" and self.part.exists():
                    discard_partial(self.dest)
                with open(self.part, mode) as f:
                    if last_modified:
                        _store_last_modified(self.part, last_modified)
                    self.on_progress(received, expected)
                    last_report = time.monotonic()
                    while True:
                        if self._cancelled:
                            raise RcError("Cancelled")
                        try:
                            chunk = resp.read(256 * 1024)
                        except (OSError, http.client.HTTPException) as e:
                            if self._cancelled:
                                raise RcError("Cancelled") from e
                            raise NetworkError(str(e) or "Connection lost") from e
                        if not chunk:
                            break
                        f.write(chunk)
                        received += len(chunk)
                        now = time.monotonic()
                        if now - last_report >= 0.25:
                            last_report = now
                            self.on_progress(received, expected)
            if self._cancelled:
                raise RcError("Cancelled")
            if expected >= 0 and received < expected:
                raise NetworkError("Connection lost before the download finished.")
        finally:
            conn.close()
            self._conn = None

        if self.dest.exists():
            self.dest.unlink()
        os.replace(self.part, self.dest)
        try:
            _sidecar(self.part).unlink()
        except OSError:
            pass
        if last_modified:
            parsed = email.utils.parsedate_to_datetime(last_modified)
            ts = parsed.timestamp()
            os.utime(self.dest, (ts, ts))
        self.on_progress(received, expected)
