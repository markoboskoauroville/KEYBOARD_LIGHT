#!/bin/sh
# Keyboard Light Service (Mantra): built ONLY by GitHub Actions (.github/workflows/mac-swift.yml). Never run on the Mac.
set -e
cd "$(dirname "$0")"
V=$(sed -n 's/^let VERSION = \([0-9]*\)/\1/p' app/App.swift)
APP="build/Keyboard Light Service (Mantra).app"
rm -rf build
mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 -parse-as-library -o "$APP/Contents/MacOS/Keyboard Light Service (Mantra)" app/*.swift -framework AppKit
sed "s/__VERSION__/$V/g" Info.plist > "$APP/Contents/Info.plist"
codesign --force -s "${SIGN:-Mantra Apps}" "$APP"
echo "built $APP (v$V)"
