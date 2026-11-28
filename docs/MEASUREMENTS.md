# Measurements

Method notes first, because they invalidated several of my own earlier results.

> **The screen must be on.** With the screen off the device dozes, and `am start -W` returns a
> constant ~3030 ms timeout rather than a launch time, while I/O benchmarks swing wildly as the
> CPU scales down and the device suspends between samples. An entire first round of results here
> was garbage for this reason. Check `dumpsys power | grep mWakefulness`.

> **`/proc/<pid>/stat` ticks are USER_HZ = 100**, not the kernel HZ. 93 ticks over 10 s is
> **9.3%** of one core, not 93%. I got this wrong once and overstated a finding by 10×.

## Rejected: I/O scheduler

App launch latency while a sustained background writer runs — the case that actually affects
perceived smoothness. Lower is better.

| scheduler | pass 1 | pass 2 |
|---|---|---|
| cfq (default) | 976 ms | 974 ms |
| deadline | 972 ms | 978 ms |
| noop | **1532 ms** | 995 ms |

`cfq` and `deadline` are indistinguishable. `noop` is inconsistent — individual samples hit
1856 ms, because with no fairness a sustained writer starves foreground reads.

**Verdict: keep the kernel default (`cfq`). Do not set `noop`.** Tweak modules that blanket-set
`noop` or `deadline` are, at best, doing nothing here.

An earlier `dd`-based microbenchmark suggested `noop` was the *best* option. That run was taken
with the screen off and is not trustworthy. It also measured `dd` process-spawn overhead more
than I/O.

## Rejected: read_ahead_kb

Sequential read, cold cache, on `noop`:

| read_ahead_kb | throughput |
|---|---|
| 128 (default) | 177.8 MB/s |
| 256 | 177.8 MB/s |
| 512 | 174.5 MB/s |

**Verdict: leave at 128.**

## CORRECTED: top-app schedtune boost — this one works, and it is the single biggest win

This was originally recorded here as *rejected*. That was wrong, on three counts at once, and
the correction is worth more than the original entry.

### The original (wrong) test

Settings **cold launch**, A/B/A/B interleaved, 5 measured reps each:

| | run 1 | run 2 | avg |
|---|---|---|---|
| `boost=0 prefer_idle=0` | 953 ms | 943 ms | **948 ms** |
| `boost=10 prefer_idle=1` | 959 ms | 968 ms | **964 ms** |

Three compounding errors:

1. **Wrong metric.** Cold app launch is I/O- and classloading-bound and already saturates the
   CPU, so there is no idle headroom for a boost to recover. Re-measured across a full sweep, it
   is flat to within noise at every boost level — 0/10/25/50/100 all land on 928–947 ms for
   Settings. Cold launch simply cannot see this knob.
2. **Wrong value.** `boost=10` is far too small to matter. The effect does not become visible
   until 50 and is dramatic at 100.
3. **Wrong knob, and it would not have stuck anyway.** See below.

### Why writing `/dev/stune/top-app/schedtune.boost` never sticks

That node is an **output, not an input**. MTK's PowerHAL
(`vendor.mediatek.hardware.power@2.0-service`, running as `power-hal-2-0`) boosts top-app for an
app launch and then writes *its own* baseline back on expiry, wiping whatever you put there:

```
echo 50 > /dev/stune/top-app/schedtune.boost
  ~257ms :  50 -> 100     PowerHAL launch boost
  ~461ms : 100 -> 0       PowerHAL restores ITS baseline, not yours
final after 15s: 0
```

Idle, it survives indefinitely — 12 s of polling with and without touch input showed no change,
which is why a casual test can look like it worked. The reset is **event-driven, not timed**: it
fires on the next app launch.

### The knob that does stick

MTK perfmgr arbitrates at `/proc/perfmgr/boost_ctrl/eas_ctrl/`, with separate kicker inputs:

```
perfserv_ta_boost   what PowerHAL requests
debug_ta_boost      an independent channel - sets a floor
current_ta_boost    the resulting transient value
```

Writing `debug_ta_boost` sets a floor that PowerHAL cannot drop below; its transient boosts layer
on top and fall back to the floor instead of to zero. Verified to survive app launch, a second
launch, screen off, screen on and 30 s idle:

