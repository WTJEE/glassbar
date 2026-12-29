#!/bin/sh
# Builds "AI Limits.app" next to this script. Needs macOS 26 or newer (Liquid Glass).
set -e
cd "$(dirname "$0")"
APP="AI Limits.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -swift-version 5 -target arm64-apple-macosx26.0 Sources/*.swift -o "$APP/Contents/MacOS/AILimity"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.ailimity</string>
  <key>CFBundleName</key><string>AI Limits</string>
  <key>CFBundleExecutable</key><string>AILimity</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
# The version comes from $VERSION, else the newest git tag (v1.2 -> 1.2), else 1.0.
V=${VERSION:-$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//')}
plutil -replace CFBundleShortVersionString -string "${V:-1.0}" "$APP/Contents/Info.plist"
# A steady signature keeps the permissions you gave across rebuilds; without the certificate it is ad hoc.
SIGN="menubits local signing"
security find-certificate -c "$SIGN" >/dev/null 2>&1 || SIGN=-
codesign --force --sign "$SIGN" "$APP"
echo "OK: $PWD/$APP"
