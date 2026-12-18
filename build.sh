#!/bin/zsh
# Build SquareSnap.app, sign it, and optionally install to /Applications.
#   ./build.sh            → build/SquareSnap.app
#   ./build.sh --install  → also copy to /Applications and launch
set -euo pipefail
cd "${0:A:h}"

APP=build/SquareSnap.app
swift build -c release

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp .build/release/SquareSnap "$APP/Contents/MacOS/SquareSnap"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# Sign with a stable identity so the Accessibility grant survives rebuilds.
# Override with SIGN_IDENTITY=...; falls back to ad-hoc (permission resets each build).
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application|Apple Development/ {print $2; exit}')}"
if [[ -n "$IDENTITY" ]]; then
  codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$APP"
else
  echo "No signing identity found; using ad-hoc signature."
  codesign --force --sign - "$APP"
fi
echo "Built $APP"

if [[ "${1:-}" == "--install" ]]; then
  pkill -x SquareSnap || true
  rm -rf /Applications/SquareSnap.app
  cp -R "$APP" /Applications/
  open /Applications/SquareSnap.app
  echo "Installed to /Applications and launched."
fi
