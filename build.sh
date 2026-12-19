#!/bin/zsh
# Builds Shelf.app into ./build. Usage: ./build.sh [--install]  (--install copies it to /Applications)
set -euo pipefail
cd "$(dirname "$0")"
APP=build/Shelf.app
VERSION=$(cat VERSION)
# Universal binary (Apple Silicon + Intel)
swift build -c release --product Shelf --arch arm64 --arch x86_64
BIN="$(swift build -c release --product Shelf --arch arm64 --arch x86_64 --show-bin-path)/Shelf"
rm -rf "$APP" && mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Shelf"
if [[ ! -f build/AppIcon.icns ]]; then
  swift Scripts/make-icon.swift build/AppIcon.iconset
  iconutil -c icns build/AppIcon.iconset -o build/AppIcon.icns
fi
cp build/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Shelf</string>
  <key>CFBundleDisplayName</key><string>Shelf</string>
  <key>CFBundleIdentifier</key><string>io.github.itaicoffee.shelf</string>
  <key>CFBundleExecutable</key><string>Shelf</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.books</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSDocumentsFolderUsageDescription</key><string>Shelf keeps your library in Documents/books.</string>
  <key>NSRemovableVolumesUsageDescription</key><string>Shelf syncs books with your Kindle when it is plugged in.</string>
  <key>CFBundleDocumentTypes</key><array>
    <dict><key>CFBundleTypeName</key><string>E-book</string><key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key><array><string>org.idpf.epub-container</string><string>com.adobe.pdf</string></array></dict>
    <dict><key>CFBundleTypeName</key><string>Kindle Book</string><key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>CFBundleTypeExtensions</key><array><string>mobi</string><string>azw3</string><string>azw</string><string>kfx</string></array></dict>
  </array>
</dict></plist>
PLIST
codesign --force --deep --sign - "$APP" >/dev/null 2>&1
echo "Built $APP"
if [[ "${1:-}" == "--install" ]]; then
  rm -rf /Applications/Shelf.app && cp -R "$APP" /Applications/ && echo "Installed to /Applications/Shelf.app"
fi
