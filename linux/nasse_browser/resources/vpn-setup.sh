#!/bin/sh
# nasse-browser VPN setup (Linux). Run once with administrator rights through pkexec:
#
#   pkexec /bin/sh vpn-setup.sh install <vpn_helper.py> <uid>
#   pkexec /bin/sh vpn-setup.sh uninstall <uid>
#
# install: makes sure openvpn is installed (with the system's package manager), installs the
# helper root-owned, and adds a sudoers rule that lets only that user run exactly
# "vpn-helper check|connect|disconnect" without a password.
set -eu
PATH=/usr/sbin:/usr/bin:/sbin:/bin
DEST=/usr/local/libexec/nasse-browser
HELPER="$DEST/vpn-helper"
SUDOERS=/etc/sudoers.d/nasse-browser

[ "$(id -u)" = 0 ] || { echo "vpn-setup: must run as root" >&2; exit 1; }
check_uid() {
    case "$1" in ''|*[!0-9]*) echo "vpn-setup: bad user id" >&2; exit 1 ;; esac
    [ "$1" != 0 ] || { echo "vpn-setup: refusing to set this up for root" >&2; exit 1; }
}

install_openvpn() {
    for p in /usr/sbin/openvpn /usr/bin/openvpn /sbin/openvpn; do [ -x "$p" ] && return 0; done
    echo "Installing openvpn…"
    if command -v apt-get >/dev/null; then DEBIAN_FRONTEND=noninteractive apt-get install -y openvpn
    elif command -v dnf >/dev/null; then dnf install -y openvpn
    elif command -v zypper >/dev/null; then zypper --non-interactive install openvpn
    elif command -v pacman >/dev/null; then pacman -S --noconfirm --needed openvpn
    else echo "vpn-setup: install openvpn with your package manager, then run the setup again" >&2; exit 1
    fi
}

case "${1:-}" in
install)
    SRC="$2"; USERID="$3"
    check_uid "$USERID"
    [ -f "$SRC" ] || { echo "vpn-setup: helper not found: $SRC" >&2; exit 1; }
    command -v python3 >/dev/null || { echo "vpn-setup: python3 is required" >&2; exit 1; }
    command -v sudo >/dev/null || { echo "vpn-setup: sudo is required" >&2; exit 1; }
    install_openvpn

    mkdir -p "$DEST"
    # Root-owned copy; run with the system python3 in isolated mode (-I).
    { echo "#!$(command -v python3) -I"; tail -n +2 "$SRC"; } > "$HELPER.tmp"
    chown root:root "$HELPER.tmp"
    chmod 755 "$HELPER.tmp"
    mv "$HELPER.tmp" "$HELPER"
    chown root:root "$DEST"
    chmod 755 "$DEST"

    RULE="$(mktemp)"
    printf '# nasse-browser: lets this user start/stop its VPN through the root-owned helper only.\n' > "$RULE"
    printf '#%s ALL=(root) NOPASSWD: %s check, %s connect, %s disconnect\n' "$USERID" "$HELPER" "$HELPER" "$HELPER" >> "$RULE"
    if visudo -c -q -f "$RULE"; then
        chown root:root "$RULE"
        chmod 0440 "$RULE"
        mv "$RULE" "$SUDOERS"
    else
        rm -f "$RULE"
        echo "vpn-setup: the sudoers rule didn't pass visudo" >&2
        exit 1
    fi
    SUDO_UID="$USERID" "$HELPER" check
    echo "installed"
    ;;

uninstall)
    USERID="${2:-}"
    check_uid "$USERID"
    [ -x "$HELPER" ] && SUDO_UID="$USERID" "$HELPER" disconnect >/dev/null 2>&1 || true
    rm -rf "$DEST" /run/nasse-browser /var/lib/nasse-browser-vpn
    rm -f "$SUDOERS"
    echo "uninstalled"
    ;;

*)
    echo "usage: vpn-setup.sh install <vpn_helper.py> <uid> | uninstall <uid>" >&2
    exit 1
    ;;
esac
