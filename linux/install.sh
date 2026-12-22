#!/usr/bin/env bash
# Installs nasse-browser for the current user (no root needed):
#   ~/.local/share/nasse-browser/        the app (and its own Python environment if needed)
#   ~/.local/share/nasse-browser/bin/    rclone, if it had to be downloaded
#   ~/.local/bin/nasse-browser           the launcher
#   ~/.local/share/applications/…        menu entry, plus the icon
#
#   ./install.sh                       install; downloads rclone if it's missing or older than 1.70
#   ./install.sh --venv                always use a private Python environment (downloads PySide6 with pip)
#   ./install.sh --no-rclone-download  never download rclone (only warn if it's missing or old)
#   ./install.sh --update-rclone       just fetch the latest official rclone for the app, then exit
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
DATA="${XDG_DATA_HOME:-$HOME/.local/share}"
PREFIX="$DATA/nasse-browser"
BIN="$HOME/.local/bin"
RCLONE_MIN="1.70.0"   # serve/start (streaming, resumable downloads) needs this
FORCE_VENV=0
DOWNLOAD_RCLONE=1
ONLY_UPDATE_RCLONE=0
for arg in "$@"; do
    case "$arg" in
        --venv) FORCE_VENV=1 ;;
        --no-rclone-download) DOWNLOAD_RCLONE=0 ;;
        --update-rclone) ONLY_UPDATE_RCLONE=1 ;;
        -h|--help) sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown option: $arg (see --help)"; exit 1 ;;
    esac
done

say()  { printf '\033[1m%s\033[0m\n' "$*"; }
warn() { printf '\033[33m! %s\033[0m\n' "$*"; }

command -v python3 >/dev/null || { echo "python3 is required (e.g. sudo apt install python3)"; exit 1; }
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' || { echo "Python 3.9 or newer is required"; exit 1; }

# ---------------------------------------------------------------- rclone

version_of() {   # "1.76.1" from `rclone version`, empty if it doesn't run
    "$1" version 2>/dev/null | head -1 | sed -E 's/^rclone v?//; s/-.*//' || true
}
at_least() {     # at_least 1.76.1 1.70.0
    [ -n "$1" ] && [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]
}
fetch() {        # URL to stdout
    if command -v curl >/dev/null; then curl -fsSL --retry 2 "$1"
    elif command -v wget >/dev/null; then wget -qO- "$1"
    else return 1; fi
}

# Downloads the official rclone build from rclone.org into $PREFIX/bin, checks it against the
# published SHA-256 checksum, and makes sure it runs. Needs no root and leaves any system rclone alone.
install_rclone() {
    local arch version zip tmp want got
    case "$(uname -m)" in
        x86_64|amd64)   arch=amd64 ;;
        aarch64|arm64)  arch=arm64 ;;
        armv7l|armv7*)  arch=arm-v7 ;;
        i386|i686)      arch=386 ;;
        *) warn "There's no official rclone build for $(uname -m)."; return 1 ;;
    esac
    command -v curl >/dev/null || command -v wget >/dev/null || { warn "Neither curl nor wget is installed."; return 1; }
    version="$(fetch https://downloads.rclone.org/version.txt | sed 's/^rclone //' | tr -d '\r\n')" || true
    [ -n "$version" ] || { warn "Could not reach downloads.rclone.org."; return 1; }
    zip="rclone-$version-linux-$arch.zip"
    say "Downloading rclone $version ($arch) from rclone.org…"
    tmp="$(mktemp -d)"
    if ! fetch "https://downloads.rclone.org/$version/$zip" > "$tmp/$zip"; then
        warn "The download failed."; rm -rf "$tmp"; return 1
    fi
    want="$(fetch "https://downloads.rclone.org/$version/SHA256SUMS" | awk -v f="$zip" '$2 == f { print $1 }')" || true
    got="$(python3 -c 'import hashlib, sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$tmp/$zip")"
    if [ -z "$want" ] || [ "$want" != "$got" ]; then
        warn "The download doesn't match rclone's published checksum; not installing it."; rm -rf "$tmp"; return 1
    fi
    python3 - "$tmp/$zip" "$tmp/rclone" <<'PY'
import shutil, sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    member = next(n for n in z.namelist() if n.endswith("/rclone"))
    with z.open(member) as src, open(sys.argv[2], "wb") as dst:
        shutil.copyfileobj(src, dst)
PY
    chmod 755 "$tmp/rclone"
    if [ -z "$(version_of "$tmp/rclone")" ]; then
        warn "The downloaded rclone doesn't run on this system."; rm -rf "$tmp"; return 1
    fi
    mkdir -p "$PREFIX/bin"
    mv -f "$tmp/rclone" "$PREFIX/bin/rclone"
    rm -rf "$tmp"
    say "Installed rclone $version for nasse-browser (official build, checksum verified)."
}

rclone_help() {
    warn "Install rclone $RCLONE_MIN or newer yourself:"
    warn "  Debian/Ubuntu: sudo apt install rclone     Fedora: sudo dnf install rclone     Arch: sudo pacman -S rclone"
    warn "  or the latest version: sudo -v; curl https://rclone.org/install.sh | sudo bash"
}

