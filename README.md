# SceneKit Watchdog 🐕

A lightweight macOS menu bar utility that monitors the `SceneKitQLThumbnailExtension` process and automatically kills it when memory usage exceeds **1 GB**.

## The Problem

The process at:
```
/System/Library/Frameworks/SceneKit.framework/PlugIns/
  SceneKitQLThumbnailExtension.appex/Contents/MacOS/
  SceneKitQLThumbnailExtension
```

is a known, aggressive memory leaker. It's triggered by Finder's QuickLook thumbnail generation for `.scn`, `.usdz`, `.dae`, and other 3D files. There is no official way to disable or throttle it — Apple provides no preference, `qlmanage` reset doesn't help, and disabling SIP to remove it is not practical.

This watchdog monitors the process every 5 seconds and kills it when it crosses the 1 GB threshold.

## Features

- **Menu bar icon** with color-coded status:
  - ⚪ Gray — process not running
  - 🟢 Green — process running, memory within limits
  - 🟡 Orange — process memory above 75% of threshold
  - 🔴 Red — process just killed
- **Live stats** in the dropdown menu (process count, PIDs, memory usage)
- **Kill counter** with timestamp of last kill
- **Manual "Kill Now"** button (⌘K) when the process is active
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

# Or copy to a permanent location
cp .build/release/SceneKitWatchdog /usr/local/bin/
```

## Install as Login Item (Auto-Start)

### Option A: LaunchAgent (recommended)

```bash
# Copy the plist
cp com.watchdog.scenekit.plist ~/Library/LaunchAgents/

# Make sure the binary is at the path referenced in the plist
# Default: /usr/local/bin/SceneKitWatchdog
cp .build/release/SceneKitWatchdog /usr/local/bin/

# Load it
launchctl load ~/Library/LaunchAgents/com.watchdog.scenekit.plist
```

To unload:
```bash
launchctl unload ~/Library/LaunchAgents/com.watchdog.scenekit.plist
```

### Option B: System Settings

1. Build the release binary
2. Open **System Settings → General → Login Items**
3. Add the `SceneKitWatchdog` binary

## Configuration

Constants are defined at the top of `Sources/main.swift`:

| Constant | Default | Description |
|---|---|---|
| `kMemoryThresholdBytes` | `1_073_741_824` (1 GB) | Memory limit before kill |
| `kPollingIntervalSeconds` | `5.0` | Check interval in seconds |
| `kTargetProcessPath` | (full path) | Exact path to the monitored binary |

## Requirements

- macOS 13 (Ventura) or later
- Swift 5.9+
- Xcode Command Line Tools

## License

MIT
