# curtains
Automatic local screen locking and Screen Sharing curtain daemon for macOS (`Curtains.app`).

## Install / Uninstall
```sh
./install.sh
./uninstall.sh
```
(Or via `make install` / `make uninstall`.)

## Menu Bar Controls
- **Engage Curtain**: Manually activates the curtain (enabled only while Screen Sharing is connected).
- **Pause Auto-Lock**: Toggles `~/Desktop/no-lock` to temporarily pause locking.
- **Quit Curtains**: Cleanly dismisses any active curtain and exits.

## Build & Test
```sh
make
make test
```
