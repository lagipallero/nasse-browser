#!/usr/bin/env bash
# Removes nasse-browser. Settings, the log and the saved password are kept unless you pass --purge.
set -euo pipefail
DATA="${XDG_DATA_HOME:-$HOME/.local/share}"
rm -rf "$DATA/nasse-browser"
rm -f "$HOME/.local/bin/nasse-browser" "$DATA/applications/nasse-browser.desktop" \
      "$DATA/icons/hicolor/256x256/apps/nasse-browser.png"
update-desktop-database "$DATA/applications" >/dev/null 2>&1 || true
if [ "${1:-}" = "--purge" ]; then
    rm -rf "${XDG_CONFIG_HOME:-$HOME/.config}/nasse-browser" "${XDG_STATE_HOME:-$HOME/.local/state}/nasse-browser" \
           "${XDG_CACHE_HOME:-$HOME/.cache}/nasse-browser"
    if command -v secret-tool >/dev/null; then
        for account in webdav-password vpn-password vpn-key-password dsm-password dsm-device; do
            secret-tool clear service nasse-browser account "$account" 2>/dev/null || true
        done
    fi
    echo "nasse-browser and its settings were removed."
else
    echo "nasse-browser was removed. Settings are kept in ~/.config/nasse-browser (use --purge to remove them too)."
fi
