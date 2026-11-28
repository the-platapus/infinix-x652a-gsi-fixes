#!/system/bin/sh
# ---------------------------------------------------------------------------
# Fingerprint boot race - recovery watchdog.
#
# AOSP 12 bug: FingerprintManager.isPowerbuttonFps() (FingerprintManager.java:1045)
# calls getFirstFingerprintSensor(), which returns null while
# getSensorPropertiesInternal() is still empty, then dereferences .sensorType
# with no null check. SystemUI's KeyguardSliceProviderGoogle hits this during
# handleBindApplication, so SystemUI dies before creating any window:
# no status bar, no wallpaper, device unusable.
#
# Why not fix it at init: an earlier attempt forced the HAL up early with
#   setprop ctl.start vendor.fps_hal   (at post-fs-data)
# That BACKFIRED - fps_hal moved from 40.3s to 69.0s. And the timeline shows
# process start was never the bottleneck anyway:
#   fps_hal process start  +69s
#   SystemUI crashes       +84s .. +122s
#   fps_hal onEnumerate    +142s
# SystemUI loses to sensor *enumeration*, which no init tweak can move.
#
# Why we reboot instead of restarting SystemUI: tested on-device, a framework
# soft-restart (Android's own crash-loop recovery, or killing SystemUI here)
# brings the status bar back but leaves the system degraded - apps fail to
# launch, load partially, or hang. Only a clean reboot actually recovers it.
#
# Loop guard: we auto-reboot at most once. If the marker shows the previous
# boot already auto-rebooted, we log and stop, so a persistently broken device
# never ends up in a reboot loop.
# ---------------------------------------------------------------------------
MODDIR=${0%/*}
LOG="$MODDIR/boot-watchdog.log"
MARK=/data/local/tmp/.x652a_autoreboot
log(){ echo "$(date 2>/dev/null) $*" >> "$LOG"; }

(
  until [ "$(getprop sys.boot_completed)" = "1" ]; do sleep 2; done
  log "boot_completed  fps_hal=$(getprop init.svc.vendor.fps_hal) boottime=$(getprop ro.boottime.vendor.fps_hal)"

  PREV=0; [ -f "$MARK" ] && PREV=1
  rm -f "$MARK"

  miss=0; i=0
  while [ $i -lt 24 ]; do           # 5s x 24 = 2 minutes of observation
    sleep 5; i=$((i+1))
    if dumpsys window windows 2>/dev/null | grep -q 'u0 StatusBar'; then
      miss=0
    else
      miss=$((miss+1))
      log "no StatusBar (miss $miss/4)  fps_hal=$(getprop init.svc.vendor.fps_hal)"
      if [ $miss -ge 4 ]; then       # ~20s with no status bar = genuinely broken
        if [ "$PREV" = "1" ]; then
          log "BAD BOOT, but previous boot already auto-rebooted - not rebooting again."
          break
        fi
        log "BAD BOOT confirmed - auto-rebooting once."
        touch "$MARK"; sync
        sleep 2
        reboot
        break
      fi
    fi
  done
  log "watchdog done. StatusBar present=$(dumpsys window windows 2>/dev/null | grep -c 'u0 StatusBar')"
) &
