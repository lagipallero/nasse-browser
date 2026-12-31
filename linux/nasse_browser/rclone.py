"""The rclone remote-control daemon (`rclone rcd`) and a small JSON client for it."""
from __future__ import annotations

import base64
import json
import os
import re
import secrets
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime
from pathlib import Path

from . import applog
from .applog import ERROR, INFO, WARNING
from .util import STATE_DIR, on_main


class RcError(Exception):
    def __init__(self, message: str, status: int = 0) -> None:
        super().__init__(message)
        self.message = message
        self.status = status

    def __str__(self) -> str:
        return self.message

    @property
    def not_found(self) -> bool:
        return self.status == 404


def tidy(msg: str) -> str:
    for prefix in ("error in ListJSON: ", 'failed to create file system for "nas:": '):
        if msg.startswith(prefix):
            msg = msg[len(prefix):]
    return msg


# No proxies for talking to our own daemon on 127.0.0.1.
_opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))


class RcClient:
    def __init__(self, port: int, user: str, password: str) -> None:
        self.base = f"http://127.0.0.1:{port}/"
        self.auth = "Basic " + base64.b64encode(f"{user}:{password}".encode()).decode()

    def call(self, method: str, params: dict | None = None, *, timeout: float = 600,
             quiet: bool = False) -> dict:
        """Calls an rc method. `timeout` is how long to wait for an answer.
        `quiet`: don't log failures (routine checks whose failure is expected or handled)."""
        req = urllib.request.Request(
            self.base + method, data=json.dumps(params or {}).encode(), method="POST",
            headers={"Content-Type": "application/json", "Authorization": self.auth})
        try:
            with _opener.open(req, timeout=timeout) as r:
                body = r.read()
                return json.loads(body) if body else {}
        except urllib.error.HTTPError as e:
            try:
                msg = json.loads(e.read()).get("error") or e.reason
            except (ValueError, OSError):
                msg = str(e.reason)
            err = RcError(tidy(str(msg)), e.code)
        except (urllib.error.URLError, OSError, ValueError) as e:
            reason = getattr(e, "reason", e)
            text = "no answer in time" if isinstance(reason, (TimeoutError, socket.timeout)) else str(reason)
            err = RcError(text, 0)
        if not quiet:
            level = WARNING if 400 <= err.status < 500 else ERROR
            applog.log.add_threadsafe(level, "Server", f"{method}{_describe(params)}: {err.message}")
        raise err


def _describe(params: dict | None) -> str:
    if not params:
        return ""
    parts = [f"{k}={params[k]}" for k in ("remote", "srcRemote", "dstRemote", "srcFs", "dstFs", "fs")
             if isinstance(params.get(k), str) and params[k]]
    return f" [{', '.join(parts[:3])}]" if parts else ""


_PID_FILE = STATE_DIR / "rclone.pid"
_TIME_RE = re.compile(r"^(\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2}) ")
_RC_ERR_RE = re.compile(r'^rc: "[^"]+": error: ')
_COMPARED_RE = re.compile(r": (file not in .+|sizes differ)$")


