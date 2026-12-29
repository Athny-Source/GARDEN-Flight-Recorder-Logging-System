# Benchmarks

Measured performance data for the diagnostics in Garden Engine, plus what is measured
versus what is modelled. Raw run tables also live in `TEST-RESULTS.md`.

## Environment and method

- Garden Engine beta.5 Linux runtime launched through `GardenPlay-linux-x64` (Convert & Play),
  fullscreen 3840x2160, Vulkan Forward+, RTX 4070 (driver 620.85.02), i7-14700K, 64 GB RAM,
  Nobara Linux, Godot 4.9 dev fork.
- "Diagnostics" runs inject the `GardenDiagnostics` autoload into the installed game
  project and set `GARDEN_DIAGNOSTICS=1`; baseline runs remove it.
- Walk metrics come from the game's own `godot.log` FrameStall monitor between a log copy
  at walk start and one at walk end. Scripted walk (mouse look + W/A/S/D cycles) is
  identical between runs.
- Diagnostics metrics come from the session folder: `performance.jsonl`,
  `performance_summary.json`, `events.jsonl`, snapshots.
- The launcher converter rebuilds the worldspace cache on every start (about 2 minutes).
  The 1.9 GB Vulkan pipeline cache is warm for all runs below. Load/streaming duration
  still varies between runs and dominates wall-clock variance.

## In-game runs

| # | Run | Walk | Scene timer advance | FrameStalls >100 ms | >250 / >500 ms |
| --- | --- | --- | --- | --- | --- |
| 1 | Baseline, diagnostics OFF (warm) | 300 s | 296.5 s (98.8 %) | 4 (mean 453 ms, max 798 ms) | 3 / 1 |
| 2 | Baseline, diagnostics OFF (quick) | 150 s | 121.6 s (81.1 %) | 49 (mean 341 ms, max 2269 ms) | 13 / 7 |
| 3 | Diagnostics pre-fix (c8afab9) | 300 s | 287.1 s (95.7 %) | 33 (mean 352 ms, max 1295 ms) | 13 / 5 |
| 4 | Diagnostics post-fix (2bebd1a) | 300 s | 231.7 s (77.2 %; load still running at walk start, 44 s game stall) | 63 (mean 988 ms, max 10346 ms) | 31 / 28 |
| 5 | Fresh save, Garden auto-detection (58249c4) | 300 s | 267.1 s (89.0 %) | 70 (mean 351 ms, max 1715 ms) | 26 / 13 |

Run 4 hit a much slower prewar load than run 3 (scene timer 44.2 at walk start versus
121.7, one 44 s main-thread stall and seven 3 s freeze dumps, all before 08:55). That is
the game's loader, not the autoload (see self-cost below). Run 2 versus run 1 shows the
same baseline variance without any diagnostics.

### Session summaries

| Run | Session | Frames | fps_avg | 1 % low | Frame avg | Worst frame | Hitches >50 / 250 / 1000 ms |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 3 (pre-fix) | 469.7 s | 20104 | 42.8 | 21.3 | 23.35 ms | 8398 ms | 163 / 29 / 13 |
| 4 (post-fix) | 469.6 s | 7721 | 16.5 | 4.7 | 60.75 ms | 44080 ms | 2208 / 72 / 45 |
| 5 (fresh save) | 471.1 s | 10115 | 21.5 | 7.4 | 46.56 ms | 9859 ms | 1176 / 62 / 19 |

Sessions include loading; they are not equivalent to walking FPS.

## Diagnostics self-cost (measured, not modelled)

Measured around the autoload's own `_process` body every frame:

| Run | `diag_overhead.avg_us` | `diag_overhead.max_us` | Snapshot state collect avg / max |
| --- | --- | --- | --- |
| 3 (pre-fix, c8afab9) | 33.3 us | 32,541 us (32.5 ms) | 9.51 ms / 32.47 ms |
| 4 (post-fix, sync audio scan removed) | 28.8 us | 824 us (0.82 ms) | 0.23 ms / 0.47 ms |
| 5 (fresh save) | 42.2 us | 1,578 us (1.58 ms) | 0.25 ms / 0.54 ms |

