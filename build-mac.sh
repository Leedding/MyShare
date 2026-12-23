#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
output=${1:-dist}
mkdir -p .build "$output"
tmp=$(mktemp -d .build/swift.XXXXXX)
app="$tmp/MyShare.app"
mkdir -p "$app/Contents"/{MacOS,Resources}
cp mac/Resources/Info.plist "$app/Contents/"
cp mac/Resources/MyShare.icns "$app/Contents/Resources/"
plutil -lint "$app/Contents/Info.plist"
swiftc -target arm64-apple-macosx15.0 -module-cache-path .build/module-cache \
    -parse-as-library -Osize -whole-module-optimization mac/swift/*.swift -o "$app/Contents/MacOS/MyShare"
codesign --force --sign - "$app"
codesign --verify --strict --deep "$app"
if [[ -e "$output/MyShare.app" ]]; then mv "$output/MyShare.app" "$tmp/previous.app"; fi
mv "$app" "$output/"
du -sh "$output/MyShare.app"
