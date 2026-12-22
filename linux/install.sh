#!/usr/bin/env bash
# Installs nasse-browser for the current user (no root needed):
#   ~/.local/share/nasse-browser/        the app (and its own Python environment if needed)
#   ~/.local/bin/nasse-browser           the launcher
#   ~/.local/share/applications/…        menu entry, plus the icon
#
#   ./install.sh          use the system's PySide6 if it's new enough, else a private environment
#   ./install.sh --venv   always use a private environment (downloads PySide6 with pip)
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
DATA="${XDG_DATA_HOME:-$HOME/.local/share}"
PREFIX="$DATA/nasse-browser"
BIN="$HOME/.local/bin"
FORCE_VENV=0
[ "${1:-}" = "--venv" ] && FORCE_VENV=1

say()  { printf '\033[1m%s\033[0m\n' "$*"; }
warn() { printf '\033[33m! %s\033[0m\n' "$*"; }

command -v python3 >/dev/null || { echo "python3 is required (e.g. sudo apt install python3)"; exit 1; }
python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' || { echo "Python 3.9 or newer is required"; exit 1; }

# rclone does the actual work.
if command -v rclone >/dev/null; then
    RV="$(rclone version 2>/dev/null | head -1 | sed -E 's/^rclone v?//')"
    if [ "$(printf '%s\n%s\n' "1.70.0" "${RV%%-*}" | sort -V | head -1)" != "1.70.0" ]; then
        warn "rclone $RV is older than 1.70: browsing and transfers work, but streaming to a media player and"
        warn "resumable downloads need 1.70+. Newer rclone: https://rclone.org/install/ (sudo -v; curl https://rclone.org/install.sh | sudo bash)"
    else
        say "Found rclone $RV"
    fi
else
    warn "rclone was not found. Install it before starting the app:"
    warn "  Debian/Ubuntu: sudo apt install rclone     Fedora: sudo dnf install rclone     Arch: sudo pacman -S rclone"
    warn "  or the latest version: sudo -v; curl https://rclone.org/install.sh | sudo bash"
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
exec "$PY" -m nasse_browser "\$@"
EOF
chmod +x "$BIN/nasse-browser"

install -Dm644 "$HERE/nasse_browser/resources/nasse-browser.png" "$DATA/icons/hicolor/256x256/apps/nasse-browser.png"
mkdir -p "$DATA/applications"
cat > "$DATA/applications/nasse-browser.desktop" <<EOF
[Desktop Entry]
Type=Application
Name=nasse-browser
GenericName=NAS File Browser
Comment=Browse and transfer files on a WebDAV NAS (rclone)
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
