#!/bin/bash
# mini.sh <sdk version to claim, or native>
set -uo pipefail
sdk="$1"; sw_vers -productVersion; xcodebuild -version | head -1
rm -rf /tmp/shots; app=/tmp/Mini-$sdk.app; mkdir -p $app/Contents/MacOS $app/Contents/Resources
cat > $app/Contents/Info.plist <<'P'
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>CFBundleIdentifier</key><string>probe.mini</string><key>CFBundleExecutable</key><string>Mini</string><key>CFBundlePackageType</key><string>APPL</string><key>NSPrincipalClass</key><string>NSApplication</string><key>NSAccentColorName</key><string>AccentColor</string><key>LSMinimumSystemVersion</key><string>15.0</string></dict></plist>
P
xcrun actool probe/Assets.xcassets --compile $app/Contents/Resources --platform macosx --minimum-deployment-target 15.0 --accent-color AccentColor --output-partial-info-plist /tmp/p.plist > /dev/null
swiftc -parse-as-library -swift-version 5 -target arm64-apple-macos15.0 -o $app/Contents/MacOS/Mini probe/Mini.swift 2>&1 | grep -E "swift:[0-9]+:[0-9]+: error" ; [ -x $app/Contents/MacOS/Mini ] || exit 1
[ "$sdk" = native ] || { xcrun vtool -set-build-version macos 15.0 "$sdk" -replace -output /tmp/m $app/Contents/MacOS/Mini && mv /tmp/m $app/Contents/MacOS/Mini && chmod +x $app/Contents/MacOS/Mini; }
xcrun vtool -show-build $app/Contents/MacOS/Mini | grep sdk
codesign -s - -f $app 2>/dev/null
$app/Contents/MacOS/Mini > /tmp/log-$sdk 2>/tmp/err & p=$!
( sleep 150; kill -9 $p 2>/dev/null ) & wait $p
cat /tmp/log-$sdk; tail -3 /tmp/err
for n in $(sed -n 's/^PICTURE //p' /tmp/log-$sdk); do sips -Z 1000 /tmp/shots/$n-s.png --setProperty format jpeg --out /tmp/shots/$n.jpg > /dev/null 2>&1; echo "JPG $sdk $n $(base64 -i /tmp/shots/$n.jpg | tr -d '\n')"; done
true
