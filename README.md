# curtains
Automatic local screen locking and Screen Sharing curtain daemon for macOS (`Curtains.app`).

## Install / Uninstall
```sh
./install.sh
./uninstall.sh
```
(Or via `make install` / `make uninstall`.)

## Menu Bar Controls
- **Show Curtain Now / Hide Curtain Now**: Temporarily shows or hides the curtain for the current Screen Sharing session (resets on disconnect).
- **Pause Auto-Show Curtain / Resume Auto-Show Curtain**: Persistently pauses or resumes automatic curtaining across sessions.
- **Open Log...**: Opens `~/Library/Logs/curtain-daemon.log`.
- **Quit Curtains**: Cleanly dismisses any active curtain and exits.

## Build & Test
```sh
make
make test
```
