"""Comparing copies with their originals: which files are there, and MD5 checksums."""
from __future__ import annotations

import hashlib
import os
import re
import threading
import time
import uuid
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

def start_runs(client: RcClient, method: str, runs: list[tuple]) -> tuple[int | None, list[tuple[str, dict]]]:
    """Starts several runs of rclone (see CopyPlan.runs()) as one job. They go one after the other, as each one copies
    several files at a time. Returns the job, and what has to be started after it: older versions of rclone can't run
    several, so there each run is a job. (All of those count together, in the group of the first call.)"""
    if len(runs) == 1:
        return client.call(method, {**runs[0][1], "_async": True}).get("jobid"), []
    inputs = [] if method == "operations/check" else [
        ("operations/mkdir", {"fs": p["dstFs"], "remote": ""}) for part, p in runs if part.is_new]
    inputs += [(method, p) for _, p in runs]
    try:
        return client.call("job/batch", {"_async": True, "concurrency": 1,
                                         "inputs": [{**p, "_path": m} for m, p in inputs]}).get("jobid"), []
    except RcError as e:
        if not e.not_found:
            raise
    group = f"nasse/{uuid.uuid4().hex}"
    inputs = [(m, {**p, "_async": True, "_group": group}) for m, p in inputs]
    return client.call(*inputs[0]).get("jobid"), inputs[1:]


def finished_runs(client: RcClient, method: str, runs: list[tuple], stopped) -> list[dict]:
    """Runs them, waits, and returns what each one answers. Those that failed have an "error"."""
    def output(status: dict) -> dict:
        out = status.get("output") or {}
        return out if status.get("success") or out else {"error": status.get("error") or "rclone gave no answer."}

    job, rest = start_runs(client, method, runs)
    first = output(wait_for_job(client, job, stopped))
    if len(runs) == 1:
        return [first]
    if "results" in first or not rest:
        results = first.get("results") or []
        if len(results) != len(runs):
            raise RcError(tidy(first.get("error") or "The folders couldn’t be compared."))
        return results
    return [first] + [output(wait_for_job(client, client.call(*r).get("jobid"), stopped)) for r in rest]


def list_differences(plan, params: dict, client: RcClient, stopped,
                     matching: bool = False) -> tuple[list[str], list[str], list[str]]:
    """The files of a folder that aren't in the copy, those that have another size there, and (`matching`) those that
    have the same one. rclone lists both sides itself, so names and filters work the same way as when it copies them."""
    p = {k: v for k, v in params.items() if k in ("srcFs", "dstFs", "_filter")}
    p.update(dict.fromkeys(("oneWay", "missingOnDst", "differ", "error"), True), _config={"SizeOnly": True})
    if matching:
        p["match"] = True
    runs = plan.runs(p)
    missing, differ, same = [], [], []
    for (part, _), out in zip(runs, finished_runs(client, "operations/check", runs, stopped)):
        same += [rjoin(part.source, n) for n in out.get("match") or []]
        if out.get("success"):
            continue
        # ("error" is a list of files, unless the whole run failed.)
        failed = out.get("error")
        status = out.get("status")          # (a number if the whole run failed)
        result = status if isinstance(status, str) and status else failed if isinstance(failed, str) else ""
        # If a folder couldn't be listed, its files count as missing too. Then the result tells the error
        # instead of the number of differences.
        if failed or not result.endswith("differences found"):
            raise RcError(tidy(result) or "The folders couldn’t be compared.")
        missing += [rjoin(part.source, n) for n in out.get("missingOnDst") or []]
        differ += [rjoin(part.source, n) for n in out.get("differ") or []]
    return missing, differ, same


def modification_dates(params: dict, client: RcClient, stopped) -> dict[str, str]:
    """When the files in the copy of a folder were modified, by their names in the standard way."""
    out = finished_runs(client, "operations/list", [(None, {
        "fs": params["dstFs"], "remote": "", "_config": {"Checkers": 16},
        "opt": {"recurse": True, "filesOnly": True, "noMimeType": True}})], stopped)[0]
    if out.get("error"):
        if "directory not found" in out["error"]:
            return {}
        raise RcError(tidy(out["error"]))
    dates: dict[str, str] = {}
    for e in out.get("list") or []:
        name = nfc(e.get("Path") or "")
        dates[name] = "" if name in dates else e.get("ModTime") or ""       # "": can't tell
    return dates


def is_replaced(file: str, before: dict[str, str], now: dict[str, str]) -> bool:
    name = nfc(file)
    return bool(now.get(name)) and before.get(name) != "" and now[name] != before.get(name)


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

