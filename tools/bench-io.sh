#!/usr/bin/env bash
# I/O scheduler comparison via app-launch latency under sustained write load.
# This is a better proxy than dd microbenchmarks, which mostly measure process
# spawn overhead. REQUIRES THE SCREEN ON.
#   ./bench-io.sh
set -euo pipefail
cat <<'DEV' > /tmp/.bench-io-dev.sh
Q=/sys/block/mmcblk0/queue
APP="com.android.settings/.homepage.SettingsHomepageActivity"
ORIG=$(cat $Q/scheduler | sed -E 's/.*\[([a-z]+)\].*/\1/')
dumpsys power | grep -q mWakefulness=Awake || echo "WARNING: screen not awake, results meaningless"
for S in cfq deadline noop; do
  echo "$S" > $Q/scheduler 2>/dev/null
  [ "$(cat $Q/scheduler | sed -E 's/.*\[([a-z]+)\].*/\1/')" = "$S" ] || continue
  ( i=0; while [ $i -lt 14 ]; do dd if=/dev/zero of=/data/local/tmp/wn$i.bin bs=1M count=40 2>/dev/null; sync; i=$((i+1)); done ) &
  WP=$!; sleep 2; R=""
  for i in 1 2 3 4 5; do
    am force-stop com.android.settings >/dev/null 2>&1; sleep 1
    T=$(am start -W -n "$APP" 2>/dev/null | sed -n 's/^TotalTime: *//p')
    [ -n "$T" ] && [ "$i" -gt 1 ] && R="$R $T"
  done
  kill $WP 2>/dev/null; wait $WP 2>/dev/null; rm -f /data/local/tmp/wn*.bin
  echo "$R" | awk -v s="$S" '{t=0;for(i=1;i<=NF;i++)t+=$i; printf "  %-9s %-26s mean=%.0f ms\n", s, $0, t/NF}'
done
echo "$ORIG" > $Q/scheduler
echo "restored scheduler=$(cat $Q/scheduler | sed -E 's/.*\[([a-z]+)\].*/\1/')"
DEV
adb push /tmp/.bench-io-dev.sh /data/local/tmp/ >/dev/null
adb shell "su -c 'sh /data/local/tmp/.bench-io-dev.sh'"
adb shell "su -c 'rm -f /data/local/tmp/.bench-io-dev.sh'"
rm -f /tmp/.bench-io-dev.sh
