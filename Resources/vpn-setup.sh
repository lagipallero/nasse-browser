#!/bin/sh
# nasse-browser VPN setup. Run once with administrator rights (the app asks macOS to show the
# password dialog):
#
#   vpn-setup.sh install <vpn-helper binary> <openvpn binary> <uid>
#   vpn-setup.sh uninstall <uid>
#
# install: copies the helper and openvpn (plus the Homebrew libraries it needs, rewired to load
# only these private copies) into a root-owned folder, and adds a sudoers rule that lets only
# that user run exactly "vpn-helper check|connect|disconnect" without a password.
#
# For tests without root: NASSE_SETUP_TEST_DEST=<folder> installs there and skips the root-only
# steps (ownership and the sudoers file, which is still checked with visudo).
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin
DEST="${NASSE_SETUP_TEST_DEST:-/Library/PrivilegedHelperTools/local.nasse-browser}"
SUDOERS=/etc/sudoers.d/nasse-browser
TESTING=0
[ -n "${NASSE_SETUP_TEST_DEST:-}" ] && [ "$(id -u)" != 0 ] && TESTING=1
[ "$TESTING" = 1 ] || [ "$(id -u)" = 0 ] || { echo "vpn-setup: must run as root" >&2; exit 1; }

check_uid() {
    case "$1" in ''|*[!0-9]*) echo "vpn-setup: bad user id" >&2; exit 1 ;; esac
    [ "$1" != 0 ] || { echo "vpn-setup: refusing to set this up for root" >&2; exit 1; }
}

# Non-system libraries a Mach-O file links to (Homebrew's, under /opt/homebrew or /usr/local).
deps() {
    otool -L "$1" | awk 'NR > 1 { print $1 }' | grep -v -e '^/usr/lib/' -e '^/System/' -e '^@' || true
}

case "${1:-}" in
install)
    HELPER="$2"; OPENVPN="$3"; USERID="$4"
    check_uid "$USERID"
    [ -x "$HELPER" ] || { echo "vpn-setup: helper not found: $HELPER" >&2; exit 1; }
    [ -x "$OPENVPN" ] || { echo "vpn-setup: openvpn not found: $OPENVPN (install it with: brew install openvpn)" >&2; exit 1; }
    command -v otool >/dev/null && command -v install_name_tool >/dev/null || {
        echo "vpn-setup: the Xcode Command Line Tools are needed (xcode-select --install)" >&2; exit 1; }

    STAGE="$(mktemp -d)"
    trap 'rm -rf "$STAGE"' EXIT
    mkdir -p "$STAGE/openvpn/bin" "$STAGE/openvpn/lib"
    cp "$HELPER" "$STAGE/vpn-helper"
    cp "$(realpath "$OPENVPN")" "$STAGE/openvpn/bin/openvpn"

    # Copy every library openvpn needs (and what those need), then point all references at the copies.
    todo="$(deps "$STAGE/openvpn/bin/openvpn")"
    done_list=""
    while [ -n "$todo" ]; do
        next=""
        for lib in $todo; do
            name="$(basename "$lib")"
            case " $done_list " in *" $name "*) continue ;; esac
            cp "$(realpath "$lib")" "$STAGE/openvpn/lib/$name"
            chmod u+w "$STAGE/openvpn/lib/$name"
            done_list="$done_list $name"
            next="$next $(deps "$STAGE/openvpn/lib/$name")"
        done
        todo="$(echo $next)"
    done
    for ref in $(deps "$STAGE/openvpn/bin/openvpn"); do
        install_name_tool -change "$ref" "@executable_path/../lib/$(basename "$ref")" "$STAGE/openvpn/bin/openvpn" 2>/dev/null
    done
    for name in $done_list; do
        f="$STAGE/openvpn/lib/$name"
        install_name_tool -id "@loader_path/$name" "$f" 2>/dev/null
        for ref in $(deps "$f"); do
            install_name_tool -change "$ref" "@loader_path/$(basename "$ref")" "$f" 2>/dev/null
        done
    done
    # Rewiring invalidates the signatures; Apple Silicon only runs signed code.
    for f in "$STAGE"/openvpn/lib/*.dylib "$STAGE/openvpn/bin/openvpn"; do
        [ -e "$f" ] && codesign --force --sign - "$f" 2>/dev/null
    done
    remaining="$(deps "$STAGE/openvpn/bin/openvpn"; for f in "$STAGE"/openvpn/lib/*.dylib; do [ -e "$f" ] && deps "$f"; done)"
    [ -z "$remaining" ] || { echo "vpn-setup: libraries still point outside: $remaining" >&2; exit 1; }
    "$STAGE/openvpn/bin/openvpn" --version >/dev/null 2>&1 || [ $? = 1 ] || {
        echo "vpn-setup: the copied openvpn doesn't run" >&2; exit 1; }

    RULE="$STAGE/sudoers"
    H="$DEST/vpn-helper"
    printf '# nasse-browser: lets this user start/stop its VPN through the root-owned helper only.\n' > "$RULE"
    printf '#%s ALL=(root) NOPASSWD: %s check, %s connect, %s disconnect\n' "$USERID" "$H" "$H" "$H" >> "$RULE"
    visudo -c -q -f "$RULE" || { echo "vpn-setup: the sudoers rule didn't pass visudo" >&2; exit 1; }

    rm -rf "$DEST"
    mkdir -p "$(dirname "$DEST")"
    mv "$STAGE" "$DEST"
    trap - EXIT
    rm -f "$DEST/sudoers.stage"
    if [ "$TESTING" = 1 ]; then
        mv "$DEST/sudoers" "$DEST/sudoers.checked"
        echo "installed (test mode) in $DEST"
        exit 0
    fi
    rm -f "$DEST/sudoers"
    chown -R root:wheel "$DEST"
    chmod -R go-w "$DEST"
    chmod 755 "$DEST" "$DEST/vpn-helper" "$DEST/openvpn" "$DEST/openvpn/bin" "$DEST/openvpn/bin/openvpn" "$DEST/openvpn/lib"
    printf '#%s ALL=(root) NOPASSWD: %s check, %s connect, %s disconnect\n' "$USERID" "$H" "$H" "$H" > "$SUDOERS.tmp"
    chmod 0440 "$SUDOERS.tmp"
    chown root:wheel "$SUDOERS.tmp"
    visudo -c -q -f "$SUDOERS.tmp" && mv "$SUDOERS.tmp" "$SUDOERS"
    echo "installed"
    ;;

uninstall)
    USERID="${2:-}"
    check_uid "$USERID"
    if [ -x "$DEST/vpn-helper" ] && [ "$TESTING" = 0 ]; then
        SUDO_UID="$USERID" "$DEST/vpn-helper" disconnect >/dev/null 2>&1 || true
    fi
    rm -rf "$DEST"
    if [ "$TESTING" = 0 ]; then
        rm -f "$SUDOERS"
        rm -rf "/Library/Application Support/local.nasse-browser-vpn" /var/run/local.nasse-browser
    fi
    echo "uninstalled"
    ;;

*)
    echo "usage: vpn-setup.sh install <helper> <openvpn> <uid> | uninstall <uid>" >&2
    exit 1
    ;;
esac
