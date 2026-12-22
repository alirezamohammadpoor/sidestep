#!/bin/bash
# Builds "build/Paper Links.app" and signs it ad hoc.
set -euo pipefail
cd "$(dirname "$0")"

app="build/Paper Links.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/Info.plist"
swiftc -swift-version 6 -O -target "$(uname -m)-apple-macosx14.0" main.swift -o "$app/Contents/MacOS/PaperLinks"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
echo "Built $PWD/$app"
