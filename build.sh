#!/bin/bash
# Builds "build/Set Recorder.app".
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release --product SetRecorder
# Assembled aside and swapped in, so a copy that is running (and recording) isn't overwritten.
mkdir -p build
staging=$(mktemp -d build/.staging.XXXXXX)
trap 'rm -rf "$staging"' EXIT
app="$staging/Set Recorder.app"
mkdir -p "$app/Contents/MacOS"
cp .build/release/SetRecorder "$app/Contents/MacOS/SetRecorder"
mkdir -p "$app/Contents/Resources"
cp icon/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cat > "$app/Contents/Info.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.set-recorder</string>
<key>CFBundleName</key><string>Set Recorder</string>
<key>CFBundleExecutable</key><string>SetRecorder</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>NSLocalNetworkUsageDescription</key><string>Set Recorder reads the names of the tracks on your CDJs to write a tracklist.</string>
<key>NSMicrophoneUsageDescription</key><string>Set Recorder records the master mix from your DJ mixer. It never uses your Mac's microphone.</string>
</dict></plist>
P
cat > "$staging/entitlements.plist" <<'P'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>com.apple.security.device.audio-input</key><true/>
</dict></plist>
P
# The hardened runtime stops other code being injected to borrow the app's audio permission.
codesign --force --sign - --options runtime --entitlements "$staging/entitlements.plist" "$app"
codesign --verify --strict "$app"
rm -rf "build/Set Recorder.app"
mv "$app" "build/Set Recorder.app"
echo "Built build/Set Recorder.app"
