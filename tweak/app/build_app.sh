#!/bin/bash
# Build the Encore Lite control app bundle. Output: build/app/EncoreLite.app
set -euo pipefail
cd "$(dirname "$0")/../.."
HERE=tweak/app
OUT=build/app
APP="$OUT/EncoreLite.app"
SDK=$(xcrun --show-sdk-path)
rm -rf "$APP"; mkdir -p "$APP"

clang -target arm64-apple-ios16.0-macabi -isysroot "$SDK" -mcpu=apple-a9 -fobjc-arc -O2 -Wall \
  -iframework "$SDK/System/iOSSupport/System/Library/Frameworks" -isystem "$SDK/System/iOSSupport/usr/include" \
  -framework UIKit -framework Foundation -framework CoreGraphics -framework UserNotifications -framework WebKit -lz \
  "$HERE/EncoreLite.m" "$HERE/DecryptDay.m" "$HERE/Install.m" -o "$APP/EncoreLite"
python3 -I -c "import sys; from pathlib import Path; sys.path.insert(0,'scripts'); from apple_platform import target_platform; target_platform(Path('$APP/EncoreLite'), device=True)"

cp "$HERE/Info.plist" "$APP/Info.plist"
for table in "$HERE"/*.lproj/Localizable.strings; do
  lang=$(basename "$(dirname "$table")")
  mkdir -p "$APP/$lang"
  plutil -convert binary1 -o "$APP/$lang/Localizable.strings" "$table"
done
for f in AppIcon60x60@2x AppIcon60x60@3x mark@2x mark@3x; do cp "$HERE/icons/$f.png" "$APP/$f.png"; done

ldid -Cadhoc -S"$HERE/entitlements.plist" "$APP/EncoreLite" 2>/dev/null \
  || ldid -S"$HERE/entitlements.plist" "$APP/EncoreLite"
echo "built $APP"
ls -la "$APP"
