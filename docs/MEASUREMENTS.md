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
