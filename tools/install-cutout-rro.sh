#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Install (or remove) the cutout RRO into /vendor/overlay over adb.
#
#   ./install-cutout-rro.sh            install ../overlay/X652ACutoutFix.apk
#   ./install-cutout-rro.sh --remove   take it back out
#   ./install-cutout-rro.sh --verify   just print the current cutout
#
# It must go on a real read-only partition, NOT in a Magisk module: the overlay
# targets `android`, so zygote has to open it, and zygote does not see Magisk's
# mounts. /product is not an option either — it is a directory inside the system
# image, which is `shared_blocks` ext4 and cannot be remounted rw.
#
# /vendor is a plain ext4 with no shared_blocks and no dm-verity mapping, so a
# live remount works and nothing needs a custom recovery.
# ---------------------------------------------------------------------------
set -euo pipefail

APK="${APK:-$(cd "$(dirname "$0")/.." && pwd)/overlay/X652ACutoutFix.apk}"
NAME=X652ACutoutFix.apk
DST=/vendor/overlay/$NAME
MODE="${1:-install}"

dev_run() { adb shell 'su -c "base64 -d /data/local/tmp/_x.b64 > /data/local/tmp/_x.sh; sh /data/local/tmp/_x.sh"'; }
dev_push() { base64 -w0 > /tmp/_x.b64; adb push -q /tmp/_x.b64 /data/local/tmp/_x.b64 >/dev/null; }

need_device() {
  adb wait-for-device
  [ "$(adb shell su -c id 2>/dev/null | grep -c 'uid=0')" -ge 1 ] || {
    echo "error: no root via su. Magisk must grant shell root." >&2; exit 1; }
}

show_cutout() {
  adb shell dumpsys display 2>/dev/null | grep -o 'cutoutSpec={[^}]*}' | head -1
  adb shell dumpsys display 2>/dev/null | grep -o 'Bounds=\[[^]]*\]' | head -1
}

case "$MODE" in
  --verify|verify)
    need_device; echo "current cutout:"; show_cutout; exit 0 ;;

  --remove|remove)
    need_device
    cat <<EOS | dev_push
mount -o rw,remount /vendor || { echo "remount rw failed"; exit 1; }
rm -f $DST && echo "removed $DST" || echo "nothing to remove"
sync
mount -o ro,remount /vendor && echo "/vendor back to ro"
EOS
    dev_run
    echo "reboot for it to take effect: adb reboot"
    exit 0 ;;

  install|"") ;;
  *) echo "usage: $0 [--remove|--verify]" >&2; exit 2 ;;
esac

[ -f "$APK" ] || { echo "error: $APK not found" >&2; exit 1; }
need_device

echo "before:"; show_cutout

adb push -q "$APK" /sdcard/$NAME >/dev/null
cat <<EOS | dev_push
SRC=/sdcard/$NAME
md5SRC=\$(md5sum "\$SRC" | cut -d' ' -f1)

mount -o rw,remount /vendor || { echo "FAILED: cannot remount /vendor rw"; exit 1; }
cp "\$SRC" "$DST" || { echo "FAILED: copy"; mount -o ro,remount /vendor; exit 1; }
chown root:root "$DST"
chmod 644 "$DST"
chcon u:object_r:vendor_overlay_file:s0 "$DST"
sync
mount -o ro,remount /vendor || echo "WARN: /vendor left rw"

md5DST=\$(md5sum "$DST" | cut -d' ' -f1)
[ "\$md5SRC" = "\$md5DST" ] && echo "md5 ok" || { echo "MD5 MISMATCH"; exit 1; }
ls -lZ "$DST"
rm -f "\$SRC"
EOS
dev_run

echo
echo "installed. rebooting..."
adb reboot
adb wait-for-device
for _ in $(seq 1 60); do
  [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ] && break
  adb shell sleep 5 >/dev/null 2>&1 || adb wait-for-device
done
adb shell sleep 20

echo
echo "after:"; show_cutout
echo
echo "overlay registration (ours should outrank android.auto_generated_rro__):"
adb shell su -c 'cmd overlay dump' 2>/dev/null \
  | grep -B6 -E 'X652ACutoutFix|framework-res__auto_generated_rro' \
  | grep -E 'mPackageName|mPriority' || true
echo
echo -n "zygote failures (must be 0): "
adb shell su -c "logcat -d -b all 2>/dev/null | grep -c 'JNI FatalError'" 2>/dev/null
