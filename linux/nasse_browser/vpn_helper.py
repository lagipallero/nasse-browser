#!/usr/bin/python3 -I
"""nasse-browser VPN helper (Linux) and the OpenVPN config rules shared with the app.

Installed root-owned as /usr/local/libexec/nasse-browser/vpn-helper by the one-time setup, and run
through a sudoers rule that lets only the installing user run exactly:
    vpn-helper check | connect | disconnect
`connect` reads the OpenVPN config on stdin (never a path, so root never opens a file the user
names), validates it, and starts the system's openvpn with scripts disabled and a management
socket that only that user may use.

The app imports prepare()/validate() from this file, so both apply the same rules. Standard
library only: as root it runs with `python3 -I` (no user site-packages, no current directory).
"""
from __future__ import annotations

import base64
import os
import pwd
import re
import shlex
import signal
import stat
import subprocess
import sys
import time
from dataclasses import dataclass, field

HELPER_VERSION = "2"

# Run code or write/read files as root: never allowed.
FORBIDDEN = {
    "plugin", "up", "down", "route-up", "route-pre-down", "ipchange", "client-connect",
    "client-disconnect", "learn-address", "auth-user-pass-verify", "tls-verify", "tls-export-cert",
    "script-security", "dns-updown", "iproute", "log", "log-append", "status", "writepid", "cd",
    "chroot", "daemon", "config", "tmp-dir", "replay-persist", "ifconfig-pool-persist",
    "client-config-dir", "pkcs11-providers", "engine", "providers", "capath",
    "auth-gen-token-secret", "setcon", "inetd", "management",
}
# Removed by the app when preparing, instead of rejecting (common in client configs).
STRIPPED_BY_APP = {
    "script-security", "up", "down", "route-up", "route-pre-down", "ipchange", "dns-updown",
    "log", "log-append", "status", "writepid", "daemon", "cd", "chroot", "plugin",
}
# Options that take a file: it must be embedded as an inline <block>.
FILE_OPTIONS = {
    "ca", "cert", "key", "pkcs12", "tls-auth", "tls-crypt", "tls-crypt-v2", "dh", "extra-certs",
    "crl-verify", "secret", "http-proxy-user-pass", "peer-fingerprint",
}
INLINE_BLOCKS = FILE_OPTIONS | {"auth-user-pass", "connection"}
# Removed in openvpn 2.5+ (it refuses to start on them) but still found in old exported client
# configs, e.g. Synology VPN Server's "client-cert-not-required". Harmless/server-side for a client.
OBSOLETE = {"client-cert-not-required", "ncp-disable", "key-method", "max-routes", "no-iv", "no-replay"}


class ConfigError(Exception):
    pass


@dataclass
class Prepared:
    text: str
    needs_credentials: bool
    needs_key_password: bool
    removed: list = field(default_factory=list)
    remotes: list = field(default_factory=list)
    missing_server_check: bool = False      # any certificate from the config's CA is accepted
    suggested_server_name: str | None = None  # the name to check for; None if there's no single host name


def _parse(raw: str):
    t = raw.strip()
    if not t or t[0] in "#;":
        return None
    try:
        words = shlex.split(t, comments=False, posix=True)
    except ValueError:
        words = t.split()
    if not words:
        return None
    d = words[0]
    if d.startswith("--"):
        d = d[2:]
    return d.lower(), words[1:]


def _block_tag(raw: str):
    t = raw.strip()
    if not (t.startswith("<") and t.endswith(">") and len(t) > 2):
        return None
    inner = t[1:-1]
    closing = inner.startswith("/")
    if closing:
        inner = inner[1:]
    if not inner or not all(c.isalnum() or c == "-" for c in inner):
        return None
    return inner.lower(), closing


