# SquareSnap

Menu-bar app for macOS 14+ (built for Sequoia). For the apps you choose, it keeps their windows **square** and can pin each window's top edge **flush to the menu bar**.

## Build and run

```sh
./build.sh            # → build/SquareSnap.app (signed with your Developer ID if available)
./build.sh --install  # → copies to /Applications and launches
```

The first time it runs, grant Accessibility access in System Settings → Privacy & Security → Accessibility. Because the app has a stable signature, the permission stays in place after rebuilds.

## Recommended macOS settings

In System Settings → Desktop & Dock:
- Turn off **Tiled windows have margins**.
- Turn off **Drag windows to menu bar to fill screen**.

## How it works

- `WindowManager.swift` sets up an `AXObserver` for each selected app that is running. It responds to windows being created, resized or moved.
- The side length comes from whichever dimension you dragged, capped at the screen's visible area.
- The top edge sits at the bottom of the menu bar, measured per screen from `NSScreen.visibleFrame`, so it handles both notched and non-notched displays.
- Only standard windows that can be resized are touched. Dialogs, panels, full-screen and minimised windows are left alone.
- If an app refuses a size (because of a minimum size or resize steps), SquareSnap stops retrying instead of fighting it.
