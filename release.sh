#!/bin/bash
# Builds the release downloads into build/release/:
#   nasse-browser-<version>-macos-universal.zip   Apple Silicon + Intel, with the official rclone (universal)
#   nasse-browser-<version>-linux.tar.gz           unpack and run ./install.sh
#   SHA256SUMS.txt
set -euo pipefail
cd "$(dirname "$0")"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Resources/Info.plist)"
OUT="build/release"
rm -rf "$OUT"
mkdir -p "$OUT"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "== nasse-browser $VERSION"

# ---- macOS: app binary for both architectures
for arch in arm64 x86_64; do
    swift build -c release --arch "$arch" 2>&1 | tail -1
done
[ -f Resources/AppIcon.icns ] || swift scripts/make-icon.swift .

# ---- rclone: official macOS builds from rclone.org, checksum-verified, combined into one universal binary
RV="$(curl -fsSL https://downloads.rclone.org/version.txt | sed 's/^rclone //' | tr -d '\r\n')"
curl -fsSL "https://downloads.rclone.org/$RV/SHA256SUMS" > "$TMP/SHA256SUMS"
for a in arm64 amd64; do
    zip="rclone-$RV-osx-$a.zip"
    curl -fsSL -o "$TMP/$zip" "https://downloads.rclone.org/$RV/$zip"
    want="$(awk -v f="$zip" '$2 == f { print $1 }' "$TMP/SHA256SUMS")"
    got="$(shasum -a 256 "$TMP/$zip" | cut -d' ' -f1)"
    [ -n "$want" ] && [ "$want" = "$got" ] || { echo "rclone $a: checksum mismatch"; exit 1; }
    unzip -q -o "$TMP/$zip" -d "$TMP/$a"
done
lipo -create "$TMP/arm64/rclone-$RV-osx-arm64/rclone" "$TMP/amd64/rclone-$RV-osx-amd64/rclone" -output "$TMP/rclone"
curl -fsSL "https://raw.githubusercontent.com/rclone/rclone/$RV/COPYING" > "$TMP/rclone-LICENSE.txt"
echo "rclone $RV (official builds, checksums verified)"

# ---- macOS: app bundle
APP="$OUT/nasse-browser.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create .build/arm64-apple-macosx/release/NasseBrowser .build/x86_64-apple-macosx/release/NasseBrowser \
     -output "$APP/Contents/MacOS/nasse-browser"
cp "$TMP/rclone" "$APP/Contents/MacOS/rclone"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
lipo -create .build/arm64-apple-macosx/release/VPNHelper .build/x86_64-apple-macosx/release/VPNHelper \
     -output "$APP/Contents/MacOS/vpn-helper"
cp Resources/vpn-setup.sh "$APP/Contents/Resources/vpn-setup.sh"
{ echo "nasse-browser includes rclone $RV (https://rclone.org), used under the MIT licence:"; echo; cat "$TMP/rclone-LICENSE.txt"; } \
    > "$APP/Contents/Resources/rclone-LICENSE.txt"

# Debug symbols contain the build folder's path, and with it the account name: leave them out.
strip -S "$APP/Contents/MacOS/nasse-browser" "$APP/Contents/MacOS/vpn-helper"
for b in nasse-browser vpn-helper; do
    if LC_ALL=C grep -qaF "$HOME" "$APP/Contents/MacOS/$b"; then echo "$b still contains $HOME"; exit 1; fi
done

SIGN_ID="nasse-browser Local Signing"
if security find-identity -p codesigning 2>/dev/null | grep -q "\"$SIGN_ID\""; then
    codesign --force --sign "$SIGN_ID" "$APP/Contents/MacOS/rclone"
    codesign --force --sign "$SIGN_ID" "$APP/Contents/MacOS/vpn-helper"
    codesign --force --sign "$SIGN_ID" "$APP"
else
    echo "\"$SIGN_ID\" is missing from the keychain. \"Check for Updates…\" only installs releases signed with it."
    exit 1
fi
# The same check the app makes before it installs an update.
REQUIREMENT="$(sed -n 's/.*static let requirement = #"\(.*\)"#$/\1/p' Sources/NasseBrowser/Update/UpdatePackage.swift)"
[ -n "$REQUIREMENT" ] || { echo "No signing requirement found in UpdatePackage.swift"; exit 1; }
codesign --verify --deep --strict -R="$REQUIREMENT" "$APP"
ditto -c -k --keepParent "$APP" "$OUT/nasse-browser-$VERSION-macos-universal.zip"
rm -rf "$APP"
echo "macOS: $(lipo -archs "$TMP/rclone" | tr ' ' '+') app and rclone"

# ---- Linux
./build-linux.sh >/dev/null
cp build/nasse-browser-linux.tar.gz "$OUT/nasse-browser-$VERSION-linux.tar.gz"

# ---- checksums
( cd "$OUT" && shasum -a 256 *.zip *.tar.gz > SHA256SUMS.txt )
echo "== build/release:"
ls -lh "$OUT" | awk 'NR > 1 { print "   " $5 "  " $9 }'
