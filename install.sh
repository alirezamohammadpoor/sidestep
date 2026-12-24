#!/bin/bash
# Builds Sidestep, puts it in ~/Applications and starts it at login.
set -euo pipefail
cd "$(dirname "$0")"
./build.sh

id="com.alirezamohammadpoor.sidestep"
app="$HOME/Applications/Sidestep.app"
agent="$HOME/Library/LaunchAgents/$id.plist"

pkill -x Sidestep 2>/dev/null && sleep 1 || true
mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
rm -rf "$app" && ditto build/Sidestep.app "$app"

cat > "$agent" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key><string>$id</string>
	<key>AssociatedBundleIdentifiers</key><string>$id</string>
	<key>ProgramArguments</key><array><string>$app/Contents/MacOS/Sidestep</string></array>
	<key>RunAtLoad</key><true/>
	<key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
	<key>LimitLoadToSessionType</key><string>Aqua</string>
	<key>ProcessType</key><string>Interactive</string>
</dict>
</plist>
PLIST

open "$app"
echo "Installed. Click the Sidestep icon in the menu bar and choose Allow access."
echo "To remove: quit Sidestep, then delete $app and $agent"
