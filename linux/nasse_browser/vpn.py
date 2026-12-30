"""OpenVPN before the server: started through the root-owned helper (set up once with pkexec) and
followed through openvpn's management socket (state, addresses, traffic, log, login prompts)."""
from __future__ import annotations

import os
import socket
import subprocess
import threading
import time
from pathlib import Path

from PySide6.QtCore import QObject, Signal

from . import applog
from .applog import ERROR, INFO, WARNING
from .util import CONFIG_DIR, RESOURCES, on_main, run_async
from .vpn_helper import HELPER_VERSION, ConfigError, Prepared, add_server_check, modernize, prepare

OFF, NOT_NEEDED, DISCONNECTED, CONNECTING, CONNECTED, RECONNECTING, FAILED = (
    "off", "not_needed", "disconnected", "connecting", "connected", "reconnecting", "failed")

HELPER = "/usr/local/libexec/nasse-browser/vpn-helper"
CONFIG_FILE = CONFIG_DIR / "vpn" / "config.ovpn"
CONNECT_TIMEOUT = 45

_STEPS = {"CONNECTING": "Connecting to the server…", "WAIT": "Waiting for the server…", "AUTH": "Logging in…",
          "GET_CONFIG": "Getting the configuration…", "ASSIGN_IP": "Assigning the address…",
          "ADD_ROUTES": "Adding routes…", "RESOLVE": "Looking up the server…",
          "TCP_CONNECT": "Connecting to the server…", "AUTH_PENDING": "Waiting for login approval…"}


class VPNError(Exception):
    pass


class SetupNeedsTerminal(VPNError):
    """pkexec (the system password dialog) isn't available or refused; the same setup can be run
    in a terminal with sudo instead. `command` is that command line."""

    def __init__(self, message: str, command: str) -> None:
        super().__init__(message)
        self.command = command


TERMINALS = [  # (program, arguments before the command to run)
    ("x-terminal-emulator", ["-e"]), ("gnome-terminal", ["--"]), ("kgx", ["--"]), ("ptyxis", ["--"]),
    ("konsole", ["-e"]), ("xfce4-terminal", ["-x"]), ("mate-terminal", ["-x"]), ("lxterminal", ["-e"]),
    ("tilix", ["-e"]), ("kitty", []), ("alacritty", ["-e"]), ("foot", []), ("wezterm", ["start", "--"]),
    ("xterm", ["-e"]),
]


# Tests only: run the helper unprivileged in a scratch folder instead of through sudo.
_TEST_ROOT = os.environ.get("NASSE_VPN_TEST_ROOT")


def socket_path() -> str:
    return f"{_TEST_ROOT or ''}/run/nasse-browser/vpn-{os.getuid()}.sock"


def _helper_present() -> bool:
    return bool(_TEST_ROOT) or os.path.exists(HELPER)


def _quote(s: str) -> str:
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


class ManagementClient:
    """Line-based client for openvpn's unix-domain management socket."""

    def __init__(self, path: str, on_line, on_close) -> None:
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.connect(path)          # raises OSError if nothing listens
        self.on_line, self.on_close = on_line, on_close
        self._lock = threading.Lock()
        self._closed = False

    def start(self) -> None:
        threading.Thread(target=self._read, daemon=True, name="nasse-vpn-mgmt").start()

    def _read(self) -> None:
        buf = b""
        while True:
            try:
                data = self.sock.recv(8192)
            except OSError:
                break
            if not data:
                break
            buf += data
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                text = line.decode(errors="replace").rstrip("\r")
                on_main(lambda t=text: self.on_line(t))
        on_main(self.on_close)

    def send(self, command: str) -> None:
        with self._lock:
            if self._closed:
                return
            try:
                self.sock.sendall((command + "\n").encode())
            except OSError:
                pass

    def close(self) -> None:
        with self._lock:
            if self._closed:
                return
            self._closed = True
            try:
                self.sock.shutdown(socket.SHUT_RDWR)
                self.sock.close()
            except OSError:
                pass


