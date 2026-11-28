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

## Rejected: schedtune top-app boost

The kernel has `CONFIG_SCHED_TUNE=y` and `/dev/stune/top-app/schedtune.boost` is writable, but
sits at `0` — Android 12's GSI no longer writes stune values (AOSP moved to uclamp, which this
4.9 kernel does not have). That looked like a real gap worth closing.

Settings cold launch, A/B/A/B interleaved, 5 measured reps each:

| | run 1 | run 2 | avg |
|---|---|---|---|
| `boost=0 prefer_idle=0` | 953 ms | 943 ms | **948 ms** |
| `boost=10 prefer_idle=1` | 959 ms | 968 ms | **964 ms** |

**Verdict: no benefit, marginally negative. Not applied.** Plausibly MTK's `schedplus` governor
does not consume schedtune, and/or app launch here is not CPU-frequency-bound.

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

None of it was kernel-level.

| Change | Measured effect |
|---|---|
| Removed the `perfmtk` module | green video flashing gone entirely |
| `persist.sys.sf.color_saturation` 1.1 → 1.0 | `forceClientComposition` true → false on every layer; SF CPU 39.4% → 11.6% of a core; GPU missed frames ~21/s → 4.4/s |
| Airplane mode (no SIM present) | stopped a RIL loop NPE-ing `system_server` on every service-state poll |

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

**The overlay is therefore not in the Magisk module.** It must be installed into the real
partition, where zygote can see it:

```sh
# needs TWRP, or phh's rw-system on a writable /system
cp X652ACutoutFix.apk /product/overlay/
chmod 644 /product/overlay/X652ACutoutFix.apk
chcon u:object_r:vendor_overlay_file:s0 /product/overlay/X652ACutoutFix.apk   # or system_file
```

`/system` here is `/dev/root` mounted read-only with ~32 MB free, so the 8.5 KB APK fits.

Non-framework RROs (targeting an ordinary app) are not affected by this, since those are loaded
by the app process, not zygote.
