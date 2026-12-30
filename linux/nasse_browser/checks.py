"""Comparing copies with their originals: which files are there, and MD5 checksums."""
from __future__ import annotations

import hashlib
import os
import re
import threading
import time
from dataclasses import dataclass
from pathlib import Path

from .dsm import DSMError, FileError, NoAnswer, Stopped
from .rclone import RcClient, RcError, tidy
from .util import Cancel, nfc, on_main, parse_rfc3339, rdisplay, rfs, rjoin, tilde

SERVER, LOCAL = "server", "local"
# Results of comparing two files. UNKNOWN: can't tell for this file. UNAVAILABLE: can't tell for any file.
# OFFLINE: the server can't be reached.
BOTH, UNKNOWN, UNAVAILABLE, OFFLINE, STOPPED = "both", "unknown", "unavailable", "offline", "stopped"


@dataclass(frozen=True)
class Place:
    """Where a file or folder is."""
    side: str       # SERVER or LOCAL
    path: str       # on the server without a leading slash

    def inside(self, name: str) -> "Place":
        return Place(self.side, rjoin(self.path, name) if self.side == SERVER else os.path.join(self.path, name))

    @property
    def is_local(self) -> bool:
        return self.side == LOCAL

    @property
    def display(self) -> str:
        return tilde(self.path) if self.is_local else rdisplay(self.path)


@dataclass(frozen=True)
class Copies:
    """What is copied and where to, for comparing the two afterwards."""
    original: Place
    copy: Place
    only: frozenset | None = None       # only these files of the folder (names as nfc())


@dataclass(frozen=True)
class CopiedFile:
    name: str                   # inside the copied folder, or the file's own name
    original: Place
    copy: Place
    size: int                   # of the original. If these change, the file has to be checked again.
    modified: float


def is_skipped(name: str) -> bool:
    """What macOS adds to folders by itself: uploads leave it out."""
    return name == ".DS_Store" or name.startswith("._")


def walk(folder: str):
    """Yields (path inside the folder, entry) for everything in it. Links aren't followed."""
    stack = [""]
    while stack:
        inside = stack.pop()
        try:
            with os.scandir(os.path.join(folder, inside)) as entries:
                for e in entries:
                    name = rjoin(inside, e.name)
                    yield name, e
                    if e.is_dir(follow_symlinks=False):
                        stack.append(name)
        except OSError:
            continue


def local_files(folder: str, copy: Place) -> list[CopiedFile]:
    """The files in a local folder that an upload copies: the same ones as rclone does."""
    out = []
    for name, e in walk(folder):
        if e.is_file(follow_symlinks=False) and not is_skipped(e.name):
            try:
                st = e.stat(follow_symlinks=False)
            except OSError:
                continue
            out.append(CopiedFile(name, Place(LOCAL, os.path.join(folder, name)), copy.inside(name), st.st_size, st.st_mtime))
    return out


def server_files(client: RcClient, path: str, copy: Place) -> list[CopiedFile]:
    r = client.call("operations/list", {"fs": rfs(), "remote": path,
                                        "opt": {"recurse": True, "filesOnly": True, "noMimeType": True}})
    out = []
    for e in r.get("list") or []:
        full = e.get("Path") or ""
        name = full[len(path) + 1:] if path else full
        date = parse_rfc3339(e.get("ModTime"))
        out.append(CopiedFile(name, Place(SERVER, full), copy.inside(name), int(e.get("Size") or 0),
                              date.timestamp() if date else 0))
    return out


def symbolic_links(folder: str) -> list[str]:
    return [name for name, e in walk(folder) if e.is_symlink()]


def existing_local(path: str) -> str:
    """The path as it's written on the disk: on Linux, "ä" as one character and as two are different names."""
    if os.path.lexists(path) or path.isascii():
        return path
    parent, name = os.path.split(path)
    if parent == path:
        return path
    parent = existing_local(parent)
    try:
        found = next((n for n in os.listdir(parent) if nfc(n) == nfc(name)), name)
    except OSError:
        found = name
    return os.path.join(parent, found)


def modified(path: str) -> float | None:
    try:
        return os.stat(path).st_mtime
    except OSError:
        return None


def filter_rule(name: str) -> str:
    """An rclone filter rule for exactly this file."""
    return "/" + re.sub(r"[\\*?\[\]{}]", lambda m: "\\" + m.group(), name)


# ---------------------------------------------------------------- lists

def list_differences(params: dict, client: RcClient, stopped) -> tuple[list[str], list[str]]:
    """The files of a folder that aren't in the copy, and those that have another size there. rclone lists
    both sides itself, so names and filters work the same way as when it copies them."""
    p = {k: v for k, v in params.items() if k in ("srcFs", "dstFs", "_filter")}
    p.update(dict.fromkeys(("_async", "oneWay", "missingOnDst", "differ", "error"), True), _config={"SizeOnly": True})
    job = client.call("operations/check", p).get("jobid")
    status = wait_for_job(client, job, stopped)
    out = status.get("output") or {}
    if status.get("success") and out.get("success"):
        return [], []
    result = out.get("status") or status.get("error") or ""
    # If a folder couldn't be listed, its files count as missing too. Then the result tells the error
    # instead of the number of differences.
    if out.get("error") or not result.endswith("differences found"):
        raise RcError(tidy(result) or "The folders couldn’t be compared.")
    return out.get("missingOnDst") or [], out.get("differ") or []


