#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p .build
tmp=$(mktemp -d .build/interop.XXXXXX)
swiftc -target arm64-apple-macosx15.0 -module-cache-path .build/module-cache \
  mac/swift/{Identity,Wire,Discovery,Progress,Host}.swift tests/TestHost.swift -o "$tmp/server"
# Keep the production port available to the installed Mac app.
sed 's/PORT = 45839/PORT = 45849/' shared/cn/myshare/core/Wire.java > "$tmp/Wire.java"
javac --release 17 -encoding UTF-8 -d "$tmp" "$tmp/Wire.java" tests/compat/*.java tests/Integration.java \
  android/app/src/main/java/cn/myshare/app/TransferState.java tests/ProgressTest.java
java -cp "$tmp" cn.myshare.app.ProgressTest
java -Dtest.server="$tmp/server" -cp "$tmp" cn.myshare.mac.Integration
