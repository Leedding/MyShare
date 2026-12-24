#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

output="dist"
install=0
for arg in "$@"; do
    case "$arg" in
        --install|-i) install=1 ;;
        -h|--help)
            echo "Usage: ./build-mac.sh [output_dir] [--install|-i]"
            exit 0
            ;;
        *) output="$arg" ;;
    esac
done

mkdir -p .build "$output"
tmp=$(mktemp -d .build/swift.XXXXXX)
trap 'rm -rf "$tmp"' EXIT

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

sdk=$(xcrun --sdk macosx --show-sdk-path)
xcrun --sdk macosx swiftc -sdk "$sdk" -target arm64-apple-macosx15.0 -module-cache-path .build/module-cache \
    -parse-as-library -Osize -whole-module-optimization mac/swift/*.swift -o "$app/Contents/MacOS/MyShare"
xcrun --sdk macosx swiftc -sdk "$sdk" -target arm64-apple-macosx15.0 -module-cache-path .build/module-cache \
    -application-extension -module-name ShareExtension -parse-as-library -Osize \
    -Xlinker -e -Xlinker _NSExtensionMain \
    mac/share/ShareViewController.swift -o "$ext/Contents/MacOS/ShareExtension"

codesign --force --sign - --entitlements mac/share/Entitlements.plist "$ext"
codesign --force --sign - "$app"
codesign --verify --strict --deep "$app"

if [[ -e "$output/MyShare.app" ]]; then mv "$output/MyShare.app" "$tmp/previous.app"; fi
mv "$app" "$output/"
du -sh "$output/MyShare.app"

if [[ "$install" -eq 1 ]]; then
    target="/Applications/MyShare.app"
    echo "Installing to $target ..."
    if pgrep -x MyShare >/dev/null 2>&1; then
        osascript -e 'tell application "MyShare" to quit' >/dev/null 2>&1 || true
        for _ in {1..15}; do
            pgrep -x MyShare >/dev/null 2>&1 || break
            sleep 0.2
        done
        if pgrep -x MyShare >/dev/null 2>&1; then
            pkill -x MyShare || true
            sleep 0.3
        fi
    fi
    rm -rf "$target"
    ditto "$output/MyShare.app" "$target"
    lsreg="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
    if [[ -x "$lsreg" ]]; then
        "$lsreg" -f "$target" >/dev/null 2>&1 || true
    fi
    if command -v pluginkit >/dev/null 2>&1; then
        pluginkit -a "$target/Contents/PlugIns/ShareExtension.appex" >/dev/null 2>&1 || true
        pluginkit -e use -i cn.myshare.mac.ShareExtension >/dev/null 2>&1 || true
    fi
    open "$target"
    echo "Installed and relaunched: $target"
fi
