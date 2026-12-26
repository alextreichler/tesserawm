#!/bin/sh
# Package build/tessera and build/tessera-settings (from `make build`) as TesseraWM.app. macOS grants Accessibility permission per app bundle, so a real
# bundle with a stable identifier is much nicer than running the bare binary.
set -eu
cd "$(dirname "$0")/.."
DEST="${1:-$HOME/Applications}"
APP="$DEST/TesseraWM.app"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp build/tessera build/tessera-settings "$APP/Contents/MacOS/"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>dev.tessera.wm</string>
  <key>CFBundleName</key><string>TesseraWM</string>
  <key>CFBundleDisplayName</key><string>TesseraWM</string>
  <key>CFBundleExecutable</key><string>tessera</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>0.3.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>13.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

# Ad-hoc signatures change on every build, which makes macOS forget the Accessibility
# grant. Set TESSERA_SIGN_IDENTITY to a stable (even self-signed) code-signing identity
# to keep the permission across rebuilds.
# Without one, use the first valid local signing identity in the keychain, else ad-hoc.
IDENTITY="${TESSERA_SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
  IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/[0-9]\)/{print $2; exit}')
fi
IDENTITY="${IDENTITY:--}"
[ "$IDENTITY" = "-" ] && echo "signing ad-hoc: macOS will ask for Accessibility again after each rebuild" \
                     || echo "signing with: $IDENTITY"
codesign --force --sign "$IDENTITY" --identifier dev.tessera.wm.settings "$APP/Contents/MacOS/tessera-settings"
codesign --force --sign "$IDENTITY" --identifier dev.tessera.wm "$APP"
echo "built $APP"
