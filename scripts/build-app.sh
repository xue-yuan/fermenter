#!/usr/bin/env bash
# Builds build/Fermenter.app and build/Fermenter-<version>.zip.
# Notifications and "Launch at login" only work from the bundle.
#
#   scripts/build-app.sh             # release build, ad-hoc signed (fine for your own Mac)
#   scripts/build-app.sh --install   # also copy to ~/Applications
#
# To share with other Macs without Gatekeeper warnings you need an Apple Developer ID:
#
#   xcrun notarytool store-credentials fermenter-notary \
#       --apple-id you@example.com --team-id TEAMID --password <app-specific-password>
#   CODESIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
#   NOTARY_PROFILE=fermenter-notary scripts/build-app.sh
set -euo pipefail

cd "$(dirname "$0")/.."

IDENTITY="${CODESIGN_IDENTITY:--}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"
if [[ -n "$NOTARY_PROFILE" && "$IDENTITY" == "-" ]]; then
    echo "error: notarization needs a Developer ID; set CODESIGN_IDENTITY" >&2
    exit 1
fi

swift build -c release
BIN_DIR="$(swift build -c release --show-bin-path)"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Support/Info.plist)"

APP="build/Fermenter.app"
ZIP="build/Fermenter-$VERSION.zip"
rm -rf "$APP" "$ZIP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Fermenter" "$APP/Contents/MacOS/Fermenter"
cp Support/Info.plist "$APP/Contents/Info.plist"

if [[ "$IDENTITY" == "-" ]]; then
    codesign --force --options runtime --timestamp=none --sign - "$APP"
else
    # Notarization requires a secure timestamp.
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP"
fi
codesign --verify --strict "$APP"
echo "Built $APP ($VERSION)"

if [[ -n "$NOTARY_PROFILE" ]]; then
    ditto -c -k --keepParent "$APP" "$ZIP"
    xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$APP"
    rm -f "$ZIP"
    echo "Notarized and stapled"
fi

ditto -c -k --keepParent "$APP" "$ZIP"
echo "Packaged $ZIP"

if [[ "${1:-}" == "--install" ]]; then
    mkdir -p "$HOME/Applications"
    rm -rf "$HOME/Applications/Fermenter.app"
    cp -R "$APP" "$HOME/Applications/"
    echo "Installed to $HOME/Applications/Fermenter.app"
fi
