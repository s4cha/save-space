#!/bin/bash
# Builds "Save Space.app" into ./build using only the Swift compiler (no Xcode project).
set -euo pipefail
cd "$(dirname "$0")"

NAME="Save Space"
APP="build/$NAME.app"
ARCH="$(uname -m)"

rm -rf "$APP" build/AppIcon.iconset
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "Compiling…"
swiftc -O -swift-version 5 -parse-as-library \
  -target "$ARCH-apple-macos14.0" \
  -o "$APP/Contents/MacOS/SaveSpace" app/SaveSpace.swift

echo "Making icon…"
swiftc -O -target "$ARCH-apple-macos14.0" -o build/make-icon app/make-icon.swift
build/make-icon build/AppIcon.iconset
iconutil -c icns build/AppIcon.iconset -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf build/AppIcon.iconset build/make-icon

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Save Space</string>
  <key>CFBundleDisplayName</key><string>Save Space</string>
  <key>CFBundleIdentifier</key><string>com.s4cha.save-space</string>
  <key>CFBundleExecutable</key><string>SaveSpace</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP"
echo "Built: $PWD/$APP"
echo "Open it with:  open \"$PWD/$APP\"   (or drag it into /Applications)"
