#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

APP="$HOME/Applications/BenQ Brightness.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp Info.plist "$APP/Contents/Info.plist"

swiftc -O -target arm64-apple-macosx14.0 \
  -framework AppKit -framework IOKit -framework ServiceManagement \
  -framework ApplicationServices -framework Carbon \
  -o "$APP/Contents/MacOS/BenQBrightness" \
  Sources/main.swift Sources/DDC.swift Sources/App.swift

codesign --force --sign - "$APP"
echo "Built $APP"