def validate(text: str):
    """Raises ConfigError if the config could make root openvpn run code or touch files.
    Returns (needs_credentials, remotes)."""
    if len(text.encode()) >= 1_000_000:
        raise ConfigError("The VPN config is too large.")
    if "\0" in text:
        raise ConfigError("The VPN config contains invalid characters.")
    needs_credentials = False
    remotes = []
    data_block = None
    for n, raw in enumerate(text.splitlines(), 1):
        tag = _block_tag(raw)
        if tag:
            name, closing = tag
            if data_block:
                if closing and name == data_block:
                    data_block = None
                continue
            if name not in INLINE_BLOCKS:
                raise ConfigError(f"Line {n}: the <{name}> block isn't supported.")
            if name == "connection":
                continue
            if not closing:
                data_block = name
                if name == "auth-user-pass":
                    needs_credentials = True
            continue
        if data_block:
            continue
        parsed = _parse(raw)
        if not parsed:
            continue
        d, args = parsed
        if d in FORBIDDEN or d.startswith("management"):
            raise ConfigError(f"Line {n}: “{d}” isn't allowed (it would run programs or write files with administrator rights).")
        if d in FILE_OPTIONS and args and args[0] != "[inline]":
            raise ConfigError(f"Line {n}: “{d}” must be embedded in the config, not read from “{args[0]}”.")
        if d == "auth-user-pass":
            if args and args != ["[inline]"]:
                raise ConfigError(f"Line {n}: “auth-user-pass” can't read a file; the app supplies the login.")
            needs_credentials = True
        elif d == "askpass" and args:
            raise ConfigError(f"Line {n}: “askpass” can't read a file.")
        elif d == "dev-node" and any("/" in a for a in args):
            raise ConfigError(f"Line {n}: “dev-node” can't be a path.")
        elif d == "http-proxy" and len(args) >= 3 and args[2].lower() not in ("auto", "auto-nct"):
            raise ConfigError(f"Line {n}: “http-proxy” can't read a password file.")
        elif d == "remote":
            remotes.append(" ".join(args[:3]))
    if data_block:
        raise ConfigError(f"The <{data_block}> block is never closed.")
    return needs_credentials, remotes


def modernize(text: str):
    """Drops/updates outdated options. Returns (new text, list of changes)."""
    out, changes = [], []
    data_block = None
    for raw in text.splitlines():
        tag = _block_tag(raw)
        if tag:
            name, closing = tag
            if data_block:
                if closing and name == data_block:
                    data_block = None
            elif not closing and name != "connection":
                data_block = name
            out.append(raw)
            continue
        parsed = None if data_block else _parse(raw)
        if parsed and parsed[0] in OBSOLETE:
            changes.append(f"{raw.strip()} (no longer supported by openvpn)")
        elif parsed and parsed[0] == "ns-cert-type" and parsed[1][:1] and parsed[1][0].lower() == "server":
            out.append("remote-cert-tls server")
            changes.append("ns-cert-type server → remote-cert-tls server")
        else:
            out.append(raw)
    return "\n".join(out) + "\n", changes


def prepare(text: str, base_dir: str) -> Prepared:
    """App side: embeds referenced files (read as the user), drops scripts/logging, and turns
    `auth-user-pass <file>` into a prompt the app answers."""
    out, removed = [], []
    needs_key_password = False
    data_block = None
    for n, raw in enumerate(text.splitlines(), 1):
        tag = _block_tag(raw)
        if tag:
            name, closing = tag
            if data_block:
                if closing and name == data_block:
                    data_block = None
            elif not closing and name != "connection":
                data_block = name
            out.append(raw)
            continue
        if data_block:
            if data_block == "key" and "ENCRYPTED" in raw:
                needs_key_password = True
            out.append(raw)
            continue
        parsed = _parse(raw)
        if not parsed:
            out.append(raw)
            continue
        d, args = parsed
        if d in STRIPPED_BY_APP or d.startswith("management"):
            removed.append(raw.strip())
            continue
        if d == "auth-user-pass" and args and args != ["[inline]"]:
            out.append("auth-user-pass")
            continue
        if d == "askpass" and args:
            out.append("askpass")
            continue
        if d in FILE_OPTIONS and args and args[0] != "[inline]":
            if d == "crl-verify" and len(args) > 1:
                raise ConfigError(f"Line {n}: “crl-verify … dir” (a folder of lists) isn't supported.")
            path = args[0] if os.path.isabs(args[0]) else os.path.join(base_dir, args[0])
            try:
                with open(path, "rb") as f:
                    data = f.read()
            except OSError:
                raise ConfigError(f"Line {n}: can't read “{args[0]}” ({d}). Keep it next to the .ovpn file.") from None
            if d == "pkcs12":
                body = base64.encodebytes(data).decode().strip()
            else:
                try:
                    body = data.decode().strip("\n")
                except UnicodeDecodeError:
                    raise ConfigError(f"Line {n}: “{args[0]}” isn't a text file.") from None
                if d == "key" and "ENCRYPTED" in body:
                    needs_key_password = True
            out += [f"<{d}>", body, f"</{d}>"]
            if d in ("tls-auth", "secret") and len(args) > 1:
                out.append(f"key-direction {args[1]}")
            continue
        out.append(raw)
    prepared_text, changes = modernize("\n".join(out) + "\n")
    removed += changes
    needs_credentials, remotes = validate(prepared_text)
    missing, name = server_check(prepared_text)
    return Prepared(prepared_text, needs_credentials, needs_key_password, removed, remotes, missing, name)


