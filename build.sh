#!/bin/sh
# Baut EdgeDrawer.app, signiert mit Developer ID (sonst ad hoc).
# ./build.sh          → bauen + signieren
# ./build.sh release  → zusätzlich notarisieren, stapeln, dist/EdgeDrawer.zip als Release-Entwurf v$VERSION hochladen (fester Name: Webseite lädt per releases/latest/download/EdgeDrawer.zip)
# Einmalig für release: xcrun notarytool store-credentials notarytool-profile --apple-id <id> --team-id <team>
#   (mit App-spezifischem Passwort)
set -e
cd "$(dirname "$0")"
VERSION=1.2.0
# iCloud-Desktop (File Provider) setzt FinderInfo auf .app → codesign verweigert; daher außerhalb bauen, dann zurückkopieren.
OUT=EdgeDrawer.app
B="${TMPDIR:-/tmp}/edgedrawer-build"
APP="$B/EdgeDrawer.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
# Universal (arm64 + x86_64), ab macOS 14. Unter 26 ungetestet.
for A in arm64 x86_64; do swiftc -O -target $A-apple-macos14.0 main.swift -o "$B/EdgeDrawer-$A"; done
lipo -create "$B/EdgeDrawer-arm64" "$B/EdgeDrawer-x86_64" -output "$APP/Contents/MacOS/EdgeDrawer"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>de.heydt.edgedrawer</string>
  <key>CFBundleName</key><string>EdgeDrawer</string>
  <key>CFBundleExecutable</key><string>EdgeDrawer</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppleEventsUsageDescription</key><string>Neue Finder-Fenster im aktuellen Ordner öffnen.</string>
</dict></plist>
EOF
# Hardened Runtime blockt sonst das Finder-AppleScript.
cat > "$B/entitlements.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>com.apple.security.automation.apple-events</key><true/>
</dict></plist>
EOF
xattr -cr "$APP"
ID=$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application:.*\)"/\1/p' | head -1)
if [ -n "$ID" ]; then
  codesign --force --options runtime --timestamp --entitlements "$B/entitlements.plist" --sign "$ID" "$APP"
else
  ID=-
  echo "Keine Developer ID gefunden → ad hoc signiert: Accessibility-Freigabe geht bei jedem Rebuild verloren, 'release' nicht möglich." >&2
  codesign --force --options runtime --entitlements "$B/entitlements.plist" --sign - "$APP"
fi
if [ "$1" = release ]; then
  [ "$ID" != - ] || { echo "release braucht eine Developer ID." >&2; exit 1; }
  ditto -c -k --keepParent "$APP" "$B/EdgeDrawer.zip"
  xcrun notarytool submit "$B/EdgeDrawer.zip" --keychain-profile notarytool-profile --wait
  xcrun stapler staple "$APP"
  mkdir -p dist
  rm -f dist/EdgeDrawer.zip
  ditto -c -k --keepParent "$APP" dist/EdgeDrawer.zip
  # ponytail: als Entwurf, Release-Notes schreibst du von Hand; erst „Publish“ macht ihn zu latest
  gh release create "v$VERSION" dist/EdgeDrawer.zip --draft --title "EdgeDrawer $VERSION" --notes ""
  echo "release: dist/EdgeDrawer.zip ($VERSION) als Entwurf hochgeladen, Notes schreiben und veröffentlichen"
fi
rm -rf "$OUT" && ditto "$APP" "$OUT"
echo "gebaut: $OUT"
