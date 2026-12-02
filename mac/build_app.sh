#!/usr/bin/env bash
# Bouwt "Praktijk Beller en Deurbel.app" (universeel: Apple Silicon + Intel).
# Werkt met enkel de Command Line Tools; Xcode is niet nodig.
#
#   ./build_app.sh            -> versie 0.0.0-dev
#   ./build_app.sh 2.0.0      -> versie 2.0.0
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${1:-0.0.0-dev}"
APP="dist/Praktijk Beller en Deurbel.app"

for arch in arm64 x86_64; do
  echo "==> Bouwen voor ${arch}…"
  swift build -c release --triple "${arch}-apple-macosx13.0"
done

echo "==> App-bundel samenstellen…"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create -output "$APP/Contents/MacOS/PraktijkDeurbel" \
  .build/arm64-apple-macosx/release/PraktijkDeurbel \
  .build/x86_64-apple-macosx/release/PraktijkDeurbel
sed "s/__VERSION__/${VERSION}/g" Info.plist > "$APP/Contents/Info.plist"

# App-icoon: .icns uit Icon/icon_1024.png (opnieuw tekenen: swift Icon/make_icon.swift Icon/icon_1024.png)
ICONSET="$(mktemp -d)/AppIcon.iconset"
mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s Icon/icon_1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  sips -z $((s*2)) $((s*2)) Icon/icon_1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$(dirname "$ICONSET")"

# Ad-hoc ondertekenen (geen Apple Developer-account nodig). Nodig op Apple
# Silicon; Gatekeeper vraagt de eerste keer wel "rechtsklik → Open".
# Eerst extended attributes wissen: in een iCloud Drive-map zet macOS die op
# elk bestand, en codesign weigert dan ("detritus not allowed").
xattr -cr "$APP"
codesign --force --sign - --identifier nl.praktijk.beller-deurbel "$APP"

echo
lipo -archs "$APP/Contents/MacOS/PraktijkDeurbel" | sed 's/^/Architecturen: /'
echo "Klaar: mac/$APP  (versie ${VERSION})"
