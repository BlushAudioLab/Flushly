#!/bin/zsh
# Build Flushly.app and sign it.
#   ./build.sh            → build/Flushly.app (for your own Mac)
#   ./build.sh --install  → also copy to /Applications and launch
#   ./build.sh --release  → universal build, signed with Developer ID, notarized and stapled:
#                           dist/Flushly-<version>.zip and dist/flushly.rb (the Homebrew cask)
#
# --release needs a notarytool keychain profile, created once with:
#   xcrun notarytool store-credentials flushly-notary --apple-id <your Apple ID> --team-id <team ID>
# (override the profile name with NOTARY_PROFILE=...)
set -euo pipefail
cd "${0:A:h}"

MODE="${1:-}"
APP=build/Flushly.app
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" Resources/Info.plist)

if [[ "$MODE" == "--release" ]]; then
  # Universal binary so it runs on Apple silicon and Intel Macs.
  swift build -c release --arch arm64 --arch x86_64
  BINARY=.build/apple/Products/Release/Flushly
else
  swift build -c release
  BINARY=.build/release/Flushly
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BINARY" "$APP/Contents/MacOS/Flushly"
cp Resources/Info.plist "$APP/Contents/Info.plist"

if [[ "$MODE" == "--release" ]]; then
  # Notarization needs a Developer ID certificate, the hardened runtime and a secure timestamp.
  IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application/ {print $2; exit}')}"
  [[ -n "$IDENTITY" ]] || { echo "No Developer ID Application certificate found." >&2; exit 1; }
  codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
  codesign --verify --strict --verbose=2 "$APP"

  mkdir -p dist
  ZIP="dist/Flushly-$VERSION.zip"
  rm -f "$ZIP"
  ditto -c -k --keepParent "$APP" "$ZIP"

  echo "Submitting to Apple for notarization (usually a few minutes)…"
  xcrun notarytool submit "$ZIP" --keychain-profile "${NOTARY_PROFILE:-flushly-notary}" --wait

  # Attach the notarization ticket to the app so it opens offline too, then re-zip the stapled app.
  xcrun stapler staple "$APP"
  rm -f "$ZIP"
  ditto -c -k --keepParent "$APP" "$ZIP"
  spctl --assess --type execute --verbose "$APP"

  SHA=$(shasum -a 256 "$ZIP" | awk '{print $1}')
  sed -e "s/@VERSION@/$VERSION/" -e "s/@SHA256@/$SHA/" packaging/flushly.rb.template > dist/flushly.rb
  echo
  echo "Release ready:"
  echo "  $ZIP  (attach to a GitHub release tagged v$VERSION)"
  echo "  dist/flushly.rb  (copy to Casks/flushly.rb in BlushAudioLab/homebrew-flushly)"
  echo "  sha256 $SHA"
  exit 0
fi

# Local builds: sign with a stable identity so the Accessibility grant survives rebuilds.
# Override with SIGN_IDENTITY=...; falls back to ad-hoc (permission resets each build).
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Developer ID Application|Apple Development/ {print $2; exit}')}"
if [[ -n "$IDENTITY" ]]; then
  codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$APP"
else
  echo "No signing identity found; using ad-hoc signature."
  codesign --force --sign - "$APP"
fi
echo "Built $APP"

if [[ "$MODE" == "--install" ]]; then
  pkill -x Flushly || true
  rm -rf /Applications/Flushly.app
  cp -R "$APP" /Applications/
  open /Applications/Flushly.app
  echo "Installed to /Applications and launched."
fi
