#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"
app="dist/SwipeSpace.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" .build
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/SwipeSpace.icns "$app/Contents/Resources/"
xcrun swiftc -target arm64-apple-macosx14.0 -module-cache-path .build \
  -parse-as-library -O Sources/SwipeSpace.swift -o "$app/Contents/MacOS/SwipeSpace"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
printf 'Built %s\n' "$app"
