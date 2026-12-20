#!/bin/bash
# Builds build/Cardamom.app (release, ad-hoc signed). Pass --install to copy it to /Applications.
set -euo pipefail
cd "$(dirname "$0")/.."

swift build -c release --product Cardamom
APP=build/Cardamom.app
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
# Replace the binary atomically so a running copy of the app isn't disturbed.
cp .build/release/Cardamom "$APP/Contents/MacOS/Cardamom.new"
mv -f "$APP/Contents/MacOS/Cardamom.new" "$APP/Contents/MacOS/Cardamom"
cp Resources/Info.plist "$APP/Contents/Info.plist"

# Icon
# Which design from make-icon.swift to use: tile or tile-warm.
ICON=tile
if [ ! -f build/Cardamom.icns ] || [ Scripts/make-icon.swift -nt build/Cardamom.icns ] || [ Scripts/build-app.sh -nt build/Cardamom.icns ]; then
  ICONSET=build/Cardamom.iconset
  mkdir -p "$ICONSET"
  swift Scripts/make-icon.swift build/icon-1024.png 1024 "$ICON"
  for s in 16 32 128 256 512; do
    sips -z $s $s build/icon-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) build/icon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$ICONSET" -o build/Cardamom.icns
fi
cp build/Cardamom.icns "$APP/Contents/Resources/Cardamom.icns"

codesign --force --sign - "$APP"
echo "Built $APP"

if [ "${1:-}" = "--install" ]; then
  ditto "$APP" /Applications/Cardamom.app
  echo "Installed /Applications/Cardamom.app"
fi