The pre-fix max spike was the synchronous tree-wide audio scan inside snapshot state
collection. After replacing it with a chunked refresh, the worst measured autoload frame
is 0.8-1.6 ms; the average is 29-42 us.

## Snapshot capture cost (measured)

Manual snapshot (lossless PNG, 2560x1440 from a 3840x2160 frame), run 4:

- `image_capture_ms` 142.02 ms = `image_wait_ms` 91.46 ms (two `frame_post_draw` waits)
  + `image_read_ms` 50.50 ms (GPU-to-CPU readback).
- State collection 0.06 ms, post 0.23 ms.

Auto and event snapshots (JPG, 2560x1440):

- Run 3: capture avg 197.69 ms, max 2556.73 ms (includes frame waits during hitches);
  state collect avg 9.51 ms.
- Run 4: auto capture avg ~49 ms (wait 26 ms + read 23 ms typical; read max 72.94 ms),
  event capture max read 61.43 ms; state collect max 0.47 ms.
- Run 5: 23 auto + 14 event + 1 manual snapshots; state collect avg 0.25 ms / max 0.54 ms.

`image_wait_ms` is waiting for the engine to finish frames, not CPU work. The readback
(20-70 ms at 2560x1440) is synchronous GPU-to-CPU transfer and is the single largest cost
the diagnostics adds.

## Overall performance impact: modelled estimate

**There is no completed warm A/B of the optimised build against a baseline.** The
following is modelled from measured components and must be treated as an estimate, not a
benchmark result:

| Source | Measured input | Share of a 5-minute session |
| --- | --- | --- |
| `_process` bookkeeping | 29-42 us average per frame | ~0.1 % |
| Auto snapshots (~15 per 5 min at 20 s) | ~50 ms readback each | ~0.25 % |
| Event snapshots (~12 per 5 min with backoff) | ~50 ms readback each | ~0.2 % |
| Manual snapshot + chunked asset audit | ~0.2 % spread over frames | ~0.1 % |
| Log serialization and disk writes | writer thread | ~0 % |

Model: 15 x 50 ms + 12 x 50 ms = 1.35 s of readback per 300 s = 0.45 % of wall time,
plus ~0.1 % bookkeeping. Estimated average impact: **0.5-1 % FPS**, lumpy (each snapshot
is a 20-70 ms single-frame hitch). With `auto_screenshot_interval` at 40-60 s, auto
snapshots off, or `snapshot_max_edge` at 1600 the snapshot share drops to ~0.1-0.2 %.

What would prove it: a single warm session with diagnostics enabled and the baseline
measured the same session by toggling `GARDEN_DIAGNOSTICS` between runs after the scene
has loaded, or a fixed-build A/B where both walks start at the same scene-timer value.
Neither was run.

## Test evidence and coverage limits

- `tests/run_tests.sh`: 123 headless checks + windowed smoke test pass on Godot 4.8
  stable (Linux, Vulkan). They cover schema, behaviour, thread shutdown and fallbacks;
  they cannot exercise a real GPU readback, a real freeze or Windows file paths.
- Real-world evidence: the Garden Engine smoke runs and the five in-game runs tabled above.
- No CI is configured in this repo; tests are run locally via `tests/run_tests.sh`.
- Compatibility: written against the Godot 4.5+ `Logger` API (only `_log_error` is
  implemented; `Logger` is RefCounted and must not be freed manually). Tested on Godot
  4.8 stable and the Garden Engine 4.9 dev mono fork. Godot 4.5-4.7 are not tested.
- Windows: path handling, plugins.txt candidates, rename fallback and BOM/CRLF parsing are
  unit-tested in platform-neutral form; the project has not been run on Windows.
