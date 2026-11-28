#!/bin/bash
# Builds the release binary and assembles build/EngineSound.app around it. Needs only the Command Line Tools.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

swift build -c release
BIN="$(swift build -c release --show-bin-path)/EngineSound"
[ -x "$BIN" ] || { echo "make_app: no binary at $BIN" >&2; exit 1; }
ls Engines/*.json >/dev/null 2>&1 || { echo "make_app: no Engine definitions in Engines/" >&2; exit 1; }

APP="$ROOT/build/EngineSound.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/Engines"
cp "$BIN" "$APP/Contents/MacOS/EngineSound"
cp Engines/*.json "$APP/Contents/Resources/Engines/"

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>EngineSound</string>
    <key>CFBundleIdentifier</key>
    <string>local.enginesound.app</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>EngineSound</string>
    <key>CFBundleDisplayName</key>
    <string>Engine Sound</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.music</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
PLIST

# The linker has already signed the binary ad hoc; codesign says so on every run, which is not worth reading.
codesign --force --sign - "$APP" 2>&1 | grep -v "replacing existing signature" || true
codesign --verify --strict "$APP"
echo "$APP"
