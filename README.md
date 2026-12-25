# curtains
Automatic local screen locking and Screen Sharing curtain daemon for macOS (`curtain-daemon`).

## Build & Test
```sh
make
make test
```

## Install LaunchAgent
```sh
make install
launchctl bootout gui/$(id -u) ~/Library/LaunchAgents/com.local.curtaindaemon.plist 2>/dev/null
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.local.curtaindaemon.plist
```

Create `~/Desktop/no-lock` to temporarily bypass locking.
