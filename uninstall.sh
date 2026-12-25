#!/bin/bash
set -euo pipefail

APP_DEST="$HOME/Applications/Curtains.app"
PLIST_DEST="$HOME/Library/LaunchAgents/com.local.curtaindaemon.plist"
LEGACY_BIN="$HOME/Work/bin/curtain-daemon"
GUI_UID="$(id -u)"

launchctl bootout "gui/$GUI_UID" "$PLIST_DEST" 2>/dev/null || true
rm -f "$PLIST_DEST" "$LEGACY_BIN"
rm -rf "$APP_DEST"

echo "Uninstalled Curtains.app and removed LaunchAgent."
