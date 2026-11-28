# Infinix X652A — GSI fixes (phh AOSP 12 on an Android 9 vendor)

Fixes for running **phhusson's AOSP 12 GSI** (`treble_arm64_bvN`, SDK 32) on an
**Infinix X652A** whose vendor partition is **Android 9 / VNDK 28**, built 2021-08-31.
Infinix never shipped anything past Pie for this device.

Everything here was **measured on the device**. Several popular tweaks were tested and
**rejected because they measurably did nothing or made things worse** — see
[docs/MEASUREMENTS.md](docs/MEASUREMENTS.md). That list is probably more useful than the module.

| | |
|---|---|
| SoC | MediaTek **MT6765** (Helio P35/G35), PowerVR **GE8320** |
| Kernel | **4.9.117**, HMP + WALT, no PSI / uclamp / EAS / schedutil |
| CPU | 8× A53 — **cpu0-3 @ 900–2001 MHz (fast)**, cpu4-7 @ 400–1500 MHz (slow) |
| RAM / storage | 5.6 GiB, 119 GB eMMC, f2fs on `/data`, **FDE** (`ro.crypto.type=block`) |
| GSI | PixelExperience Plus 12.1 `treble_arm64_bvN-12.1-20221118` |

## What this module fixes

### 1. Display cutout is under-declared by the vendor

Infinix declares an **80 × 76 px** corner cutout:

```
config_mainBuiltInDisplayCutout = "M -360,0 L -360,76 L -280,76 L -280,0 Z"
```

Measured against the real hole: **99 px** to the right edge, **77 px** to the bottom. The
declared width is **19 px (9.5 dp) short**, so status bar icons sit flush against the camera
with no gap. This module overlays it to **104 × 77** (measured value plus ~5 px of margin).

Rebuild at a different size with `tools/build-cutout-rro.sh WIDTH HEIGHT`.

Note Infinix contradicts itself: it also declares `status_bar_height_portrait = 40dp` (80 px)
while the cutout is 76 px tall, so on stock there was 4 px of clearance below the hole. The GSI
renders the bar at exactly the cutout height.

### 2. SystemUI crash-loops on roughly every other boot

Validated live. `ro.boottime.vendor.fps_hal` turns out to be a clean predictor — read straight
out of the watchdog log over eight consecutive boots:

| `fps_hal` ready | StatusBar | outcome |
|---|---|---|
| **70.4 s** | 0 | bad — auto-rebooted |
| 41.6 s | ok | good |
| **69.8 s** | 0 | bad — auto-rebooted |
| 40.6 s | ok | good |
| **69.4 s** | 0 | bad — auto-rebooted |
| 40.8 s | ok | good |
| **69.7 s** | 0 | bad — auto-rebooted |
| 40.5 s | ok | good |

Perfectly bimodal: ~69–70 s always fails, ~40–42 s always succeeds, 4/4 each way with no overlap.
The watchdog caught every one, detecting the failure in 20 s and recovering the device in ~85 s,
versus the minutes Android takes to half-recover on its own.

```
java.lang.NullPointerException: Attempt to read from field
  'int android.hardware.fingerprint.FingerprintSensorPropertiesInternal.sensorType'
  on a null object reference
    at android.hardware.fingerprint.FingerprintManager.isPowerbuttonFps(FingerprintManager.java:1045)
    at com.android.systemui.SystemUIFactory.createFromConfig(SystemUIFactory.java:77)
    at ...keyguard.KeyguardSliceProviderGoogle.onCreateSliceProvider
```

An **AOSP 12 bug**: `isPowerbuttonFps()` calls `getFirstFingerprintSensor()`, which returns
`null` while the sensor list is still empty, then dereferences `.sensorType` with no null check.
If SystemUI's keyguard slice provider is constructed before `FingerprintService` has enumerated
the sensor, SystemUI dies in `handleBindApplication` — **no status bar, no wallpaper, unusable**.
Observed three times in one session, 20–66 crashes per bad boot.

**This module does not prevent the race.** It cannot: the bottleneck is sensor *enumeration*,
not HAL startup.

```
fps_hal process start   +69s
SystemUI crashes        +84s .. +122s
fps_hal onEnumerate     +142s
```

What it does is **detect a bad boot and reboot once**, automatically, with a loop guard.
A reboot is used rather than restarting SystemUI because **a framework soft-restart does not
actually recover the device** — tested: the status bar comes back but apps fail to launch, load
partially, or hang.

A real fix needs a framework with the null check (Android 13+) or a SystemUI build without the
Pixel keyguard slice provider.

### 3. Nothing boosts top-app, so the UI ramps too slowly

Android 12 moved to `uclamp`, which this 4.9 kernel does not have, so the GSI writes no schedtune
values at all and `/dev/stune/top-app/schedtune.boost` sits at `0`. On this SoC that leaves the
scheduler ramping far too lazily for interactive work.

**Writing that node directly does not stick.** It is an output, not an input — MTK's PowerHAL
boosts top-app for an app launch and then writes its own baseline (`0`) back on expiry, wiping
whatever you put there, on the *next app launch* rather than on a timer. The module instead
writes MTK perfmgr's independent kicker channel, which sets a floor PowerHAL cannot drop below:

