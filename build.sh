#!/usr/bin/env bash
# build.sh — compile app/VoiceBar.swift into ./VoiceBar.app (no Xcode needed).
set -euo pipefail
cd "$(dirname "$0")"
APP=VoiceBar.app
mkdir -p "$APP/Contents/MacOS"
swiftc -O -parse-as-library -swift-version 5 -target arm64-apple-macos14 app/VoiceBar.swift -o "$APP/Contents/MacOS/VoiceBar"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleExecutable</key><string>VoiceBar</string>
  <key>CFBundleIdentifier</key><string>com.local.claude-voice-bar</string>
  <key>CFBundleName</key><string>VoiceBar</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "built $PWD/$APP"
