#!/usr/bin/env bash
# Build a signed RRO that corrects the display cutout on Infinix X652A / phh GSI 12.
#
# The vendor declares   80 x 76 px  ("M -360,0 L -360,76 L -280,76 L -280,0 Z")
# Measured on-device:   99 x 77 px  (right edge = status bar icon left edge,
#                                    bottom edge = 50% luminance crossing)
# Default here:        104 x 77 px  (5 px margin so icons do not sit flush)
#
#   ./build-cutout-rro.sh [WIDTH] [HEIGHT]      e.g. ./build-cutout-rro.sh 99 77
#
# Output: X652ACutoutFix.apk and cutout-fix-magisk.zip (flash in Magisk, reboot).
set -euo pipefail
W="${1:-104}"; H="${2:-77}"
# Point SDK at your Android SDK, or export ANDROID_SDK_ROOT / ANDROID_HOME.
SDK="${ANDROID_SDK_ROOT:-${ANDROID_HOME:-$HOME/Android/Sdk}}"
BT="${BUILD_TOOLS:-$SDK/build-tools/36.0.0}"
JAR="${PLATFORM_JAR:-$SDK/platforms/android-34/android.jar}"
for p in "$BT/aapt2" "$BT/zipalign" "$BT/apksigner" "$JAR"; do
  [ -e "$p" ] || { echo "missing: $p"; echo "set ANDROID_SDK_ROOT, or BUILD_TOOLS / PLATFORM_JAR"; exit 1; }
done
PKG=com.x652a.cutoutfix
OUT=X652ACutoutFix.apk
# cutout path coords are relative to top-centre of a 720px-wide panel
LEFT=-360; RIGHT=$((LEFT + W))
SPEC="M $LEFT,0 L $LEFT,$H L $RIGHT,$H L $RIGHT,0 Z"

echo "building cutout overlay: ${W} x ${H} px"
echo "  path: $SPEC"

B=$(mktemp -d); trap 'rm -rf "$B"' EXIT
mkdir -p "$B/res/values"
cat > "$B/res/values/config.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<resources>
    <string name="config_mainBuiltInDisplayCutout" translatable="false">$SPEC</string>
    <bool name="config_fillMainBuiltInDisplayCutout">false</bool>
</resources>
XML
# Mirror the vendor RRO's manifest shape: static overlay on "android", no targetName.
# priority 100 so it sorts above the GSI's product RRO (effective priority 10).
# NOTE: <application android:hasCode="false"/> is REQUIRED. Infinix's own RRO
# omits it, but that APK was built against compileSdk 28; Android 12's
# PackageManager rejects a manifest with no <application> or <instrumentation>:
#   "Failed to parse ...: <manifest> does not contain an <application> or <instrumentation>"
# Omitting it produced a silently-unscanned overlay AND a zygote crash loop.
cat > "$B/AndroidManifest.xml" <<XML
<?xml version="1.0" encoding="utf-8"?>
<manifest xmlns:android="http://schemas.android.com/apk/res/android"
    package="$PKG" android:versionCode="1" android:versionName="1.0">
    <uses-sdk android:minSdkVersion="28" android:targetSdkVersion="32" />
    <application android:hasCode="false" android:label="X652A Cutout Fix" />
    <overlay android:targetPackage="android"
             android:isStatic="true"
             android:priority="100" />
</manifest>
XML

"$BT/aapt2" compile --dir "$B/res" -o "$B/res.zip"
"$BT/aapt2" link -o "$B/unsigned.apk" -I "$JAR" \
    --manifest "$B/AndroidManifest.xml" "$B/res.zip" \
    --min-sdk-version 28 --target-sdk-version 32

KS="$PWD/cutout-rro.keystore"
if [ ! -f "$KS" ]; then
  echo "generating signing key..."
  keytool -genkeypair -keystore "$KS" -storepass android -keypass android \
    -alias cutout -keyalg RSA -keysize 2048 -validity 10000 \
    -dname "CN=X652A Cutout Fix, O=local, C=US" >/dev/null 2>&1
fi
"$BT/zipalign" -f 4 "$B/unsigned.apk" "$B/aligned.apk"
"$BT/apksigner" sign --ks "$KS" --ks-pass pass:android --key-pass pass:android \
    --ks-key-alias cutout --out "$OUT" "$B/aligned.apk"
echo "signed -> $OUT"

# Magisk module: /system/product/overlay gets product precedence, which outranks
# /vendor/overlay (10 vs 4), so this beats Infinix's own framework-res RRO.
M="$B/mod"; mkdir -p "$M/system/product/overlay"
cp "$OUT" "$M/system/product/overlay/$OUT"
cat > "$M/module.prop" <<PROP
id=x652acutoutfix
name=X652A Display Cutout Fix
version=v1.0 (${W}x${H})
versionCode=1
author=measured on-device
description=Corrects config_mainBuiltInDisplayCutout from the vendor's 80x76 to ${W}x${H} px, so status bar content clears the camera hole.
PROP
( cd "$M" && zip -qr "$OLDPWD/cutout-fix-magisk.zip" . )
echo "packaged -> cutout-fix-magisk.zip"
echo
echo "verify the built value:"
"$BT/aapt2" dump resources "$OUT" | grep -A2 config_mainBuiltInDisplayCutout
