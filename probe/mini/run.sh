#!/bin/bash
set -uo pipefail
sw_vers -productVersion
sudo xcode-select -s /Applications/Xcode_26.3.app 2>/dev/null || true
xcodebuild -version
app=/tmp/Mini.app; mkdir -p $app/Contents/MacOS
cat > $app/Contents/Info.plist <<'P'
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>probe.mini</string><key>CFBundleExecutable</key><string>Mini</string><key>CFBundlePackageType</key><string>APPL</string><key>NSPrincipalClass</key><string>NSApplication</string><key>LSMinimumSystemVersion</key><string>15.0</string></dict></plist>
P
swiftc -parse-as-library -swift-version 5 -target arm64-apple-macos15.0 -o $app/Contents/MacOS/Mini probe/mini/Mini.swift || exit 1
codesign -s - -f $app
for v in ${VARIANTS:-A B C D E F G H I J K}; do
  defaults delete probe.mini 2>/dev/null; rm -rf ~/Library/Saved\ Application\ State/probe.mini.savedState
  for pass in first again; do
    echo "=== $v $pass"; V=$v $app/Contents/MacOS/Mini 2>/tmp/err & p=$!; (sleep 12; kill -9 $p 2>/dev/null) & wait $p; tail -2 /tmp/err
  done
done
true
