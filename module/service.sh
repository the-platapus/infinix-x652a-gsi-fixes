#!/system/bin/sh
MODDIR=${0%/*}
LOG="$MODDIR/boot-watchdog.log"
MARK=/data/local/tmp/.x652a_autoreboot
log(){ echo "$(date 2>/dev/null) $*" >> "$LOG"; }

# ===========================================================================
# 1. Permanent top-app schedtune boost
# ===========================================================================
# Writing /dev/stune/top-app/schedtune.boost directly DOES NOT STICK. That node
# is an output, not an input: MTK's PowerHAL boosts top-app to 100 for an app
# launch and then writes its own baseline (0) back on expiry, wiping whatever
# you put there. Measured:
#
#   echo 50 > /dev/stune/top-app/schedtune.boost
#   ~257ms  50 -> 100     (PowerHAL launch boost)
#   ~461ms  100 -> 0      (PowerHAL restores ITS baseline, not yours)
#
# The real arbiter is MTK perfmgr at /proc/perfmgr/boost_ctrl/eas_ctrl/, which
# has separate "kicker" inputs. PowerHAL requests through perfserv_ta_boost;
# debug_ta_boost is an independent channel that sets a floor. Transient boosts
# then layer on top and fall back to the floor instead of to zero. Verified to
# survive app launch, screen off/on and long idle.
#
# Value: 100. Measured on scroll (Settings, 10 swipes/rep, 3 reps, screen awake):
#
#   boost    janky     p90 frame   missed vsync   mean cpu0
#      0     92.0%     73-77ms          67         1013 MHz
#     25     91.7%        69ms          35         1209 MHz
#     50     85.9%     57-73ms          40         1677 MHz
#    100     42.7%     28-36ms         2.3         1770 MHz
#
# Missed vsyncs 67 -> 2.3. Reproduced across two independent runs.
# Cold app launch shows NO benefit from this (it is I/O and classloading bound,
# already CPU-saturated) - the win is entirely in the idle-to-active ramp, so
# only frame-timing measures it.
#
# prefer_idle stays 0. Setting it to 1 made things markedly worse here
# (p90 27-38ms -> 53-73ms) because on this HMP topology cpu0-3 are the FAST
# cores and cpu4-7 the slow ones, so "any idle CPU" means "a weak CPU".
# ---------------------------------------------------------------------------
TA_BOOST=100
EAS=/proc/perfmgr/boost_ctrl/eas_ctrl
TA_NODE=/dev/stune/top-app/schedtune.boost

(
  until [ "$(getprop sys.boot_completed)" = "1" ]; do sleep 2; done
  sleep 5

  if [ ! -e "$EAS/debug_ta_boost" ]; then
    log "perfmgr eas_ctrl absent - top-app boost NOT applied"
  else
    echo "$TA_BOOST" > "$EAS/debug_ta_boost" 2>/dev/null
    echo 0 > /dev/stune/top-app/schedtune.prefer_idle 2>/dev/null
    log "top-app boost applied: debug_ta_boost=$(cat $EAS/debug_ta_boost 2>/dev/null) stune=$(cat $TA_NODE 2>/dev/null) prefer_idle=$(cat /dev/stune/top-app/schedtune.prefer_idle 2>/dev/null)"

    # -----------------------------------------------------------------------
    # debug_ta_boost is EDGE-TRIGGERED, not level-enforced.
    #
    # Writing it applies the value once. If something else later zeroes the
    # stune group directly, perfmgr does NOT re-assert - you are left with
    # debug_ta_boost reading 100 while the actual boost is 0, i.e. it fails
    # silently and stays failed until reboot. Observed live:
    #
    #   debug_ta_boost = 100
    #   /dev/stune/top-app/schedtune.boost = 0
    #
    # The trigger is rare (it survived app launches, screen off/on, idle, and
    # cpuset edits in targeted testing) but it did happen during a long run,
    # most likely a PowerHAL hint path that writes the stune node directly
    # rather than going through perfmgr. Re-writing the SAME value restores it
    # - no edge required - so a cheap poll is enough to make it level-enforced.
    # -----------------------------------------------------------------------
    fixes=0
    while true; do
      sleep 30
      cur=$(cat "$TA_NODE" 2>/dev/null)
      if [ -n "$cur" ] && [ "$cur" != "$TA_BOOST" ]; then
        echo "$TA_BOOST" > "$EAS/debug_ta_boost" 2>/dev/null
        fixes=$((fixes+1))
        # cap the logging so this cannot grow without bound
        [ $fixes -le 10 ] && log "boost had dropped to '$cur' - re-asserted (fix #$fixes)"
      fi
    done
  fi
) &

# ===========================================================================
# 2. Fingerprint boot race - recovery watchdog
# ===========================================================================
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
