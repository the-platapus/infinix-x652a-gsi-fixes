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

Validated live: the watchdog fired on four separate bad boots during testing, each time detecting
the failure in 20 s and recovering the device within ~85 s, versus the minutes Android takes to
half-recover on its own. Bad boots correlate with `fps_hal` starting late — 70.7 s on a failed
boot versus 40–42 s on good ones.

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

**The cutout RRO must NOT go in a Magisk module.** It targets `android`, so zygote has to be able
to open it, and zygote does not see Magisk's mounts — doing so produces a zygote crash loop that
looks like a broken boot. See *Gotcha* in [docs/MEASUREMENTS.md](docs/MEASUREMENTS.md). Install
`overlay/X652ACutoutFix.apk` into the real partition instead, via TWRP or a writable `/system`:

```sh
cp X652ACutoutFix.apk /product/overlay/ && chmod 644 /product/overlay/X652ACutoutFix.apk
```

## Caveats

- The cutout numbers are measured for **this** panel. Other units may differ — rebuild if so.
- The cutout RRO is self-signed; it works because static RROs on a read-only partition are
  trusted by path, not signature.
- `/product` overlays outrank `/vendor` ones (priority 10 vs 4), which is why this wins over
  Infinix's own `framework-res__auto_generated_rro.apk`.