```
echo 50 > /proc/perfmgr/boost_ctrl/eas_ctrl/debug_ta_boost
  perfserv_ta=0 debug_ta=50 current_ta=0 | stune=50
  app launch -> current_ta spikes to 1100 | stune=50   <- holds
  screen off/on, 30s idle                 | stune=50
```

### Measured effect

Scroll in Settings, 10 swipes per rep, 3 reps, **screen forced awake**:

| `debug_ta_boost` | janky frames | p90 frame | p95 | missed vsync | mean cpu0 |
|---|---|---|---|---|---|
| 0 | 92.0% | 73–77 ms | 77 ms | **67** | 1013 MHz |
| 25 | 91.7% | 69 ms | 69–73 ms | 35 | 1209 MHz |
| 50 | 85.9% | 57–73 ms | 61–73 ms | 40 | 1677 MHz |
| **100** | **42.7%** | **28–36 ms** | **38 ms** | **2.3** | 1770 MHz |

Missed vsyncs **67 → 2.3**, p90 frame time **~75 ms → ~31 ms**, and frames actually delivered per
scroll rose from ~114 to ~145. Reproduced across two independent runs. After a reboot with the
module applying it, three more reps gave p90 26–28 ms and missed vsync **0, 0, 1**.

`thermal_zone0` stayed at 28 °C throughout, so there is no thermal penalty in this workload —
though sustained load will differ, since top-app tasks now run at high frequency whenever active.
Only the top-app cgroup is affected; background is untouched.

### `debug_ta_boost` is edge-triggered — it can fail silently

Writing it applies the value once. If something else later zeroes the stune group directly,
perfmgr does **not** re-assert, leaving this state:

```
/proc/perfmgr/boost_ctrl/eas_ctrl/debug_ta_boost = 100
/dev/stune/top-app/schedtune.boost               = 0
```

The kicker still reads 100 while the boost is actually off, and it stays off until reboot. It
survived every targeted test — app launches, screen off/on, 15 s idle, even editing
`/dev/cpuset/system-background/cpus` — but it did happen during a long benchmark run, so the
trigger is real and rare. Most likely a PowerHAL hint path that writes the stune node directly
instead of going through perfmgr.

Re-writing the **same** value restores it (no edge needed), so the module polls every 30 s and
rewrites when the stune node disagrees. Verified by forcing the failure by hand:

```
before:          debug_ta=100 stune=100
echo 0 > stune:  debug_ta=100 stune=0     <- silent-failure state
re-write 100:    debug_ta=100 stune=100   <- recovered
```

This also means **any measurement of this knob must verify the stune node, not the kicker.**

### `prefer_idle` must stay 0

| | p90 frame | missed vsync |
|---|---|---|
| `boost=100 prefer_idle=0` | **27–38 ms** | **1–4** |
| `boost=100 prefer_idle=1` | 53–73 ms | 24–61 |

On a normal EAS device `prefer_idle` helps latency. Here it hurts badly, because of the
topology: **cpu0-3 are the fast cores** (900–2001 MHz) and cpu4-7 the slow ones (400–1500 MHz),
so "place on any idle CPU" keeps putting UI threads on weak cores rather than waiting for a fast
one. This is the opposite of the usual big.LITTLE numbering and is easy to get backwards.

### Lesson

Two throughput benchmarks (cold launch, I/O) said "no kernel-level tweak helps on this device".
That conclusion held for throughput and was wrong for *responsiveness*. Frame timing was the only
measurement that could see it, and the knob that works is not the one AOSP documents.

## The other four tweaks: three dead, one adopted on mechanism

With `debug_ta_boost=100` already applied, four further tweaks were tested with the hardened
harness (alternating up/down swipes so the list never bottoms out, 5 reps per block, screen and
keyguard and boost state all asserted before every rep, frame count reported). All four failed.