def without_login(text: str) -> str:
    """For sharing a config: without a login written into it. <auth-user-pass> becomes a prompt that the app
    answers, and a proxy's login is left out."""
    logins = ("auth-user-pass", "http-proxy-user-pass")
    out = []
    data_block = None
    for raw in text.splitlines():
        in_login = data_block in logins
        tag = _block_tag(raw)
        if tag:
            name, closing = tag
            if data_block:
                if closing and name == data_block:
                    data_block = None
            elif not closing and name != "connection":
                data_block = name
                if name == "auth-user-pass":
                    out.append("auth-user-pass")
        if not in_login and data_block not in logins:
            out.append(raw)
    return "\n".join(out) + "\n"


def is_self_contained(text: str) -> bool:
    """False if the config names a certificate or key file instead of containing it."""
    data_block = None
    for raw in text.splitlines():
        tag = _block_tag(raw)
        if tag:
            name, closing = tag
            if data_block:
                if closing and name == data_block:
                    data_block = None
            elif not closing and name != "connection":
                data_block = name
            continue
        parsed = None if data_block else _parse(raw)
        if parsed and parsed[0] in FILE_OPTIONS and parsed[1] and parsed[1][0] != "[inline]":
            return False
    return True


# The same options that openvpn accepts as a check ("No server certificate verification method…").
SERVER_CHECKS = {"verify-x509-name", "remote-cert-tls", "remote-cert-eku", "ns-cert-type", "peer-fingerprint"}


def server_check(text: str):
    """For a prepared config: (whether it lacks a server check, the server name to suggest or None)."""
    tls_client = False
    hosts = set()
    data_block = None
    for raw in text.splitlines():
        tag = _block_tag(raw)
        if tag:
            name, closing = tag
            if data_block:
                if closing and name == data_block:
                    data_block = None
            elif not closing and name != "connection":
                if name in SERVER_CHECKS:
                    return False, None
                data_block = name
            continue
        parsed = None if data_block else _parse(raw)
        if not parsed:
            continue
        d, args = parsed
        if d in SERVER_CHECKS:
            return False, None
        if d in ("client", "tls-client"):
            tls_client = True
        elif d == "remote" and args:
            hosts.add(args[0].lower())
    if not tls_client:
        return False, None
    host = hosts.pop() if len(hosts) == 1 else ""
    return True, host if _is_host_name(host) else None


def _is_host_name(s: str) -> bool:
    """A DNS name such as vpn.example.com, not an IP address."""
    return bool(re.fullmatch(r"[a-z0-9]([a-z0-9.-]*[a-z0-9])?", s)) and not re.fullmatch(r"[0-9.]+", s)


def add_server_check(text: str, name: str) -> str:
    """Makes openvpn refuse a server whose certificate isn't for `name`."""
    return text + ("" if text.endswith("\n") else "\n") + f"verify-x509-name {name} name\n"


# ============================================================ the root helper

TEST_ROOT = os.environ.get("NASSE_VPN_TEST_ROOT") if os.geteuid() != 0 else None
RUN_DIR = (TEST_ROOT or "") + "/run/nasse-browser"
CONFIG_DIR = (TEST_ROOT or "") + "/var/lib/nasse-browser-vpn"
OPENVPN_CANDIDATES = ["/usr/sbin/openvpn", "/usr/bin/openvpn", "/sbin/openvpn"]


def _fail(msg: str, code: int = 1):
    sys.stderr.write(f"vpn-helper: {msg}\n")
    sys.exit(code)


def _openvpn() -> str:
    if TEST_ROOT and os.environ.get("NASSE_VPN_TEST_OPENVPN"):
        return os.environ["NASSE_VPN_TEST_OPENVPN"]
    for path in OPENVPN_CANDIDATES:
        if os.path.isfile(path):
            real = os.path.realpath(path)
            for p in (real, os.path.dirname(real)):
                st = os.stat(p)
                if st.st_uid != 0 or st.st_mode & (stat.S_IWGRP | stat.S_IWOTH):
                    _fail(f"{p} must be owned by root and not writable by others")
            return real
    _fail("openvpn is not installed (run the VPN setup in nasse-browser)")


def _paths(uid: int):
    return (f"{RUN_DIR}/vpn-{uid}.sock", f"{RUN_DIR}/vpn-{uid}.pid", f"{RUN_DIR}/vpn-{uid}.log",
            f"{CONFIG_DIR}/vpn-{uid}.ovpn")


