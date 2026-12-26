#!/bin/bash
# Builds Widmut.app with the bundled Mole engine, icon, and third-party notices.
# Usage: scripts/bundle.sh [output dir]   (default: build/)
# Set WIDMUT_SIGNING_IDENTITY to a Developer ID Application identity for distribution.
set -euo pipefail

cd "$(dirname "$0")/.."
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
OUT="${1:-build}"
mkdir -p "$OUT"
touch "$OUT/.metadata_never_index"
APP="$OUT/Widmut.app"
VERSION="$(cat VERSION 2>/dev/null || echo 0.1.0)"
ENGINE_VERSION="$(cat Vendor/engine/VERSION)"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "Invalid VERSION: $VERSION" >&2; exit 1; }

swift build -c release --arch arm64 --arch x86_64
BIN="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/Widmut"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Widmut"
mkdir -p "$APP/Contents/Frameworks"
ditto "$(dirname "$BIN")/Sparkle.framework" "$APP/Contents/Frameworks/Sparkle.framework"
cp -R Vendor/engine "$APP/Contents/Resources/engine"
ln -s engine "$APP/Contents/Resources/mole" 2>/dev/null || cp -R Vendor/engine "$APP/Contents/Resources/mole"
cp LICENSE "$APP/Contents/Resources/LICENSE"
cp THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/THIRD_PARTY_NOTICES.md"
SPARKLE_LICENSE="$(find .build/artifacts -path '*/Sparkle/LICENSE' -type f -print -quit 2>/dev/null || true)"
[[ -n "$SPARKLE_LICENSE" ]] || { echo "Sparkle license not found; run swift build first" >&2; exit 1; }
cp "$SPARKLE_LICENSE" "$APP/Contents/Resources/Sparkle-LICENSE.txt"

# Icon: build the .icns with every size macOS asks for using the original logo
ICONSET="$(mktemp -d)/Widmut.iconset"
mkdir -p "$ICONSET"
ORIG_ICON="docs/icon.png"
cp "$ORIG_ICON" "$ICONSET/icon_512x512.png"
for s in 16 32 128 256; do
    sips -z $s $s "$ORIG_ICON" --out "$ICONSET/icon_${s}x${s}.png" > /dev/null
    sips -z $((s * 2)) $((s * 2)) "$ORIG_ICON" --out "$ICONSET/icon_${s}x${s}@2x.png" > /dev/null
done
sips -z 1024 1024 "$ORIG_ICON" --out "$ICONSET/icon_512x512@2x.png" > /dev/null
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/Widmut.icns"
rm -rf "$ICONSET"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Widmut</string>
    <key>CFBundleDisplayName</key><string>Widmut</string>
    <key>CFBundleIdentifier</key><string>io.widmut.mac</string>
    <key>CFBundleExecutable</key><string>Widmut</string>
    <key>CFBundleIconFile</key><string>Widmut</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>EngineVersion</key><string>$ENGINE_VERSION</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSLocalNetworkUsageDescription</key><string>Widmut connects to Ollama and LM Studio running on this Mac to show, unload, and manage local AI models.</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSHumanReadableCopyright</key><string>© DigiMartrix. GPL-3.0. Widmut Mac Cleaner — digimartrix.com</string>
    <key>SUFeedURL</key><string>https://github.com/VedasarathiV/widmut/releases/latest/download/appcast.xml</string>
    <key>SUPublicEDKey</key><string>7YjiTNJ9rYFi1eOlt572bWua9S2SsT6SLd4Lo//gZgs=</string>
    <key>SUEnableAutomaticChecks</key><true/>
    <key>SUAutomaticallyUpdate</key><true/>
</dict>
</plist>
PLIST

SIGNING_IDENTITY="${WIDMUT_SIGNING_IDENTITY:--}"
if [[ "$SIGNING_IDENTITY" == "-" ]]; then
    codesign --force --deep --sign - "$APP"
else
    codesign --force --deep --options runtime --timestamp --sign "$SIGNING_IDENTITY" "$APP"
fi
codesign --verify --deep --strict "$APP"
echo "Built $APP ($(du -sh "$APP" | cut -f1))"
