#!/bin/bash
# Builds "build/Sidestep.app". Signs with the first Apple Development
# identity, so the Accessibility permission survives rebuilds, else ad hoc.
set -euo pipefail
cd "$(dirname "$0")"

app="build/Sidestep.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
mkdir -p "$app/Contents/Resources"
cp Info.plist "$app/Contents/Info.plist"
cp Fonts/*.ttf Fonts/OFL.txt "$app/Contents/Resources/"
swiftc -swift-version 6 -O -target "$(uname -m)-apple-macosx14.0" main.swift Panel.swift -o "$app/Contents/MacOS/Sidestep"
identity=$(security find-identity -v -p codesigning | awk '/"Apple Development/ {print $2; exit}')
codesign --force --timestamp=none --sign "${identity:--}" "$app"
codesign --verify --strict "$app"
echo "Built $PWD/$app, signed $([ -n "$identity" ] && echo "with Apple Development" || echo "ad hoc")"
