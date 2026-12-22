#!/bin/bash
# Validates the structure, metadata, and code signature of a bundled Widmut app.
set -euo pipefail

cd "$(dirname "$0")/.."
APP="${1:-build/Widmut.app}"
VERSION="$(cat VERSION)"

[[ -d "$APP" ]] || { echo "Missing app bundle: $APP" >&2; exit 1; }
[[ -x "$APP/Contents/MacOS/Widmut" ]] || { echo "Missing executable in $APP" >&2; exit 1; }
[[ -d "$APP/Contents/Frameworks/Sparkle.framework" ]] || { echo "Sparkle.framework is not bundled" >&2; exit 1; }
[[ -x "$APP/Contents/Resources/engine/mole" ]] || { echo "Bundled Mole engine is not executable" >&2; exit 1; }
[[ -s "$APP/Contents/Resources/LICENSE" ]] || { echo "Widmut license is missing" >&2; exit 1; }
[[ -s "$APP/Contents/Resources/Sparkle-LICENSE.txt" ]] || { echo "Sparkle license is missing" >&2; exit 1; }
[[ -s "$APP/Contents/Resources/THIRD_PARTY_NOTICES.md" ]] || { echo "Third-party notices are missing" >&2; exit 1; }

IDENTIFIER="$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$APP/Contents/Info.plist")"
APP_VERSION="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$APP/Contents/Info.plist")"
MIN_OS="$(/usr/libexec/PlistBuddy -c 'Print LSMinimumSystemVersion' "$APP/Contents/Info.plist")"
[[ "$IDENTIFIER" == "io.widmut.mac" ]] || { echo "Unexpected bundle identifier: $IDENTIFIER" >&2; exit 1; }
[[ "$APP_VERSION" == "$VERSION" ]] || { echo "Bundle version $APP_VERSION does not match VERSION $VERSION" >&2; exit 1; }
[[ "$MIN_OS" == "14.0" ]] || { echo "Unexpected minimum macOS version: $MIN_OS" >&2; exit 1; }
ARCHS="$(lipo -archs "$APP/Contents/MacOS/Widmut")"
[[ " $ARCHS " == *' arm64 '* && " $ARCHS " == *' x86_64 '* ]] || {
    echo "Expected a universal arm64/x86_64 executable; got: $ARCHS" >&2
    exit 1
}
codesign --verify --deep --strict "$APP"
echo "Release bundle checks passed: Widmut $VERSION"
