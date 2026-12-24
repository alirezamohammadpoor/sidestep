#!/bin/bash
# Builds build/Sidestep.app. Signs with the first Apple Development identity,
# so the Accessibility permission survives rebuilds, else ad hoc.
#   VERSION=1.0.0 BUILD=42 ./build.sh   stamps a release version
set -euo pipefail
cd "$(dirname "$0")"

sparkle="vendor/Sparkle.framework"
if [ ! -d "$sparkle" ]; then
  echo "Sparkle is missing. Fetch it once (2.9.6, from the Sparkle project's own releases):"
  echo "  mkdir -p vendor && curl -L https://github.com/sparkle-project/Sparkle/releases/download/2.9.6/Sparkle-2.9.6.tar.xz | tar -xJ -C vendor Sparkle.framework bin/sign_update"
  exit 1
fi

app="build/Sidestep.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks"
cp Info.plist "$app/Contents/Info.plist"
[ -n "${VERSION:-}" ] && /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$app/Contents/Info.plist"
[ -n "${BUILD:-}" ] && /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD" "$app/Contents/Info.plist"
cp Fonts/*.ttf Fonts/OFL.txt AppIcon.icns "$app/Contents/Resources/"
ditto "$sparkle" "$app/Contents/Frameworks/Sparkle.framework"
swiftc -swift-version 6 -O -target "$(uname -m)-apple-macosx14.0" \
  -F vendor -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  main.swift Panel.swift Updates.swift -o "$app/Contents/MacOS/Sidestep"

identity=$(security find-identity -v -p codesigning | awk '/"Apple Development/ {print $2; exit}')
sign() { codesign --force --timestamp=none --sign "${identity:--}" "$@"; }
fw="$app/Contents/Frameworks/Sparkle.framework/Versions/B"
sign "$fw/XPCServices/Installer.xpc" "$fw/XPCServices/Downloader.xpc" "$fw/Autoupdate" "$fw/Updater.app"
sign "$app/Contents/Frameworks/Sparkle.framework"
sign "$app"
codesign --verify --deep --strict "$app"
echo "Built $PWD/$app, signed $([ -n "$identity" ] && echo "with Apple Development" || echo "ad hoc")"