```
/proc/perfmgr/boost_ctrl/eas_ctrl/debug_ta_boost = 100
```

Scroll in Settings, 10 swipes/rep, 3 reps, screen awake:

| `debug_ta_boost` | janky frames | p90 frame | missed vsync |
|---|---|---|---|
| 0 | 92.0% | 73–77 ms | **67** |
| 50 | 85.9% | 57–73 ms | 40 |
| **100** | **42.7%** | **28–36 ms** | **2.3** |

After a reboot with the module applying it: p90 26–28 ms, missed vsync **0, 0, 1**.

The module also widens the **`system-background` cpuset from `2-7` to `0-7`**. Stock excludes
cpu0 and cpu1 — fast cores on this SoC — from the group that contains SurfaceFlinger, while
`top-app` is already `0-7` so nothing is being reserved. This could not be *shown* to help
(interleaved A/B/A/B came out level at p90 27 ms), but the test could only resolve effects above
its ~3 ms noise floor, so that is "undetectable", not "absent". Taken on mechanism: plausible
benefit, no measured cost, and `taskset` confirms SurfaceFlinger's affinity mask goes `fc` → `ff`.

Both settings are **level-enforced** — a 30 s poll rewrites them if anything reverts them, because
`debug_ta_boost` is edge-triggered and can otherwise fail silently (kicker reads 100, actual boost
0, until reboot).

`prefer_idle` is deliberately held at `0` — setting it to `1` made things markedly worse
(p90 27–38 ms → 53–73 ms), because on this topology **cpu0-3 are the fast cores** and cpu4-7 the
slow ones, so "any idle CPU" means "a weak CPU".

Cold app launch shows **no** benefit from any of this and is flat to within noise at every boost
level. The win is entirely in the idle-to-active ramp, which only frame timing can measure — this
is why it was originally, wrongly, recorded as rejected.

## Not in the module, but worth doing

| Change | Effect | How |
|---|---|---|
| **Remove `perfmtk`-style tweak modules** | fixes green video flashing entirely | uninstall in Magisk |
| **`persist.sys.sf.color_saturation=1.0`** | SurfaceFlinger CPU **39% → 12%** of a core; GPU missed frames **~21/s → 4.4/s** | `setprop`, needs reboot |
| **Airplane mode if no SIM** | stops a RIL error storm that NPEs `system_server` on every service-state poll | Settings |

The saturation value must be **exactly `1.0`** — SurfaceFlinger tests for inequality, so even
`1.05` keeps the colour matrix active and forces GPU composition on every layer.

## Install

**The watchdog** ships as a Magisk module: flash `dist/x652a-gsi-fixes.zip` and reboot.
Tested on Magisk v27.2.

**The cutout RRO must NOT go in a Magisk module**, and it cannot go in `/product` either.
It targets `android`, so zygote has to open it, and zygote does not see Magisk's mounts — that
produces a zygote crash loop that looks like a broken boot. `/product` is no good because on this
GSI it is not a partition at all, just a directory inside the system image, and that image is a
block-deduplicated ext4 (`shared_blocks`) the kernel refuses to remount rw.

It goes in **`/vendor/overlay/`** — Infinix's original Android 9 partition, ordinary ext4, no
`shared_blocks`, no dm-verity, 318 MB free. No recovery needed:

```sh
adb push X652ACutoutFix.apk /sdcard/
adb shell su -c 'mount -o rw,remount /vendor && \
  cp /sdcard/X652ACutoutFix.apk /vendor/overlay/ && \
  chown root:root /vendor/overlay/X652ACutoutFix.apk && \
  chmod 644       /vendor/overlay/X652ACutoutFix.apk && \
  chcon u:object_r:vendor_overlay_file:s0 /vendor/overlay/X652ACutoutFix.apk && \
  sync && mount -o ro,remount /vendor'
adb reboot
```

`tools/install-cutout-rro.sh` does all of the above, reboots, and verifies; `--remove` undoes it
and `--verify` just prints the current cutout.

Verify by hand after reboot — the second rect is the cutout:

```sh
adb shell dumpsys display | grep -o 'Bounds=\[[^]]*\]' | head -1
# before:  Bounds=[Rect(0, 0 - 0, 0), Rect(0, 0 -  80, 76), ...]
# after:   Bounds=[Rect(0, 0 - 0, 0), Rect(0, 0 - 104, 77), ...]
```

Full reasoning, including the two other routes that do not work, is in
[docs/MEASUREMENTS.md](docs/MEASUREMENTS.md).

## Caveats

- The cutout numbers are measured for **this** panel. Other units may differ — rebuild if so.
- The cutout RRO is self-signed; it works because static RROs on a read-only partition are
  trusted by path, not signature.
- It beats Infinix's own `framework-res__auto_generated_rro.apk` **from inside the same
  partition**, via `android:priority="100"` in the manifest against their `0`. AOSP sorts static
  overlays by `(android:priority, path)` and applies them in that order, last one wins.
- The `mPriority` shown by `cmd overlay dump` is the resulting *index*, not the manifest value —
  ours lands at **21**, Infinix's at **4**. Do not read those as partition precedence.
- Writing to `/vendor` is persistent and survives Magisk being removed or the module being
  uninstalled. A vendor OTA or vendor reflash wipes it.