if [ "$ONLY_UPDATE_RCLONE" = 1 ]; then
    install_rclone && exit 0
    exit 1
fi

OWN_RCLONE="$PREFIX/bin/rclone"
OWN_V="$( [ -x "$OWN_RCLONE" ] && version_of "$OWN_RCLONE" || true)"
SYS_RCLONE="$(command -v rclone || true)"
SYS_V="$( [ -n "$SYS_RCLONE" ] && version_of "$SYS_RCLONE" || true)"
if at_least "$OWN_V" "$RCLONE_MIN"; then
    say "Using nasse-browser's own rclone $OWN_V (update it with: ./install.sh --update-rclone)"
elif at_least "$SYS_V" "$RCLONE_MIN"; then
    say "Found rclone $SYS_V"
else
    if [ -n "$SYS_V" ]; then
        why="rclone $SYS_V is older than $RCLONE_MIN (needed for streaming and resumable downloads)"
    else
        why="rclone was not found"
    fi
    if [ "$DOWNLOAD_RCLONE" = 1 ]; then
        say "$why: getting the official build for nasse-browser."
        if ! install_rclone; then
            warn "Could not download rclone. $why."
            rclone_help
        fi
    else
        warn "$why."
        rclone_help
    fi
fi

# The app itself.
mkdir -p "$PREFIX" "$BIN"
rm -rf "$PREFIX/app"
mkdir -p "$PREFIX/app"
cp -R "$HERE/nasse_browser" "$PREFIX/app/"
find "$PREFIX/app" -name '__pycache__' -prune -exec rm -rf {} +

# Qt for Python: system package if it's new enough, otherwise a private environment.
PY=""
if [ "$FORCE_VENV" = 0 ] && python3 -c 'import PySide6, sys; v = tuple(int(x) for x in PySide6.__version__.split(".")[:2]); sys.exit(0 if v >= (6, 5) else 1)' 2>/dev/null; then
    PY="$(command -v python3)"
    say "Using the system's PySide6"
else
    say "Creating a private Python environment with PySide6 (about 200 MB, one-time download)…"
    if ! python3 -m venv "$PREFIX/venv" 2>/dev/null; then
        echo "Could not create a Python environment. On Debian/Ubuntu: sudo apt install python3-venv"
        echo "(or install your distribution's PySide6 package, e.g. python3-pyside6.qtwidgets, and run this again)"
        exit 1
    fi
    "$PREFIX/venv/bin/pip" install --quiet --upgrade pip
    "$PREFIX/venv/bin/pip" install --quiet -r "$HERE/requirements.txt"
    PY="$PREFIX/venv/bin/python"
fi

cat > "$BIN/nasse-browser" <<EOF
#!/bin/sh
export PYTHONPATH="$PREFIX/app\${PYTHONPATH:+:\$PYTHONPATH}"
# rclone downloaded by the installer (if any) takes priority over an older system rclone.
[ -x "$PREFIX/bin/rclone" ] && export NASSE_RCLONE="$PREFIX/bin/rclone"
exec "$PY" -m nasse_browser "\$@"
EOF
chmod +x "$BIN/nasse-browser"

install -Dm644 "$HERE/nasse_browser/resources/nasse-browser.png" "$DATA/icons/hicolor/256x256/apps/nasse-browser.png"
mkdir -p "$DATA/applications"
cat > "$DATA/applications/nasse-browser.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=nasse-browser
GenericName=WebDAV File Browser
Comment=Browse and transfer files on a WebDAV server (rclone)
Exec=$BIN/nasse-browser
Icon=nasse-browser
Terminal=false
Categories=Network;FileTransfer;Utility;
Keywords=NAS;WebDAV;rclone;Synology;QNAP;Nextcloud;
StartupWMClass=nasse-browser
EOF
update-desktop-database "$DATA/applications" >/dev/null 2>&1 || true
gtk-update-icon-cache -f -t "$DATA/icons/hicolor" >/dev/null 2>&1 || true

# Qt 6.5+ on X11 needs libxcb-cursor; a missing library is the most common start-up error.
if [ "${XDG_SESSION_TYPE:-}" != "wayland" ] && command -v ldconfig >/dev/null && ! ldconfig -p 2>/dev/null | grep -q libxcb-cursor; then
    warn "libxcb-cursor seems to be missing (needed by Qt on X11). Install it if the app doesn't start:"
    warn "  Debian/Ubuntu: sudo apt install libxcb-cursor0     Fedora: sudo dnf install xcb-util-cursor"
fi
command -v secret-tool >/dev/null || warn "Optional: install secret-tool (Debian/Ubuntu: libsecret-tools) to keep the password in your keyring."

say "Installed. Start it from your applications menu, or run: nasse-browser"
case ":$PATH:" in *":$BIN:"*) ;; *) warn "$BIN is not in your PATH; the menu entry still works." ;; esac
