#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ -n "${ANDROID_HOME:-}" ]]; then
  sdk="$ANDROID_HOME/platforms/android-35/android.jar"
  tools="$ANDROID_HOME/build-tools/35.0.0"
else
  sdk=.tools/android-35/android.jar
  tools=.tools/android-15
fi
app=android/app/src/main
mkdir -p .build dist
tmp=$(mktemp -d .build/android.XXXXXX)
mkdir -p "$tmp"/{classes,generated,dex}
"$tools/aapt2" compile --dir "$app/res" -o "$tmp/res.zip"
"$tools/aapt2" link -o "$tmp/temp.apk" -I "$sdk" --manifest "$app/AndroidManifest.xml" --java "$tmp/generated" "$tmp/res.zip"
javac -encoding UTF-8 --release 8 -cp "$sdk" -d "$tmp/classes" $(find shared "$app/java" "$tmp/generated" -name '*.java')
jar cf "$tmp/app.jar" -C "$tmp/classes" .
"$tools/d8" --lib "$sdk" --min-api 29 --output "$tmp/dex" "$tmp/app.jar"
zip -q -j "$tmp/temp.apk" "$tmp/dex/classes.dex"
"$tools/zipalign" -f 4 "$tmp/temp.apk" "$tmp/aligned.apk"
key=.build/local.jks
if [[ ! -f "$key" ]]; then
  umask 077
  keytool -genkeypair -alias myshare -keyalg RSA -keysize 3072 -validity 10000 -dname "CN=MyShare Local" -keystore "$key" -storepass android -keypass android
fi
"$tools/apksigner" sign --v4-signing-enabled false --ks "$key" --ks-pass pass:android --out dist/MyShare.apk "$tmp/aligned.apk"
"$tools/apksigner" verify --verbose dist/MyShare.apk
chmod 644 dist/MyShare.apk
