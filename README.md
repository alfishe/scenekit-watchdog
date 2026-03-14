# SceneKit Watchdog 🐕

A lightweight macOS menu bar utility that monitors the `SceneKitQLThumbnailExtension` process and automatically kills it when memory usage exceeds **1 GB**.

<p align="center">
  <img src="doc/menu-screenshot.png" alt="SceneKit Watchdog menu" width="280">
</p>

## The Problem

The process at:
```
/System/Library/Frameworks/SceneKit.framework/PlugIns/
  SceneKitQLThumbnailExtension.appex/Contents/MacOS/
  SceneKitQLThumbnailExtension
```

is a known, aggressive memory leaker. It's triggered by Finder's QuickLook thumbnail generation for `.scn`, `.usdz`, `.dae`, and other 3D files. There is no official way to disable or throttle it — Apple provides no preference, `qlmanage` reset doesn't help, and disabling SIP to remove it is not practical.

This watchdog monitors the process every 2 seconds and kills it when it crosses the 1 GB threshold.

## Features

- **Menu bar icon** with color-coded status:
  - ⚪ Gray — process not running
  - 🟢 Green — process running, memory within limits
  - 🟡 Orange — process memory above 75% of threshold
  - 🔴 Red — process just killed
- **Live stats** in the dropdown menu (PID, memory usage vs threshold)
- **Session statistics** — kill counter with timestamp of last kill
- **Manual "Kill Now"** button (⌘K) when the process is active
- **Launch at Login** — one-click toggle to auto-start via LaunchAgent
- **No dock icon** — runs entirely in the menu bar
- **Refreshes on menu open** — always shows current data

## Privileges

**No elevated privileges are required.** The `SceneKitQLThumbnailExtension` process runs under your user account (it's a QuickLook extension spawned by `QuickLookUIService`). Any process running as the same user can send it a `SIGKILL` signal via the standard `kill()` syscall. This is standard UNIX process management — no `sudo`, no SIP modifications, no entitlements needed.

If for some reason the kill fails (permissions change in a future macOS), the app logs the failure and continues monitoring.

## Build & Run

```bash
# Build
swift build -c release

# Run directly
.build/release/SceneKitWatchdog
```

## Install as App

```bash
# Build the .app bundle
swift build -c release

APP="/Applications/Development/SceneKit Watchdog.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/SceneKitWatchdog "$APP/Contents/MacOS/"
cp Resources/Info.plist "$APP/Contents/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"

# Launch
open -a "$APP"
```

Then click the shield icon in the menu bar → **Launch at Login** to auto-start on boot.

## Configuration

Constants are defined at the top of `Sources/main.swift`:

| Constant | Default | Description |
|---|---|---|
| `kMemoryThresholdBytes` | `1_073_741_824` (1 GB) | Memory limit before kill |
| `kPollingIntervalSeconds` | `2.0` | Check interval in seconds |
| `kTargetProcessPath` | (full path) | Exact path to the monitored binary |

## Requirements

- macOS 13 (Ventura) or later
- Swift 5.9+
- Xcode Command Line Tools

## License

MIT