def wait_for_job(client: RcClient, job, stopped) -> dict:
    """Blocks until an rclone job has finished. Raises Stopped if stopped() becomes true."""
    if job is None:
        raise RcError("rclone did not return a job id.")
    wait = 0.1
    while True:
        time.sleep(wait)
        if stopped():
            try:
                client.call("job/stop", {"jobid": job}, quiet=True)
            except RcError:
                pass
            raise Stopped()
        wait = min(1, wait * 1.5)
        status = client.call("job/status", {"jobid": job})
        if status.get("finished"):
            try:
                client.call("core/stats-delete", {"group": f"job/{job}"}, quiet=True)
            except RcError:
                pass
            return status


# ---------------------------------------------------------------- checksums

class Progress:
    """How far this computer is with reading a file, and since when it and the server have been at it."""

    def __init__(self) -> None:
        self.bytes = 0
        self.since: float | None = None     # None while the file waits for its turn

    def start(self) -> None:
        self.bytes, self.since = 0, time.monotonic()


class Checksums:
    """Compares files by their MD5 checksums. For files on the server, the server calculates them."""

    def __init__(self, conn, sharing, settings) -> None:
        self.conn, self.sharing, self.settings = conn, sharing, settings
        # A few at a time, over all transfers: each one keeps the server's disks busy.
        self._slots = threading.Semaphore(3)

    @property
    def server_speed(self) -> float | None:
        """How many bytes per second the server gets through, as measured earlier. (It doesn't tell how far it
        is with a file, only when it's done.)"""
        return self.settings.get("checksum_speed") or None

    def pair(self, a: Place, b: Place, size: int, cancel: Cancel, progress: Progress | None = None) -> tuple:
        """Blocks. (BOTH, md5, md5), (UNKNOWN, reason), (UNAVAILABLE, reason), (OFFLINE,) or (STOPPED,)."""
        while not self._slots.acquire(timeout=0.2):
            if cancel.is_set():
                return (STOPPED,)
        try:
            return self._pair(a, b, size, cancel, progress)
        finally:
            self._slots.release()

    def _pair(self, a: Place, b: Place, size: int, cancel: Cancel, progress: Progress | None) -> tuple:
        # (Two files at a time on the server would say little about its speed.)
        measured = size if a.is_local or b.is_local else 0
        tries = 0
        while not cancel.is_set():
            both = Cancel(cancel)
            results: dict[int, object] = {}

            def run(i: int, place: Place) -> None:
                try:
                    results[i] = local_md5(place.path, both, progress) if place.is_local else \
                        self._server_md5(place.path, measured, both)
                except Exception as e:  # noqa: BLE001 - looked at below
                    results.setdefault("error", e)      # the first one counts; the other is stopped by it
                    both.set()

            other = threading.Thread(target=run, args=(0, a), daemon=True)
            other.start()
            run(1, b)
            other.join()
            error = results.get("error")
            if error is None:
                return BOTH, results[0], results[1]
            if cancel.is_set():
                break
            if isinstance(error, FileError):
                return UNKNOWN, str(error)
            if isinstance(error, (NoAnswer, Stopped)):
                # (Stopped, but not by us: the login or the settings changed.)
                if self.conn.probe() is None:
                    return (STOPPED,) if cancel.is_set() else (OFFLINE,)
                tries += 1
                if tries > 3:
                    return UNAVAILABLE, "DSM isn’t answering."
                cancel.wait(2)
            elif isinstance(error, DSMError):
                return UNAVAILABLE, str(error)
            else:
                return UNAVAILABLE, str(error) or type(error).__name__
        return (STOPPED,)

    def _server_md5(self, path: str, size: int, cancel: Cancel) -> str:
        started = time.monotonic()
        md5 = self.sharing.md5(path, cancel)
        # Small files say more about the connection than about the server's speed.
        if size >= 100_000_000:
            speed, before = size / max(0.1, time.monotonic() - started), self.server_speed
            on_main(lambda: self.settings.set("checksum_speed", (before + speed) / 2 if before else speed))
        return md5


def local_md5(path: str, cancel: Cancel, progress: Progress | None = None) -> str:
    if progress:
        progress.start()
    md5 = hashlib.md5(usedforsecurity=False)
    try:
        with open(existing_local(path), "rb") as f:
            while chunk := f.read(4 << 20):
                md5.update(chunk)
                if progress:
                    progress.bytes += len(chunk)
                if cancel.is_set():
                    raise Stopped()
    except OSError as e:
        raise FileError(f"The file on this computer can’t be read: {e.strerror or e}") from e
    return md5.hexdigest()


def local_copies(path: Path | str, server_path: str, upload: bool, only=None) -> Copies:
    here, there = Place(LOCAL, str(path)), Place(SERVER, server_path)
    return Copies(here, there, only) if upload else Copies(there, here, only)

