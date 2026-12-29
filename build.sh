#!/bin/bash
# Builds Autodim-Plus.app. Usage: ./build.sh [destination directory, default: ~/Applications]
set -euo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)"
DEST="${1:-$HOME/Applications}"
APP="$DEST/Autodim-Plus.app"

mkdir -p "$APP/Contents/MacOS"
swiftc -O "$SRC/autodim.swift" -o "$APP/Contents/MacOS/autodim-plus"
/bin/cp -f "$SRC/Info.plist" "$APP/Contents/Info.plist"
codesign --force --sign - "$APP"
echo "Built: $APP"
