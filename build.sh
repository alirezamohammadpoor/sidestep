#!/bin/bash
# Builds "build/Paper Links.app". Signs with the first Apple Development
# identity, so the Accessibility permission survives rebuilds, else ad hoc.
set -euo pipefail
cd "$(dirname "$0")"

app="build/Paper Links.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp Info.plist "$app/Contents/Info.plist"
swiftc -swift-version 6 -O -target "$(uname -m)-apple-macosx14.0" main.swift -o "$app/Contents/MacOS/PaperLinks"
identity=$(security find-identity -v -p codesigning | awk '/"Apple Development/ {print $2; exit}')
codesign --force --timestamp=none --sign "${identity:--}" "$app"
codesign --verify --strict "$app"
echo "Built $PWD/$app, signed $([ -n "$identity" ] && echo "with Apple Development" || echo "ad hoc")"
