# curtains
Automatic local screen locking and Screen Sharing curtain daemon for macOS (`Curtains.app`).

## Install / Uninstall
```sh
./install.sh
./uninstall.sh
```
(Or via `make install` / `make uninstall`.)

## Menu Bar Controls
- **Show Curtain Now / Hide Curtain Now**: Manually shows or hides the curtain while Screen Sharing is connected (hiding pauses Auto-Show Curtain).
- **Pause Auto-Show Curtain / Resume Auto-Show Curtain**: Pauses or resumes automatic curtaining.
- **Open Log...**: Opens `~/Library/Logs/curtain-daemon.log`.
- **Quit Curtains**: Cleanly dismisses any active curtain and exits.

## Build & Test
```sh
make
make test
```