| tweak | p90 (med) | missed vsync (med) | verdict |
|---|---|---|---|
| *baseline* `ta=100` | 26 ms | 1 | — |
| GPU `gpu_bottom_freq`/`gpu_cust_boost_freq` = 650000 | 27 ms | 0 | no effect |
| `debug_fg_boost=100` (boosts SurfaceFlinger) | 27 ms | 1 | no effect |
| `system-background` cpuset `2-7` → `0-7` | 27 ms | 2 | **adopted anyway — see below** |
| `sched_wakeup_granularity_ns` 2→1 ms, `min_granularity` 3→1 ms, `latency` 10→6 ms | 27 ms | 3 | no effect |
| *baseline repeat (control)* | 23 ms | 1 | — |

**Always run the control twice.** Baseline measured 26 ms at the start of the sweep and 23 ms at
the end with identical settings, so the noise floor is ~3 ms — every tweak above sits inside it.

### The cpuset one: adopted despite the measurement

A single-shot run looked like a win — control 28 ms / 3 missed vsync **twice**, wide 26 ms / 1,
both controls agreeing exactly. Interleaved A/B/A/B over 10 reps per arm, it came out level:

```
control 2-7 : p90 med=27ms  mVsync med=3   p90[29 28 30 24 21 27 22 29 27 26]
wide    0-7 : p90 med=27ms  mVsync med=2   p90[28 32 26 27 26 27 26 29 26 25]
```

**It is in the module anyway**, and the reasoning is worth being precise about, because the
first version of this document got it wrong by writing "rejected".

*No detectable difference is not the same as no difference.* With 10 reps per arm against a
~3 ms noise floor, this test could only resolve effects of roughly 3 ms or more. A real 1–2 ms
gain would be invisible to it however many times it ran. The correct conclusion is
**"undetectable at this sample size"**, not "proven absent" — and the table above should be read
that way for all four rows.

So the tie-break is mechanism, and mechanism favours wide:

- Stock `2-7` excludes cpu0 and cpu1, and on this SoC **cpu0-3 are the fast cores**. AOSP's
  intent for restricting `system-background` is "keep background system work off the big cores",
  which on this topology would have to be `4-7`. `2-7` does not implement that intent; it is
  incoherent here.
- It protects nothing, because `top-app` is already `0-7`. Nothing is being reserved.
- What it *does* do is keep **SurfaceFlinger** — which lives in `system-background` and touches
  every single frame — off two of the four fast cores.
- A cpuset controls only *which* CPUs a task may use. Priority still comes from the `cpu` cgroup
  and nice values, so widening it does not hand background work a larger share of the CPU.

No measured downside, a plausible mechanism, and a measurement too coarse to rule it out: take
the wide one. `taskset` confirms the effect on SurfaceFlinger — affinity mask `fc` → `ff`.

### On reading "no effect" in this document

Every negative result here is bounded by the noise floor of the harness that produced it, which
for the frame-timing tests is ~3 ms of p90. Tweaks are recorded as failing when they cannot be
distinguished from the control, which rules out *large* wins, not small ones. Where a change has
a sound mechanism and no measured cost, that is a reason to take it despite a null result — as
with the cpuset above. Where it has neither, it stays out.

### Why none of it works, and where the remaining time actually goes

The frame breakdown (`dumpsys gfxinfo <pkg> framestats`, parsed by header name — Android 12
inserted `FrameTimelineVsyncId`, `InputEventId`, `FrameDeadline` and `FrameInterval`, so fixed
column indices give nonsense) with the boost already on:

| stage | median | p90 |
|---|---|---|
| input handling | 0.58 ms | 0.87 ms |
| traversal (measure/layout) | 0.16 ms | 0.24 ms |
| draw (record displaylist) | 0.83 ms | 13.35 ms |
| sync + texture upload | 0.79 ms | 1.15 ms |
| **GPU (issue draw → swap)** | **8.68 ms** | **14.05 ms** |
| **swap → frame completed** | **9.36 ms** | **12.31 ms** |
| TOTAL (vsync → completed) | 23.05 ms | 39.96 ms |

App-side CPU work is **~2.4 ms of a 23 ms frame**. The top-app boost already collected everything
available on that path; the remaining ~18 ms is GPU plus composition. That is why no further
CPU-side knob moves the needle, and it is the honest ceiling here:

- GPU DVFS is **not** broken and **not** stuck. Sampled during an actual scroll, load reaches
  72–77% and the clock moves across all three OPPs (400/500/650 MHz) on stock settings. Reading
  `g_cur_opp_idx = 2` and `gpu_loading = 0` off an idle device and concluding otherwise was wrong.
  A floor at 650 MHz changes nothing because the GPU already goes there when asked.
- `usesClientComposition=true usesDeviceComposition=false` — HWC 2.1 on this vendor blob elects
  CLIENT for the whole display, so composition runs on the same GE8320 that is already the
  bottleneck. Not a tunable.

Remaining headroom is GPU capability and the vendor HWC, neither of which is reachable from
userspace.

## Already correct — do not "fix"

- **zram is enabled**: 2.9 GB, `lz4`, ~0 used. `swappiness=100` and `page-cluster=0` are already
  the right values for a zram device.
- **cpusets are right for this layout**: `background` is on `cpu4-5`, which really is the slow
  cluster (cpu0-3 reach 2001 MHz, cpu4-7 only 1500 MHz). Note that `perfmtk`'s `post-fs-data.sh`
  would have written `top-app/boost → 4-7`, pinning the foreground app to the **slow** cores.
- **vm tunables** are sane: `dirty_ratio=20`, `dirty_background_ratio=10`,
  `vfs_cache_pressure=100`, `min_free_kbytes=9571`, `watermark_scale_factor=10`.

## Not available on this kernel

4.9.117 with `CONFIG_SCHED_HMP`/`SCHED_WALT`. **No PSI, no uclamp, no EAS, no schedutil, no
energy model.** Any tweak list written for a 4.14+/5.x EAS device does not apply.

`CONFIG_SCHED_WALT=y` but `sched_use_walt_cpu_util=0` and `sched_use_walt_task_util=0` — WALT is
compiled in and left off by the vendor. Enabling it is untested against MTK's `schedplus`
governor and there is no safe way to validate it here, so it was left alone.

## What actually moved the needle

Most of it was not kernel-level — the one exception is the top-app boost, which is,
and which is also the largest single improvement here.

| Change | Measured effect |
|---|---|
| Removed the `perfmtk` module | green video flashing gone entirely |
| `persist.sys.sf.color_saturation` 1.1 → 1.0 | `forceClientComposition` true → false on every layer; SF CPU 39.4% → 11.6% of a core; GPU missed frames ~21/s → 4.4/s |
| Airplane mode (no SIM present) | stopped a RIL loop NPE-ing `system_server` on every service-state poll |
| `debug_ta_boost=100` (top-app schedtune floor) | scroll missed-vsync **67 → ~0**; p90 frame **~75 ms → ~27 ms** |

### About `perfmtk` specifically

Its `system.prop` is what caused the green video flashing. Checking which properties this
Android 12 SurfaceFlinger binary actually reads:

