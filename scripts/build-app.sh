#!/bin/bash
# Builds "build/LOTRO Launcher.app". With --install, also copies it to ~/Applications.
set -euo pipefail
cd "$(dirname "$0")/.."

app="build/LOTRO Launcher.app"
swift build -c release --product LotroLauncher
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$(swift build -c release --show-bin-path)/LotroLauncher" "$app/Contents/MacOS/LOTRO Launcher"

# The ring is SSG's artwork, so it comes from the installed game and isn't kept in this project.
ring="${LOTRO_ICON:-$HOME/Library/Application Support/CrossOver/Bottles/LOTRO/drive_c/Program Files (x86)/StandingStoneGames/The Lord of the Rings Online/icon.ico}"
icon=AppIcon
if [ ! -f "$ring" ] && [ ! -f build/AppIcon.icns ]; then
  if [ -n "${LOTRO_ICON:-}" ]; then echo "There's no icon at $ring" >&2; exit 1; fi
  echo "The game's icon wasn't found, so the app gets a plain one. To use the game's, set LOTRO_ICON to its icon.ico."
  # A name of its own, so it's never taken for the real one later.
  icon=PlainIcon ring=--plain
fi
if [ ! -f "build/$icon.icns" ] || [ scripts/draw-icon.swift -nt "build/$icon.icns" ]; then
  swift scripts/draw-icon.swift "$ring" "build/$icon.iconset"
  iconutil -c icns "build/$icon.iconset" -o "build/$icon.icns"
fi
cp "build/$icon.icns" "$app/Contents/Resources/AppIcon.icns"
cp -R Resources/*.lproj "$app/Contents/Resources/"

cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.evilsockmonster.lotro-launcher</string>
  <!-- What the code says. The other languages are the folders in Resources. -->
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleName</key><string>LOTRO Launcher</string>
  <key>CFBundleExecutable</key><string>LOTRO Launcher</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>NSHumanReadableCopyright</key><string>Copyright © 2026 Adam Bodnar. Free software under the GNU GPL, version 3 or later. Not connected with Standing Stone Games.</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.role-playing-games</string>
  <key>LSMultipleInstancesProhibited</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <!-- macOS holds this app answerable for what the game asks for. Without a reason here, the request aborts and the game hangs. -->
  <key>NSMicrophoneUsageDescription</key><string>LOTRO uses the microphone for voice chat. The game works without it.</string>
  <key>NSCameraUsageDescription</key><string>A Windows program is asking to use the camera. LOTRO works without it.</string>
  <key>NSDocumentsFolderUsageDescription</key><string>LOTRO keeps its settings, plugins and screenshots in your Documents folder.</string>
  <!-- SSG's server for the game's own files has no valid certificate. Each file from there is checked before it's used. -->
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSExceptionDomains</key>
    <dict>
      <key>installer.lotro.com</key>
      <dict><key>NSExceptionAllowsInsecureHTTPLoads</key><true/></dict>
      <!-- The certificate of SSG's test server has expired. This key is the only one that lets the app decide about it itself, which TestServerCertificate.swift does.
           The app never asks this server without encryption, although the key's name says that it could. -->
      <key>gls-bullroarer.lotro.com</key>
      <dict><key>NSExceptionAllowsInsecureHTTPLoads</key><true/></dict>
    </dict>
  </dict>
</dict>
</plist>
PLIST

# Says which source a diagnostic report came from.
source="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
[ -z "$(git status --porcelain 2>/dev/null)" ] || source="$source, changed"
plutil -insert SourceVersion -string "$source" "$app/Contents/Info.plist"

# With a certificate, macOS sees each build as the same app and remembers its permissions. See make-signing-certificate.sh.
identity="LOTRO Launcher Local Signing"
security find-certificate -c "$identity" >/dev/null 2>&1 || identity="-"
codesign --force --sign "$identity" "$app"
codesign --verify --strict "$app"
echo "Built $app"

if [ "${1:-}" = "--install" ]; then
  mkdir -p ~/Applications
  if pgrep -xq "LOTRO Launcher"; then echo "Quit LOTRO Launcher first." >&2; exit 1; fi
  rm -rf ~/"Applications/LOTRO Launcher.app"
  ditto "$app" ~/"Applications/LOTRO Launcher.app"
  echo "Installed in ~/Applications"
fi
