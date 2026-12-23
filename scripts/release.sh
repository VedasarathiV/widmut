#!/bin/bash
# Builds and notarizes release artifacts. Does not publish them to GitHub.
# Required: WIDMUT_SIGNING_IDENTITY (Developer ID Application) and
# WIDMUT_NOTARY_PROFILE (a notarytool keychain profile).
set -euo pipefail

cd "$(dirname "$0")/.."
OUT="${1:-build}"
IDENTITY="${WIDMUT_SIGNING_IDENTITY:-}"
NOTARY_PROFILE="${WIDMUT_NOTARY_PROFILE:-}"

[[ -n "$IDENTITY" && "$IDENTITY" != "-" ]] || {
    echo "Set WIDMUT_SIGNING_IDENTITY to a Developer ID Application certificate identity." >&2
    exit 2
}
[[ -n "$NOTARY_PROFILE" ]] || {
    echo "Set WIDMUT_NOTARY_PROFILE to a notarytool Keychain profile." >&2
    exit 2
}

export WIDMUT_SIGNING_IDENTITY="$IDENTITY"
VERSION="$(cat VERSION)"
APP="$OUT/Widmut.app"
ZIP="$OUT/Widmut.zip"
DMG="$OUT/Widmut.dmg"

swift test
./scripts/bundle.sh "$OUT"
./scripts/release-check.sh "$APP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"

rm -f "$ZIP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
./scripts/dmg.sh "$OUT"
xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
spctl --assess --type execute --verbose=2 "$APP"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"
./scripts/appcast.sh "$OUT"
shasum -a 256 "$DMG" "$ZIP" "$OUT/appcast.xml" > "$OUT/SHA256SUMS.txt"

echo "Ready to publish Widmut $VERSION from $OUT: Widmut.zip, Widmut.dmg, appcast.xml, SHA256SUMS.txt"
