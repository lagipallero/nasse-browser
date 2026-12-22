#!/bin/bash
# Packages the Linux version as build/nasse-browser-linux.tar.gz (copy it to the Linux machine,
# unpack, and run ./install.sh there).
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p build
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -R linux "$STAGE/nasse-browser-linux"
find "$STAGE" \( -name '__pycache__' -o -name '.DS_Store' \) -prune -exec rm -rf {} +
COPYFILE_DISABLE=1 tar -C "$STAGE" -czf build/nasse-browser-linux.tar.gz nasse-browser-linux
echo "Built build/nasse-browser-linux.tar.gz ($(du -h build/nasse-browser-linux.tar.gz | cut -f1))"