| property | read by SF? | perfmtk set |
|---|---|---|
| `debug.sf.latch_unsignaled` | yes | — (**the vendor** sets this via `vendor.debug.sf.latch_unsignaled=1`, bridged by phh's `vndk.rc:77`) |
| `debug.sf.enable_gl_backpressure` | yes | `0` |
| `debug.sf.enable_hwc_vds` | yes | `0` |
| `debug.renderengine.backend` | yes | `skiagl` |
| `debug.sf.auto_latch_unsignaled` | **no — Android 13 property** | `false` |
| `debug.sf.predict_hwc_composition_strategy` | **no — Android 13 property** | `0` |
| `debug.sf.disable_backpressure` | **no** | `1` |

Three of its seven SurfaceFlinger properties are inert on this build. Its CPU/thermal half never
applied at all — the governor stayed `schedplus` throughout, and its "performance" profile
requested `MIN_FREQS="900000 400000"`, which are simply the hardware minimums. Its daemon logged
`Failed to apply: powersave` **4136 times** and `Configuration loaded. 0 profiles found` on every
start.

---

# Gotcha: a framework RRO cannot be delivered by a Magisk module

This cost several reboots and caused a visibly degraded system, so it is worth recording.

The cutout overlay targets `android` (framework-res). Shipping it inside a Magisk module at
`system/product/overlay/X652ACutoutFix.apk` **does not work**, and fails in a way that looks
like something else.

**Symptom 1 — silently unscanned**, because the manifest had no `<application>`:

```
W PackageManager: Failed to parse /system/product/overlay/X652ACutoutFix.apk:
  (at Binary XML file line #2): <manifest> does not contain an <application> or <instrumentation>
```

Infinix's own RRO omits `<application>` too, but it was built against `compileSdk 28`. Android 12
rejects it. Fix: `<application android:hasCode="false" />`.

**Symptom 2 — zygote crash loop**, which persists even after symptom 1 is fixed:

```
F zygote : jni_internal.cc:748] JNI FatalError called: (zygote)
           Failed open(/system/product/overlay/X652ACutoutFix.apk, 0): No such file or directory
```

Every ~10 seconds, forever. The file plainly exists and `system_server` can read it — it scans
the package fine (`pm list packages` shows `com.x652a.cutoutfix`). **zygote cannot**, because
Magisk's mounts live in a namespace zygote does not inherit. A framework RRO must be loadable by
zygote, since framework resources are loaded there.

Result: the package registers, the overlay never activates (`cmd overlay list` does not show it),
the cutout stays at the vendor value, and zygote dies in a loop. The user-visible effect is a
system that boots with a status bar but where **apps fail to launch, load partially, or hang** —
which is easy to misattribute to the fingerprint race.

**The overlay is therefore not in the Magisk module.** It must go on a real read-only partition
where zygote can open it — which one is the subject of the next section.

Non-framework RROs (targeting an ordinary app) are not affected by this, since those are loaded
by the app process, not zygote.

---

# Installing the RRO: three dead ends and the one that works

`/product/overlay` is the natural home for a framework RRO and was the original plan. It is not
reachable on this device. What follows is what was actually tried, in order.

## Dead end 1 — `/product/overlay`

`/product` is not a partition here, just a directory inside the system image — same device number
as `/`:

```
/        devno=45844
/product devno=45844     <- same filesystem
/system  devno=45844
/vendor  devno=45843     <- the only separate one
```

And that image is block-deduplicated read-only ext4:

```
# tune2fs -l /dev/block/mmcblk0p20
Filesystem features: ... uninit_bg dir_nlink extra_isize shared_blocks
```

`shared_blocks` means files share physical blocks, so the kernel refuses rw outright:

```
# mount -o rw,remount /
'/dev/root' is read-only
# touch /product/.rwtest
touch: '/product/.rwtest': Read-only file system
```

There is also only 32 MB free, but `shared_blocks` is the hard blocker — free space is moot.
Stripping it with `resize2fs -M` + `e2fsck` is possible in principle and was not attempted: it
rewrites the entire 2.7 GB system image to place an 8.5 KB file.

## Dead end 2 — stock recovery sideload

This device has stock recovery, not TWRP. `adb sideload` mode offers exactly one command:

```
$ adb shell
error: closed
$ adb sideload
adb: sideload requires an argument
```

No shell, so nothing can be mounted or copied. And sideload verifies the package signature
against Infinix's OTA keys, so a self-signed zip is rejected at verification regardless. Flashing
TWRP to `recovery` (`mmcblk0p26`) would restore the option, but `ro.boot.flash.locked=1`.

## Dead end 3 — fabricated overlay (`cmd overlay fabricate`)

Android 12 has fabricated RROs: they live in `/data/resource-cache/*.frro`, need no partition
write at all, and get priority `2147483647` — above every static overlay. They are genuinely in
use here; SystemUI's Material You accents are two of them:

```
2147483647 mut=true STATE_ENABLED com.android.systemui:accent:0
           /data/resource-cache/com.android.systemui-accent-eIa9.frro
```

Ideal, except that it does not work for this resource:

```
# cmd overlay fabricate --target android --name X652ACutout \
    android:string/config_mainBuiltInDisplayCutout 0x03 'M -360,0 L -360,77 L -256,77 L -256,0 Z'
Error: For input string: "M -360,0 L -360,77 L -256,77 L -256,0 Z"
```

Android 12's `FabricatedOverlay.Builder.setResourceValue()` only accepts an `int`, so the shell
command calls `Integer.decode()` on the value. The `String` overload lands in Android 13. The
cutout is a string resource, so this route is closed on S — though it would work fine for a
colour or a dimension, and is the right answer on T and later.

## What works — `/vendor/overlay`

`/vendor` is Infinix's original Android 9 partition: plain ext4, **no** `shared_blocks`, no
dm-verity mapping, 318 MB free.

```
# grep -E ' / | /vendor ' /vendor/etc/fstab.mt6765
/dev/block/platform/bootdevice/by-name/system /       ext4 ro wait,recoveryonly
/dev/block/platform/bootdevice/by-name/vendor /vendor ext4 ro wait,recoveryonly
```

Neither line carries an `avb`/`verify` flag, and the only dm device in `/proc/self/mountinfo` is
userdata's f2fs. So `ro.boot.veritymode=enforcing` has nothing backing it on these partitions and
writing will not trip a corruption state. Confirmed before committing to it:

```
# mount -o rw,remount /vendor && touch /vendor/.rwtest
(ok)
```

Then remount, copy, restore:

```sh
mount -o rw,remount /vendor
cp /sdcard/X652ACutoutFix.apk /vendor/overlay/
chown root:root /vendor/overlay/X652ACutoutFix.apk
chmod 644       /vendor/overlay/X652ACutoutFix.apk
chcon u:object_r:vendor_overlay_file:s0 /vendor/overlay/X652ACutoutFix.apk
sync
mount -o ro,remount /vendor
```

## Winning the priority fight from inside the same directory

Infinix's `framework-res__auto_generated_rro.apk` sits in that same directory and overrides the
same resource, so partition precedence cannot break the tie. The manifest attribute does:

```xml
<overlay android:targetPackage="android" android:isStatic="true" android:priority="100" />
```

AOSP's `OverlayConfig` sorts static overlays by `(android:priority, path)` and applies them in
that order; the last applied wins. Infinix's auto-generated RRO declares `priority="0"`, so `100`
places ours after it. After reboot:

```
 4  mut=false STATE_ENABLED android.auto_generated_rro__  /vendor/overlay/framework-res__auto_generated_rro.apk
21  mut=false STATE_ENABLED com.x652a.cutoutfix          /vendor/overlay/X652ACutoutFix.apk
```

**`mPriority` in `cmd overlay dump` is not the manifest value** — it is the index the overlay
landed on after that sort. Reading the original `4` and `10` as "vendor partition = 4, product
partition = 10" was the wrong model, and it is what made the Magisk `/system/product/overlay`
attempt look like the right idea. `21` is simply where `priority="100"` put us.

Result:

```
before:  cutoutSpec={M -360,0 L -360,76 L -280,76 L -280,0 Z}   Bounds=Rect(0,0 -  80, 76)
after:   cutoutSpec={M -360,0 L -360,77 L -256,77 L -256,0 Z}   Bounds=Rect(0,0 - 104, 77)
```

with `zygote JNI FatalError: 0` and `zygote Failed open: 0` — the crash loop from the Magisk
attempt is gone, because the file is now somewhere zygote can actually open.

---

# `ro.boottime.vendor.fps_hal` predicts a bad boot

The watchdog records this at every `boot_completed`. Across eight consecutive boots it is
perfectly bimodal:

| `fps_hal` ready | StatusBar | outcome |
|---|---|---|
| 70.4 s | 0 | bad |
| 41.6 s | ok | good |
| 69.8 s | 0 | bad |
| 40.6 s | 2 | good |
| 69.4 s | 0 | bad |
| 40.8 s | ok | good |
| 69.7 s | 0 | bad |
| 40.5 s | 1 | good |

4/4 each way, no overlap, ~28 s of separation between the clusters. The value is readable the
instant `boot_completed` fires — roughly 20 s before the StatusBar poll can conclude anything —
so a future watchdog could shorten its observation window on seeing a figure in the high bucket,
while still leaving the StatusBar check as the thing that actually decides. **Not implemented:**
eight samples make a good predictor, but an automatic reboot is too blunt to fire on a guess.

This also explains the failed `setprop ctl.start vendor.fps_hal` experiment, which moved
`fps_hal` from 40.3 s to 69.0 s — it pushed the device out of the good cluster and into the bad
one, which is exactly why boots got worse rather than better.
