#!/bin/bash
# Builds build/nasse-browser.app.
#   ./build.sh              release build, bundles rclone from PATH if found
#   NO_RCLONE=1 ./build.sh  don't bundle rclone (the app then uses the system one)
set -euo pipefail
cd "$(dirname "$0")"

swift build -c release

[ -f Resources/AppIcon.icns ] || swift scripts/make-icon.swift .

APP="build/nasse-browser.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$(swift build -c release --show-bin-path)/NasseBrowser" "$APP/Contents/MacOS/nasse-browser"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
# VPN: the helper (installed root-owned by the one-time setup) and the setup script.
cp "$(swift build -c release --show-bin-path)/VPNHelper" "$APP/Contents/MacOS/vpn-helper"
cp Resources/vpn-setup.sh "$APP/Contents/Resources/vpn-setup.sh"

if [ -z "${NO_RCLONE:-}" ] && command -v rclone >/dev/null; then
    RCLONE_BIN="$(realpath "$(command -v rclone)")"
    cp "$RCLONE_BIN" "$APP/Contents/MacOS/rclone"
    echo "Bundled $(rclone version | head -1) from $RCLONE_BIN"
else
    echo "rclone not bundled: the app will look for it in /opt/homebrew/bin, /usr/local/bin and PATH"
fi

# Sign with a stable local certificate if there is one, so macOS treats each rebuild as the same app
# (no Keychain prompts after rebuilding). Create it once with: ./scripts/make-signing-cert.sh
SIGN_ID="nasse-browser Local Signing"
if security find-identity -p codesigning | grep -q "\"$SIGN_ID\""; then
    codesign --force --sign "$SIGN_ID" "$APP/Contents/MacOS/rclone" 2>/dev/null || true
    codesign --force --sign "$SIGN_ID" "$APP/Contents/MacOS/vpn-helper"
    codesign --force --sign "$SIGN_ID" "$APP"
    echo "Signed with \"$SIGN_ID\""
else
    codesign --force --deep --sign - "$APP" >/dev/null
    echo "Signed ad-hoc (run ./scripts/make-signing-cert.sh once to stop Keychain prompts after rebuilds)"
fi
echo "Built $APP"
