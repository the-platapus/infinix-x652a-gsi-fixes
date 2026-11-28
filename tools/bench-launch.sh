#!/usr/bin/env bash
# App-launch benchmark. REQUIRES THE SCREEN ON - with the screen off, am start -W
# returns a constant ~3030ms timeout instead of a launch time.
#   ./bench-launch.sh [reps]
set -euo pipefail
REPS="${1:-5}"
APP="com.android.settings/.homepage.SettingsHomepageActivity"
adb shell "su -c 'dumpsys power | grep -q mWakefulness=Awake || echo \"WARNING: screen is NOT awake - results will be meaningless\"'"
R=""
for i in $(seq 1 $((REPS+1))); do
  adb shell "su -c 'am force-stop com.android.settings'" >/dev/null 2>&1
  sleep 2
  T=$(adb shell "su -c 'am start -W -n $APP'" 2>/dev/null | sed -n 's/^TotalTime: *//p' | tr -d '\r')
  [ -n "$T" ] && [ "$i" -gt 1 ] && R="$R $T"
done
adb shell "su -c 'am force-stop com.android.settings'" >/dev/null 2>&1
echo "$R" | awk '{s=0;for(i=1;i<=NF;i++)s+=$i; printf "launches:%s  mean=%.0f ms (n=%d)\n", $0, s/NF, NF}'
