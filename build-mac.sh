#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
output=${1:-dist}
mkdir -p .build "$output"
tmp=$(mktemp -d .build/swift.XXXXXX)
app="$tmp/MyShare.app"
ext="$app/Contents/PlugIns/ShareExtension.appex"
mkdir -p "$app/Contents"/{MacOS,Resources} "$ext/Contents"/{MacOS,Resources}
cp mac/Resources/Info.plist "$app/Contents/"
cp mac/Resources/MyShare.icns "$app/Contents/Resources/"
cp mac/share/Info.plist "$ext/Contents/"
cp mac/Resources/MyShare.icns "$ext/Contents/Resources/"
plutil -lint "$app/Contents/Info.plist"
plutil -lint "$ext/Contents/Info.plist"
plutil -lint mac/share/Entitlements.plist
swiftc -target arm64-apple-macosx15.0 -module-cache-path .build/module-cache \
    -parse-as-library -Osize -whole-module-optimization mac/swift/*.swift -o "$app/Contents/MacOS/MyShare"
swiftc -target arm64-apple-macosx15.0 -module-cache-path .build/module-cache \
    -application-extension -module-name ShareExtension -parse-as-library -Osize \
    -Xlinker -e -Xlinker _NSExtensionMain \
    mac/share/ShareViewController.swift -o "$ext/Contents/MacOS/ShareExtension"
codesign --force --sign - --entitlements mac/share/Entitlements.plist "$ext"
codesign --force --sign - "$app"
codesign --verify --strict --deep "$app"
if [[ -e "$output/MyShare.app" ]]; then mv "$output/MyShare.app" "$tmp/previous.app"; fi
mv "$app" "$output/"
du -sh "$output/MyShare.app"
