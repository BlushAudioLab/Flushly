# Flushly

**Square off rounded window corners on macOS so full-width windows sit flush against the menu bar and Dock.**

On macOS, every window has rounded corners. When a window stretches the full width of the screen, those corners leave small notches of desktop showing at its edges. There's also a thin strip of desktop between the window and the menu bar. Flushly fills those gaps with colour matched to the window, so it looks squared off and flush with the edges of the screen.

Flushly is a small menu-bar app. It never moves or resizes your windows.

Nobody really needs this. It only exists because I got annoyed at a few pixels of desktop poking out around the window corners and between the menu bar at the top of the window. It doesn't even properly square off the window, it just masks the corners (see [Limitations](#limitations)). If this sort of thing annoys you too, and you don't want to turn off SIP on your Mac, you're welcome.

## What it does

- **Top corners** are squared off when a window touches the menu bar and reaches both sides of the screen.
- **Bottom corners** are squared off when a window touches the Dock (or the bottom of the screen) and reaches both sides.
- **The strip under the menu bar** is covered too. macOS reserves slightly more space for the menu bar than it draws, leaving a thin line of desktop above windows. On a notched MacBook it's about 1pt.
- **Colours match each window.** Flushly samples the colour just inside a window's top and bottom edges and uses that for the corners. You can also pick Auto (light/dark), black, white or any custom colour.
- **It only affects the apps you choose.**

When you drag or resize a window, Flushly briefly steps aside so you see the normal rounded corners while it moves. It squares them off again once the window is still.

## Requirements

- macOS 14 Sonoma or later. Developed and tested on macOS 15 Sequoia.
- Works on displays with or without a notch.

## Install

### Homebrew

```sh
brew install --cask blushaudiolab/flushly/flushly
```

### Build from source

You need Xcode or the Xcode Command Line Tools (Swift 5.9+).

```sh
git clone https://github.com/BlushAudioLab/Flushly.git
cd Flushly
./build.sh --install   # builds, copies to /Applications and launches
```

`./build.sh` on its own builds `build/Flushly.app` without installing it. The script signs the app with the first Developer ID or Apple Development identity in your keychain. Set `SIGN_IDENTITY` to choose a different one. If you don't have one, it signs the app ad hoc, but then macOS asks you to grant the permissions again after every rebuild.

## Permissions

Flushly asks for two permissions in **System Settings → Privacy & Security**:

| Permission | Why it's needed |
| --- | --- |
| **Accessibility** | To watch the windows of the apps you choose and notice when they open, move, resize or close. Flushly only reads window positions and never moves or resizes windows. |
| **Screen Recording** | Only needed for **Match Window** colours. Flushly captures a one-point-high strip just inside a window's top and bottom edges to read its colour. It does this only when a window settles into place or you switch apps. Nothing is saved or sent anywhere. Without this permission, Flushly falls back to a neutral light or dark grey. |

While Flushly samples a window's colour, macOS may briefly show its screen-recording indicator. macOS may also ask from time to time whether Flushly should keep Screen Recording access.

## Using Flushly

Click the Flushly icon in the menu bar:

- **Enabled**: turns Flushly on or off.
- **Square Top Corners** and **Square Bottom Corners**: switch each pair of corners on or off.
- **Corner Colour**: choose Match Window (the default), Auto (Light/Dark), Black, White or Custom.
- **Apps**: tick the apps Flushly should manage, or use **Add App…** to choose one that isn't running.
- **Launch at Login**

If the menu-bar icon is hidden behind the notch, open Flushly again from Finder or Spotlight and the menu will pop up where the pointer is.

### Recommended macOS settings

In **System Settings → Desktop & Dock**, turn off **Tiled windows have margins** so tiled windows reach the edges of the screen.

## Limitations

- **Corners are filled, not cut.** macOS doesn't let one app change another app's window corner radius unless System Integrity Protection is switched off. Flushly therefore places a borderless window behind each managed window, with coloured bands that show only where the rounded corners leave gaps. The thin outline macOS draws around windows keeps its curve.
- Full-screen, minimised and non-standard windows (dialogs, panels, sheets) are left alone.
- Flushly uses `_AXUIElementGetWindow`, a private but long-stable function also used by window managers such as Rectangle and yabai, to match Accessibility windows to on-screen windows. That, and its need for Accessibility access, means Flushly can't be sandboxed or sold in the Mac App Store.

## Alternatives

If you're happy to switch off System Integrity Protection, these tools change the real corner radius by injecting code into other apps, which Flushly can't do:

- [apple-sharpener](https://github.com/aspauldingcode/apple-sharpener), with the [Ammonia](https://github.com/CoreBedtime/ammonia) injector
- [CornerFix](https://github.com/makalin/CornerFix)

Flushly is for when you'd rather leave SIP on, or can't turn it off, for example on a managed Mac.

## How it works

- `WindowManager.swift` sets up an `AXObserver` for each selected app that's running. It tracks standard windows and keeps a "corner filler" window ordered directly behind each one.
- Each filler has two bands, one along the top and one along the bottom. A band shows only when the window spans that edge of the screen's visible area (`NSScreen.visibleFrame`), within 2pt.
- The filler overrides `constrainFrameRect` so it can extend into the strip under the menu bar, where apps won't let their own windows go.
- A filler hides when its window moves or resizes, and comes back once the window is still and the mouse button is up.
- `ColorSampler.swift` uses ScreenCaptureKit to capture 1pt strips inside the window's edges, and uses the most common colour along each strip so buttons and tabs don't skew the result.

## Privacy

Flushly makes no network connections. The only data it stores is its own preferences: your chosen apps, corner options and colour.

## Licence

MIT. See [LICENSE](LICENSE).
