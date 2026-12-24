#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

output="${1:-dist}"
if ! sdk=$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null); then
    echo "错误：未找到 iPhoneOS SDK。" >&2
    echo "请安装完整版 Xcode 并执行 sudo xcode-select -s /Applications/Xcode.app/Contents/Developer，" >&2
    echo "或直接推送代码通过 GitHub Actions (.github/workflows/build-ios.yml) 自动构建 MyShare.ipa。" >&2
    exit 1
fi

mkdir -p .build "$output"
tmp=$(mktemp -d .build/ios.XXXXXX)
trap 'rm -rf "$tmp"' EXIT

payload="$tmp/Payload"
app="$payload/MyShare.app"
ext="$app/PlugIns/ShareExtension.appex"
mkdir -p "$app" "$ext"

cp ios/Resources/Info.plist "$app/Info.plist"
cp ios/ShareExtension/Info.plist "$ext/Info.plist"

plutil -lint "$app/Info.plist"
plutil -lint "$ext/Info.plist"
plutil -lint ios/Resources/Entitlements.plist
plutil -lint ios/ShareExtension/Entitlements.plist

# Generate iOS AppIcon PNGs from mac/Resources/MyShare.icns
base_png="$tmp/icon-1024.png"
sips -s format png mac/Resources/MyShare.icns --out "$base_png" >/dev/null
sips -z 120 120 "$base_png" --out "$app/AppIcon60x60@2x.png" >/dev/null
sips -z 180 180 "$base_png" --out "$app/AppIcon60x60@3x.png" >/dev/null
sips -z 152 152 "$base_png" --out "$app/AppIcon76x76@2x.png" >/dev/null
sips -z 167 167 "$base_png" --out "$app/AppIcon83.5x83.5@2x.png" >/dev/null
sips -z 1024 1024 "$base_png" --out "$app/AppIcon1024x1024.png" >/dev/null

# Compile main iOS app (arm64, iOS 15.0+, Swift 5 mode)
xcrun --sdk iphoneos swiftc \
    -sdk "$sdk" \
    -target arm64-apple-ios15.0 \
    -swift-version 5 \
    -module-cache-path .build/ios-module-cache \
    -parse-as-library -Osize -whole-module-optimization \
    ios/Core/*.swift ios/App/*.swift \
    -o "$app/MyShare"

# Compile iOS Share Extension
xcrun --sdk iphoneos swiftc \
    -sdk "$sdk" \
    -target arm64-apple-ios15.0 \
    -swift-version 5 \
    -module-cache-path .build/ios-module-cache \
    -application-extension -module-name ShareExtension \
    -parse-as-library -Osize \
    -Xlinker -e -Xlinker _NSExtensionMain \
    ios/ShareExtension/ShareViewController.swift \
    -o "$ext/ShareExtension"

# Ad-hoc sign with TrollStore entitlements (inner extension first, then main app)
codesign --force --sign - --entitlements ios/ShareExtension/Entitlements.plist "$ext"
codesign --force --sign - --entitlements ios/Resources/Entitlements.plist "$app"
codesign --verify --strict --deep "$app"

ipa_path="$PWD/$output/MyShare.ipa"
rm -f "$ipa_path"
(cd "$tmp" && zip -qry "$ipa_path" Payload)
ls -lh "$ipa_path"
