#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build
tmp=$(mktemp -d .build/ui.XXXXXX)
swiftc -target arm64-apple-macosx15.0 -module-cache-path .build/module-cache \
  mac/swift/{Identity,Wire,Discovery,Progress,Host,Window,Preview}.swift tests/PreviewTest.swift -o "$tmp/test"
"$tmp/test" "$PWD/$tmp"
echo "$tmp/window.png"