class RcloneDaemon:
    """Owns the `rclone rcd` child process."""

    def __init__(self) -> None:
        self.client: RcClient | None = None
        self.binary: str | None = None
        self.insecure = False
        self.version = ""
        self.proc: subprocess.Popen | None = None
        self._stopping = False
        self.last_lines: list[str] = []
        self.on_unexpected_exit = None  # callable(message) on the GUI thread

    @property
    def running(self) -> bool:
        return self.proc is not None and self.proc.poll() is None and self.client is not None

    @staticmethod
    def find_binary() -> str | None:
        here = Path(__file__).resolve().parent
        candidates = []
        if os.environ.get("NASSE_RCLONE"):          # set by the launcher: the installer's own copy
            candidates.append(Path(os.environ["NASSE_RCLONE"]))
        candidates += [here / "bin" / "rclone", here.parent / "bin" / "rclone"]
        found = shutil.which("rclone")
        if found:
            candidates.append(Path(found))
        candidates += [Path.home() / ".local/bin/rclone", Path("/usr/local/bin/rclone"),
                       Path("/usr/bin/rclone"), Path("/snap/bin/rclone"), Path("/opt/homebrew/bin/rclone")]
        for c in candidates:
            if c.is_file() and os.access(c, os.X_OK):
                return str(c)
        return None

    def start(self, insecure: bool) -> None:
        """Blocking: call from a worker thread."""
        self.stop()
        self._kill_leftover()
        binary = self.find_binary()
        if not binary:
            raise RcError("rclone was not found. Install it with your package manager "
                          "(e.g. “sudo apt install rclone”) or from https://rclone.org/install/.")
        self.binary = binary
        self.insecure = insecure

        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            port = s.getsockname()[1]
        user, password = "nasse", secrets.token_hex(24)
        env = dict(os.environ, RCLONE_RC_USER=user, RCLONE_RC_PASS=password)  # not visible in `ps`
        args = [binary, "rcd", "--rc-addr", f"127.0.0.1:{port}",
                "--config", "",                 # in-memory config: never touches the user's rclone.conf
                "--rc-job-expire-duration", "30m",
                "--contimeout", "15s", "--timeout", "90s",
                "--log-level", "INFO", "--stats", "0"]
        if insecure:
            args.append("--no-check-certificate")

        def die_with_parent():  # Linux: rclone gets SIGTERM if we die, even if we crash
            try:
                import ctypes
                ctypes.CDLL("libc.so.6", use_errno=True).prctl(1, signal.SIGTERM)  # PR_SET_PDEATHSIG
            except OSError:
                pass
        preexec = die_with_parent if sys.platform.startswith("linux") else None

        self._stopping = False
        self.proc = subprocess.Popen(args, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                     stdin=subprocess.DEVNULL, text=True, bufsize=1, preexec_fn=preexec)
        try:
            STATE_DIR.mkdir(parents=True, exist_ok=True)
            _PID_FILE.write_text(str(self.proc.pid))
        except OSError:
            pass
        proc = self.proc
        threading.Thread(target=self._read_output, args=(proc,), daemon=True).start()
        threading.Thread(target=self._watch, args=(proc,), daemon=True).start()

        client = RcClient(port, user, password)
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline and proc.poll() is None:
            try:
                client.call("rc/noop", timeout=2, quiet=True)
                self.client = client
                try:
                    self.version = client.call("core/version", quiet=True).get("version", "")
                except RcError:
                    pass
                return
            except RcError:
                time.sleep(0.1)
        self.stop()
        raise RcError("Could not start rclone. " + (self.last_lines[-1] if self.last_lines else ""))

    def stop(self) -> None:
        proc, self.proc, self.client = self.proc, None, None
        if proc is None:
            return
        self._stopping = True
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
        try:
            _PID_FILE.unlink()
        except OSError:
            pass

    def _kill_leftover(self) -> None:
        """If the app crashed last time, its rclone may still run (non-Linux has no death signal)."""
        try:
            pid = int(_PID_FILE.read_text())
        except (OSError, ValueError):
            return
        try:
            cmd = Path(f"/proc/{pid}/cmdline").read_bytes().decode(errors="ignore") \
                if sys.platform.startswith("linux") else \
                subprocess.run(["ps", "-p", str(pid), "-o", "command="], capture_output=True, text=True).stdout
            if "rclone" in cmd and "rcd" in cmd:
                os.kill(pid, signal.SIGTERM)
        except (OSError, subprocess.SubprocessError):
            pass

    def _watch(self, proc: subprocess.Popen) -> None:
        code = proc.wait()
        if proc is self.proc and not self._stopping:
            self.client = None
            self.proc = None
            msg = f"rclone stopped unexpectedly (exit code {code}). " + (self.last_lines[-1] if self.last_lines else "")
            if self.on_unexpected_exit:
                on_main(lambda: self.on_unexpected_exit(msg))

    def _read_output(self, proc: subprocess.Popen) -> None:
        """rclone writes lines like "2026/12/22 15:04:05 ERROR : path: message"."""
        assert proc.stdout is not None
        for raw in proc.stdout:
            line = raw.rstrip("\n")
            if not line:
                continue
            self.last_lines = (self.last_lines + [line])[-20:]
            date = None
            m = _TIME_RE.match(line)
            if m:
                try:
                    date = datetime.strptime(m.group(1), "%Y/%m/%d %H:%M:%S")
                except ValueError:
                    pass
                line = line[m.end():]
            # rclone's NOTICE means "normal but notable" (e.g. "Serving remote control on …").
            # Also not an error: a file that isn't in the copy, before merging. (What's missing after copying, the app
            # logs itself.)
            if _COMPARED_RE.search(line):
                level = INFO
            elif line.startswith(("ERROR", "CRITICAL")):
                level = ERROR
            elif line.startswith("WARNING"):
                level = WARNING
            else:
                level = INFO
            head, sep, rest = line.partition(": ")
            if sep and head.strip().isupper():
                line = rest
            # rclone repeats every failed rc request; the app logs those itself, with context.
            if _RC_ERR_RE.match(line):
                continue
            applog.log.add_threadsafe(level, "rclone", line, date)
