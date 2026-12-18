# SquareSnap

Menu-bar app for macOS 14+ (built for Sequoia). For the apps you choose, it gives their windows **squared-off corners** (a solid backing fills the rounded corners) when a window fills the whole top of the screen (touching the menu bar, edge to edge). It can also pin each window's top edge **flush to the menu bar**. It never changes a window's size.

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
- The top edge sits at the bottom of the menu bar, measured per screen from `NSScreen.visibleFrame`, so it handles both notched and non-notched displays.
- Only standard windows that can be resized are touched. Dialogs, panels, full-screen and minimised windows are left alone.
- Apps won't sit under the menu bar, which leaves a thin strip (about 1pt on notched MacBooks). The backing window isn't constrained, so it stretches up to cover that strip.
- macOS doesn't let another app change a window's real corner radius without turning off SIP, so the corners are filled with a colour rather than truly cut square.