def _start_path(uid: int) -> str:
    return f"{RUN_DIR}/vpn-{uid}.start"   # openvpn's output before its log opens (option errors)


def _running_pid(pid_path: str, openvpn: str):
    try:
        pid = int(open(pid_path).read().strip())
        os.kill(pid, 0)
    except (OSError, ValueError):
        return None
    try:
        exe = os.path.realpath(f"/proc/{pid}/exe") if os.path.exists(f"/proc/{pid}/exe") else \
            os.path.realpath(subprocess.run(["ps", "-p", str(pid), "-o", "comm="], capture_output=True,
                                            text=True).stdout.strip())
    except OSError:
        return None
    return pid if exe == os.path.realpath(openvpn) else None


def _stop(uid: int, openvpn: str):
    sock, pid_path, _, _ = _paths(uid)
    pid = _running_pid(pid_path, openvpn)
    if pid:
        os.kill(pid, signal.SIGTERM)
        for _ in range(50):
            try:
                os.kill(pid, 0)
            except OSError:
                break
            time.sleep(0.1)
        else:
            os.kill(pid, signal.SIGKILL)
    for p in (pid_path, sock):
        try:
            os.unlink(p)
        except OSError:
            pass


def main() -> None:
    if os.geteuid() != 0 and not TEST_ROOT:
        _fail("must be run as root (through sudo)")
    uid_s = os.environ.get("SUDO_UID") or (str(os.getuid()) if TEST_ROOT else "")
    try:
        uid = int(uid_s)
        user = pwd.getpwuid(uid).pw_name
    except (ValueError, KeyError):
        _fail("run this through sudo from a normal user account")
    if uid == 0 and not TEST_ROOT:
        _fail("run this through sudo from a normal user account")
    command = sys.argv[1] if len(sys.argv) > 1 else ""
    openvpn = _openvpn()
    sock, pid_path, log_path, config_path = _paths(uid)

    if command == "check":
        r = subprocess.run([openvpn, "--version"], capture_output=True, text=True)
        first = (r.stdout.splitlines() or ["openvpn"])[0]
        print(f"nasse-browser vpn-helper {HELPER_VERSION}; {first}")
    elif command == "connect":
        data = sys.stdin.buffer.read(1_000_001)
        if len(data) > 1_000_000:
            _fail("the config must be under 1 MB")
        try:
            text = data.decode("utf-8")
            validate(text)
        except (UnicodeDecodeError, ConfigError) as e:
            _fail(str(e), 2)
        _stop(uid, openvpn)
        os.makedirs(CONFIG_DIR, mode=0o700, exist_ok=True)
        os.makedirs(RUN_DIR, mode=0o755, exist_ok=True)
        os.chmod(RUN_DIR, 0o755)
        fd = os.open(config_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(text)
        # Mode 0777 socket: anyone can reach it, and --management-client-user then admits only
        # this user (openvpn checks the peer's uid).
        env = {"PATH": "/usr/sbin:/usr/bin:/sbin:/bin"}
        start_path = _start_path(uid)
        try:
            os.unlink(start_path)
        except OSError:
            pass
        start_out = os.open(start_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o644)
        r = subprocess.run(
            [openvpn, "--config", config_path, "--script-security", "1",
             "--management", sock, "unix", "--management-client-user", user,
             "--management-hold", "--management-query-passwords", "--auth-nocache",
             "--auth-retry", "none", "--daemon", "nasse-browser-vpn", "--writepid", pid_path,
             "--log", log_path, "--verb", "3"],
            env=env, preexec_fn=lambda: os.umask(0), stdin=subprocess.DEVNULL,
            stdout=start_out, stderr=start_out)
        os.close(start_out)
        for _ in range(50):
            if os.path.exists(sock):
                break
            time.sleep(0.1)
        if r.returncode != 0 or not os.path.exists(sock):
            lines = []
            for p in (start_path, log_path):   # openvpn's own words
                try:
                    lines += open(p, errors="replace").read().splitlines()
                except OSError:
                    pass
            import re
            lines = [re.sub(r"^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d ", "", x) for x in lines]
            tail = " | ".join([x for x in lines if x and not x.startswith("Exiting due to")][-2:])
            _stop(uid, openvpn)
            _fail(f"openvpn didn't start. {tail}", 3)
        print(sock)
    elif command == "disconnect":
        _stop(uid, openvpn)
        print("disconnected")
    else:
        _fail("usage: vpn-helper check | connect | disconnect")


if __name__ == "__main__":
    main()