class VPNManager(QObject):
    changed = Signal()

    def __init__(self, settings, passwords) -> None:
        super().__init__()
        self.settings, self.passwords = settings, passwords
        self.state = OFF
        self.step = ""
        self.error = ""
        self.local_ip: str | None = None
        self.server: str | None = None
        self.bytes_in = self.bytes_out = 0
        self._auto_lock = threading.Lock()
        self._last_auto = float("-inf")
        self._auto_failures = 0
        self.connected_since: float | None = None
        self.helper_installed = False
        self.helper_status = ""
        self._client: ManagementClient | None = None
        self._stopping = False
        self._done = threading.Event()
        self._result: str | None = None    # None = ok, else the error message
        self._login_refused = False

    # ------------------------------------------------------------ properties

    @property
    def enabled(self) -> bool:
        return self.settings.get("vpn_enabled")

    @property
    def uses_server_login(self) -> bool:
        return self.settings.get("vpn_use_server_login")

    def vpn_username(self) -> str:
        return self.settings.server().username if self.uses_server_login else self.settings.get("vpn_username")

    @property
    def server_name(self) -> str | None:
        """The VPN server's name from the config (e.g. vpn.example.com), else the address it connected to."""
        first = (self.settings.get("vpn_remotes") or "").split(",")[0].split()
        if first:
            return first[0]
        return self.server.split(":")[0] if self.server else None

    @property
    def is_up(self) -> bool:
        return self.state == CONNECTED

    @property
    def problem(self) -> bool:
        return self.enabled and self.state in (FAILED, RECONNECTING, DISCONNECTED)

    def state_text(self) -> str:
        return {OFF: "Off", NOT_NEEDED: "Not needed: the server answers without it", DISCONNECTED: "Disconnected",
                CONNECTING: self.step or "Connecting…", CONNECTED: "Connected",
                RECONNECTING: self.step or "Reconnecting…", FAILED: f"Failed: {self.error}"}[self.state]

    def _set(self, state: str, step: str = "", error: str = "") -> None:
        self.state, self.step = state, step
        if error:
            self.error = error
        self.changed.emit()

    # ------------------------------------------------------------ config

    def import_config(self, path: str, confirm_server_check) -> Prepared:
        """Reads an .ovpn (and the certificate/key files it names), checks it, and keeps the
        prepared copy in ~/.config/nasse-browser/vpn/. `confirm_server_check(name)` is asked whether
        to add a check for that server name if the config has none."""
        text = Path(path).read_text(encoding="utf-8")
        return self.import_text(text, os.path.basename(path), os.path.dirname(os.path.abspath(path)), confirm_server_check)

    def import_text(self, text: str, config_name: str, base_dir: str, confirm_server_check) -> Prepared:
        """The same for a config that isn't in a file of its own (imported settings)."""
        prepared = prepare(text, base_dir)
        config_text, check_note = prepared.text, ""
        if prepared.missing_server_check:
            name = prepared.suggested_server_name
            if name and confirm_server_check(name):
                config_text = add_server_check(config_text, name)
                check_note = f"; added a server check: verify-x509-name {name} name"
            else:
                check_note = "; it has no server check"
        CONFIG_FILE.parent.mkdir(parents=True, exist_ok=True)
        fd = os.open(CONFIG_FILE, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(config_text)
        st = self.settings
        st.set("vpn_config_name", config_name)
        st.set("vpn_needs_login", prepared.needs_credentials)
        st.set("vpn_needs_key_password", prepared.needs_key_password)
        st.set("vpn_remotes", ", ".join(prepared.remotes))
        applog.log.add(INFO, "VPN", f"Imported VPN config “{config_name}” (servers: {', '.join(prepared.remotes)})"
                       + (f"; removed: {'; '.join(prepared.removed)}" if prepared.removed else "") + check_note)
        return prepared

    # ------------------------------------------------------------ helper (one-time setup)

    @staticmethod
    def _sudo(args: list[str], stdin: str | None = None) -> subprocess.CompletedProcess:
        if _TEST_ROOT:
            import sys
            cmd = [sys.executable, str(Path(__file__).resolve().parent / "vpn_helper.py"), *args]
        else:
            cmd = ["sudo", "-n", HELPER, *args]
        return subprocess.run(cmd, input=stdin, capture_output=True, text=True, timeout=60)

    def check_helper(self, done=None) -> None:
        def work():
            if not _helper_present():
                return False, ""
            r = self._sudo(["check"])
            return r.returncode == 0, r.stdout.strip()

        def finished(result):
            self.helper_installed, self.helper_status = result
            self.changed.emit()
            if done:
                done()

        run_async(work, finished, lambda e: finished((False, "")))

    @staticmethod
    def setup_command(args: list[str]) -> str:
        """The setup as a terminal command (for when pkexec can't be used)."""
        import shlex
        return "sudo sh " + " ".join(shlex.quote(a) for a in [str(RESOURCES / "vpn-setup.sh"), *args])

    def _pkexec(self, args: list[str]) -> None:
        import shutil
        script = str(RESOURCES / "vpn-setup.sh")
        command = self.setup_command(args)
        if not shutil.which("pkexec"):
            raise SetupNeedsTerminal("pkexec (the system password dialog) isn't installed.", command)
        r = subprocess.run(["pkexec", "/bin/sh", script, *args], capture_output=True, text=True, timeout=600)
        out = (r.stderr or r.stdout).strip()
        if r.returncode == 0:
            return
        applog.log.add_threadsafe(ERROR, "VPN", f"VPN setup through pkexec failed (exit {r.returncode}): {out or 'no message'}")
        if out.startswith("vpn-setup:"):            # the setup itself ran and reported a problem
            raise VPNError(out.replace("vpn-setup: ", ""))
        low = out.lower()
        if r.returncode == 126 and ("dismissed" in low or not out):
            raise VPNError("Cancelled.")
        # pkexec/polkit couldn't ask for or accept the password (no polkit agent, not in a desktop
        # session, policy refuses, …): offer the terminal instead.
        raise SetupNeedsTerminal(f"The system password dialog didn't work: {out or f'pkexec exit code {r.returncode}'}",
                                 command)

    def open_terminal(self, command: str) -> bool:
        """Runs `command` in a terminal window (waits for Enter at the end). False if none found."""
        import shutil
        script = f"{command}; status=$?; echo; if [ $status = 0 ]; then echo 'Done. You can close this window.'; " \
                 f"else echo \"The setup failed (exit $status).\"; fi; read -r _"
        for prog, pre in TERMINALS:
            path = shutil.which(prog)
            if path:
                try:
                    subprocess.Popen([path, *pre, "sh", "-c", script], start_new_session=True,
                                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                    applog.log.info(f"Running the VPN setup in {prog}", "VPN")
                    return True
                except OSError:
                    continue
        return False

    def install_helper(self, done, failed) -> None:
        helper_src = str(Path(__file__).resolve().parent / "vpn_helper.py")

        def ok(_):
            applog.log.info("VPN helper installed", "VPN")
            self.check_helper(done)

        run_async(lambda: self._pkexec(["install", helper_src, str(os.getuid())]), ok, failed)

    def uninstall_helper(self, done, failed) -> None:
        self.disconnect_vpn()

        def ok(_):
            applog.log.info("VPN helper removed", "VPN")
            self.check_helper(done)

        run_async(lambda: self._pkexec(["uninstall", str(os.getuid())]), ok, failed)

    # ------------------------------------------------------------ connecting

    def ensure_connected_blocking(self, host: str, port: int, force: bool = False, on_step=None) -> None:
        """Worker thread. Returns when the tunnel is up (or not needed); raises VPNError otherwise."""
        step = on_step or (lambda s: None)
        st = self.settings
        if not (self.enabled or force):
            if self.state != OFF:
                on_main(lambda: (self.disconnect_vpn(), self._set(OFF)))
            return
        if self.is_up:
            return
        if st.get("vpn_mode") == "when_needed" and not force:
            step("Checking whether the VPN is needed…")
            try:
                socket.create_connection((host, port), timeout=3).close()
                on_main(lambda: self._set(NOT_NEEDED))
                applog.log.add_threadsafe(INFO, "VPN", f"VPN not needed: {host}:{port} answers without it")
                return
            except OSError:
                pass
        if not CONFIG_FILE.exists():
            raise VPNError("No VPN config chosen. Choose an .ovpn file in Settings → VPN.")
        if st.get("vpn_needs_login") and not self.vpn_username():
            raise VPNError("The VPN uses the server login, but no server username is set (Settings → Server)."
                           if self.uses_server_login else
                           "This VPN needs a username and password. Enter them in Settings → VPN.")

        step("Connecting the VPN…")
        self._done.clear()
        self._result = None
        self._login_refused = False
        on_main(lambda: self._set(CONNECTING, "Starting the VPN…"))

        attached = threading.Event()
        if os.path.exists(socket_path()):
            on_main(lambda: (self._attach(), attached.set()))   # a tunnel from an earlier run
            attached.wait(5)
        if self._client is None:
            if not _helper_present():
                raise VPNError("The VPN helper isn't set up. Use “Set Up VPN Helper…” in Settings → VPN "
                               "(one time, needs your password).")
            # Configs imported before an option was known to be outdated get fixed here too.
            text, changes = modernize(CONFIG_FILE.read_text())
            if changes:
                CONFIG_FILE.write_text(text)
                applog.log.add_threadsafe(INFO, "VPN", f"Updated the VPN config: {'; '.join(changes)}")
            r = self._sudo(["connect"], stdin=text)
            if r.returncode != 0:
                err = r.stderr.strip()
                if "password is required" in err or "not allowed" in err:
                    raise VPNError("The VPN helper isn't set up for this user. Use “Set Up VPN Helper…” in Settings → VPN.")
                message = err.replace("vpn-helper: ", "") or "The VPN helper failed."
                applog.log.add_threadsafe(ERROR, "VPN", f"Couldn't start the VPN: {message}")
                on_main(lambda: self._set(FAILED, error=message))
                raise VPNError(message)
            attached.clear()
            on_main(lambda: (self._attach(), attached.set()))
            attached.wait(5)
            if self._client is None:
                raise VPNError("openvpn started, but its control socket can't be opened.")

        if not self._done.wait(CONNECT_TIMEOUT):
            self._result = f"The VPN didn't connect within {CONNECT_TIMEOUT} seconds."
        if self._result is not None:
            message = self._result
            on_main(lambda: (self.disconnect_vpn(), self._set(FAILED, error=message)))
            applog.log.add_threadsafe(ERROR, "VPN", f"VPN connection failed: {message}")
            raise VPNError(message)
        step("VPN connected")

    @property
    def helper_outdated(self) -> bool:
        return self.helper_installed and not self.helper_status.startswith(f"nasse-browser vpn-helper {HELPER_VERSION};")

    def auto_connect_blocking(self, host: str, port: int,
                              reason: str = "The server isn't answering: connecting the VPN") -> bool:
        """Worker thread. If the VPN is on but not up, try bringing it up: at most every 30 seconds,
        and more slowly (up to every 5 minutes) while it keeps failing, so a VPN server doesn't block
        us for too many failed logins. Returns True if it came up."""
        with self._auto_lock:
            now = time.monotonic()
            wait = min(300, 30 * 2 ** min(self._auto_failures, 4))
            if not self.enabled or self.is_up or self.state in (CONNECTING, RECONNECTING) \
                    or now - self._last_auto < wait:
                return False
            self._last_auto = now
        applog.log.add_threadsafe(INFO, "VPN", reason)
        ok = False
        try:
            self.ensure_connected_blocking(host, port)
            ok = True
        except VPNError:
            pass
        self._auto_failures = 0 if ok else self._auto_failures + 1
        return ok

    def _attach(self) -> None:
        try:
            client = ManagementClient(socket_path(), self._handle, lambda: self._closed(client))
        except OSError:
            return
        if self._client:
            self._client.close()
        self._client = client
        self._stopping = False
        client.start()
        for cmd in ("state on all", "log on", "bytecount 2", "hold release"):
            client.send(cmd)

    def disconnect_vpn(self) -> None:
        if self._client is None:
            if os.path.exists(socket_path()) and _helper_present():
                run_async(lambda: self._sudo(["disconnect"]))
            if self.state not in (OFF, NOT_NEEDED):
                self._set(DISCONNECTED if self.enabled else OFF)
            return
        applog.log.info("Disconnecting the VPN", "VPN")
        self._stopping = True
        self._client.send("signal SIGTERM")

    def disconnect_on_quit(self) -> None:
        if self.settings.get("vpn_disconnect_on_quit") and self._client is not None:
            self._client.send("signal SIGTERM")
            time.sleep(0.2)

    def _closed(self, client: ManagementClient) -> None:
        if client is not self._client:
            return
        self._client = None
        self.local_ip, self.bytes_in, self.bytes_out, self.connected_since = None, 0, 0, None
        reason = "The VPN server refused the username or password." if self._login_refused else "The VPN stopped."
        if self.state == CONNECTING:
            self._finish(reason)
            self._set(FAILED, error=reason)
        elif self.state in (CONNECTED, RECONNECTING):
            applog.log.warn("The VPN tunnel closed", "VPN")
            self._set(DISCONNECTED if self.enabled else OFF)

    def _finish(self, error: str | None) -> None:
        if not self._done.is_set():
            self._result = error
            self._done.set()

    # ------------------------------------------------------------ management protocol

    def _handle(self, line: str) -> None:
        if line.startswith(">HOLD:"):
            # openvpn holds again after every restart (e.g. a dropped connection), not only at
            # start: let it carry on unless the user is disconnecting.
            if not self._stopping and self._client is not None:
                self._client.send("hold release")
        elif line.startswith(">STATE:"):
            self._state(line[7:])
        elif line.startswith(">BYTECOUNT:"):
            try:
                a, b = line[11:].split(",")
                self.bytes_in, self.bytes_out = int(a), int(b)
                self.changed.emit()
            except ValueError:
                pass
        elif line.startswith(">LOG:"):
            parts = line[5:].split(",", 2)
            if len(parts) == 3:
                flags, msg = parts[1], parts[2]
                level = ERROR if "F" in flags else WARNING if "W" in flags else INFO
                applog.log.add(level, "VPN", msg)
                if "VERIFY X509NAME ERROR" in msg:
                    # openvpn would keep retrying until the timeout; say what's wrong instead.
                    self._finish("The VPN server's name doesn't match the one the config expects (verify-x509-name), "
                                 "so the connection was refused. If you're sure it's the right server, choose the "
                                 ".ovpn file again in Settings → VPN and don't add the server check, or correct the "
                                 "name in the file.")
        elif line.startswith(">PASSWORD:"):
            self._password(line[10:])
        elif line.startswith(">FATAL:"):
            msg = line[7:]
            applog.log.add(ERROR, "VPN", msg)
            self._finish(f"VPN error: {msg}")
            self._set(FAILED, error=msg)
        elif not line.startswith(">") and line.split(",", 1)[0].isdigit():
            self._state(line)   # history printed by "state on all"

    def _state(self, s: str) -> None:
        f = s.split(",")
        if len(f) < 2:
            return
        name, desc = f[1], f[2] if len(f) > 2 else ""
        if name == "CONNECTED":
            if desc in ("SUCCESS", ""):
                if len(f) > 3 and f[3]:
                    self.local_ip = f[3]
                if len(f) > 5 and f[4]:
                    self.server = f"{f[4]}:{f[5]}"
                if self.state != CONNECTED:
                    self.connected_since = time.time()
                    applog.log.info("VPN connected" + (f" (address {self.local_ip})" if self.local_ip else "")
                                    + (f" to {self.server}" if self.server else ""), "VPN")
                self._set(CONNECTED)
                self._finish(None)
            else:
                self._set(FAILED, error=f"Connected with errors: {desc}")
        elif name == "RECONNECTING":
            if self.state == CONNECTED:
                applog.log.warn(f"VPN reconnecting ({desc})", "VPN")
                self._set(RECONNECTING, f"Reconnecting ({desc})…" if desc else "Reconnecting…")
        elif name == "EXITING":
            if "auth" in desc.lower():
                self._login_refused = True
        elif name in _STEPS:
            if self.state == RECONNECTING:
                self._set(RECONNECTING, _STEPS[name])
            elif self.state != CONNECTED:
                self._set(CONNECTING, _STEPS[name])

    def _password(self, request: str) -> None:
        c = self._client
        if c is None:
            return
        if request.startswith("Verification Failed"):
            self._login_refused = True
            msg = "The private key password is wrong." if "Private Key" in request else \
                "The VPN server refused the username or password."
            applog.log.add(ERROR, "VPN", msg)
            self._finish(msg)
            self._set(FAILED, error=msg)
        elif "'Auth'" in request:
            user = self.vpn_username()
            if not user:
                self._finish("This VPN needs a username and password. Enter them in Settings → VPN.")
                c.send("signal SIGTERM")
                return
            password = self.passwords.read() if self.uses_server_login else self.passwords.read_secret("vpn-password")
            c.send(f'username "Auth" {_quote(user)}')
            c.send(f'password "Auth" {_quote(password)}')
        elif "'Private Key'" in request:
            c.send(f'password "Private Key" {_quote(self.passwords.read_secret("vpn-key-password"))}')
        elif "'HTTP Proxy'" in request:
            self._finish("The VPN's HTTP proxy asks for a password, which isn't supported.")
            c.send("signal SIGTERM")


__all__ = ["VPNManager", "VPNError", "ConfigError", "OFF", "NOT_NEEDED", "DISCONNECTED", "CONNECTING",
           "CONNECTED", "RECONNECTING", "FAILED"]
