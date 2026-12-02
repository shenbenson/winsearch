#!/bin/bash
# Builds WinSearch.app: compile, bundle, sign.
# Signs with the "WinSearch Local" self-signed identity when available (stable
# Accessibility permission across rebuilds), otherwise falls back to ad-hoc.
set -euo pipefail
cd "$(dirname "$0")"

CLT=/Library/Developer/CommandLineTools/usr/bin
SDK=$(ls -d /Library/Developer/CommandLineTools/SDKs/MacOSX*.sdk 2>/dev/null | sort -V | tail -n 1)
APP=WinSearch.app
VERSION="1.0.0"
BUNDLE_ID="com.bensonshen.winsearch"

if [ ! -x "$CLT/swiftc" ]; then
    echo "error: Apple CLT swiftc not found at $CLT/swiftc" >&2
    exit 1
fi
if [ -z "$SDK" ]; then
    echo "error: no macOS SDK under /Library/Developer/CommandLineTools/SDKs" >&2
    exit 1
fi
echo "Using SDK: $SDK"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

"$CLT/swiftc" -O -sdk "$SDK" \
    Sources/main.swift \
    Sources/WindowIndex.swift \
    Sources/Overlay.swift \
    Sources/HotKey.swift \
    -o "$APP/Contents/MacOS/WinSearch"

if [ -f Resources/AppIcon.icns ]; then
    cp Resources/AppIcon.icns "$APP/Contents/Resources/"
fi

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleDisplayName</key><string>WinSearch</string>
    <key>CFBundleExecutable</key><string>WinSearch</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleName</key><string>WinSearch</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key><string>27.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST

SIGN_ID=$(security find-identity -v -p codesigning 2>/dev/null | grep -m1 '"WinSearch Local"' | awk '{print $2}' || true)
if [ -n "${SIGN_ID:-}" ]; then
    codesign --force --options runtime --timestamp=none --sign "$SIGN_ID" "$APP"
    echo "Signed with identity: WinSearch Local"
else
    codesign --force --sign - "$APP"
    echo "Signed ad-hoc (no 'WinSearch Local' identity found — permissions will not survive rebuilds)"
fi

codesign --verify --strict "$APP"
echo "Built $APP ($VERSION)"
