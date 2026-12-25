#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DEST="$HOME/Applications/Curtains.app"
PLIST_DEST="$HOME/Library/LaunchAgents/com.local.curtaindaemon.plist"
LOCKSCREEN_BIN="/System/Library/CoreServices/RemoteManagement/AppleVNCServer.bundle/Contents/Support/LockScreen.app/Contents/MacOS/LockScreen"

if [ "$(uname -s)" != "Darwin" ]; then
    echo "Error: Curtains only supports macOS." >&2
    exit 1
fi

if [ ! -x "$LOCKSCREEN_BIN" ]; then
    echo "Error: Apple Screen Sharing LockScreen.app not found at $LOCKSCREEN_BIN" >&2
    exit 1
fi

cd "$SCRIPT_DIR"
make bundle

mkdir -p "$HOME/Applications" "$HOME/Library/LaunchAgents"
rm -rf "$APP_DEST"
cp -R "$SCRIPT_DIR/Curtains.app" "$APP_DEST"

sed "s|\$HOME|$HOME|g" "$SCRIPT_DIR/com.local.curtaindaemon.plist" > "$PLIST_DEST"

GUI_UID="$(id -u)"
launchctl bootout "gui/$GUI_UID" "$PLIST_DEST" 2>/dev/null || true
launchctl bootstrap "gui/$GUI_UID" "$PLIST_DEST"

echo "Installed Curtains.app to $APP_DEST and started LaunchAgent."
