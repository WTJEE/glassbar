#!/bin/sh
# Builds "Toolbox.app" next to this script. Needs macOS 26 or newer (Liquid Glass).
set -e
cd "$(dirname "$0")"
APP="Toolbox.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
OBJ=$(mktemp -d)
trap 'rm -rf "$OBJ"' EXIT
clang -c -O2 -fobjc-arc -target arm64-apple-macosx26.0 Sources/MenuBarShim.m -o "$OBJ/shim.o"
swiftc -O -swift-version 5 -target arm64-apple-macosx26.0 -import-objc-header Sources/MenuBarShim.h Sources/*.swift "$OBJ/shim.o" -o "$APP/Contents/MacOS/Toolbox"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>local.toolbox</string>
  <key>CFBundleName</key><string>Toolbox</string>
  <key>CFBundleExecutable</key><string>Toolbox</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.0</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSUIElement</key><true/>
  <key>NSMicrophoneUsageDescription</key><string>Toolbox listens only while you dictate. The text is recognized on this Mac.</string>
  <key>NSSpeechRecognitionUsageDescription</key><string>Toolbox turns your dictation into text on this Mac.</string>
  <key>NSAppleEventsUsageDescription</key><string>Toolbox controls Spotify when you ask it to.</string>
  <key>NSAudioCaptureUsageDescription</key><string>Toolbox changes the volume of single apps by playing their sound itself. Nothing is recorded.</string>
</dict></plist>
PLIST
# The version comes from $VERSION, else the newest git tag (v1.2 -> 1.2), else 1.0.
V=${VERSION:-$(git describe --tags --abbrev=0 2>/dev/null | sed 's/^v//')}
plutil -replace CFBundleShortVersionString -string "${V:-1.0}" "$APP/Contents/Info.plist"
# A steady signature keeps the permissions you gave across rebuilds; without the certificate it is ad hoc.
SIGN="menubits local signing"
security find-certificate -c "$SIGN" >/dev/null 2>&1 || SIGN=-
codesign --force --sign "$SIGN" "$APP"
# An ad hoc build gets a new signature every time, and macOS keeps refusing it on the old build's permission
# while Settings shows the switch as on. Forget the dead entries so it asks again.
if [ "$SIGN" = - ]; then
    for service in ScreenCapture Accessibility Microphone AudioCapture; do
        tccutil reset $service local.toolbox >/dev/null 2>&1 || true
    done
fi
echo "OK: $PWD/$APP"
