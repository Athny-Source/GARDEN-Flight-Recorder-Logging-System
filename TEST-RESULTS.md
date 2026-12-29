# Test results

In-game tests of the G.A.R.D.E.N: Flight Recorder & Logging System inside Garden Engine
(beta.5 Linux runtime, launched through `GardenPlay-linux-x64` Convert & Play, fullscreen
3840x2160, RTX 4070, driver 620.85.02, Nobara Linux, Godot 4.9 dev fork).

## Procedure

- Each run: launcher Convert & Play -> intro skipped -> fixed wait for load -> scripted
  walk (mouse look plus W/A/S/D cycles, identical script every run) -> window closed mid-session.
- "Diagnostics ON" runs add the `GardenDiagnostics` autoload to the game project and set
  `GARDEN_DIAGNOSTICS=1`; baseline runs remove the autoload entirely.
- Walk metrics come from the game's own `godot.log` FrameStall monitor between a log copy
  at walk start and a log copy at walk end. Diagnostics metrics come from the session
  folder (`events.jsonl`, `performance.jsonl`, `performance_summary.json`, `snapshots/`).
- QA snapshot key: `GARDEN_DIAG_SNAPSHOT_KEY=P` for diagnostics runs, because synthetic F10
  from xdotool/XTest arrives in Godot as Ctrl on this KDE desktop. F10 remains the default.
- The game converter rebuilds the worldspace cache on every launcher start; the Vulkan
  pipeline cache (1.9 GB) is warm by these runs. Load/streaming duration still varies run
  to run, which dominates wall-time variance (see notes).

## Runs

### 1. Warm baseline, logging OFF, 300 s walk (full)

| Metric | Value |
| --- | --- |
| Game scene timer advance | 296.5 s of 300 s wall (98.8 %) |
| FrameStalls >100 ms | 4 (mean 453.1 ms, median 447.4 ms, p90/p99/max 798.4 ms) |
| >250 ms / >500 ms | 3 / 1 |

### 2. Quick baseline, logging OFF, 150 s walk

| Metric | Value |
| --- | --- |
| Game scene timer advance | 121.6 s of 150 s wall (81.1 %) |
| FrameStalls >100 ms | 49 (mean 340.9 ms, median 105.5 ms, p90 1288.7 ms, max 2269.0 ms) |
| >250 ms / >500 ms | 13 / 7 |

### 3. Diagnostics pre-fix (c8afab9), 300 s walk

| Metric | Value |
| --- | --- |
| Game scene timer advance | 287.1 s of 300 s wall (95.7 %; scene timer 121.7 at walk start) |
| FrameStalls >100 ms | 33 (mean 352.3 ms, median 151.4 ms, p90 1132.5 ms, max 1295.4 ms) |
| >250 ms / >500 ms | 13 / 5 |
| Session | 469.7 s, 20104 frames, clean_exit true |
| Performance summary | fps_avg 42.8, fps_1pct_low 21.3, frame avg 23.35 ms, p99 47.0 ms, worst 8398.1 ms; hitches >50/250/1000 ms: 163 / 29 / 13 |
| Snapshots | 23 auto, 12 event, 1 manual (P key worked), 1 asset audit |
| Snapshot state collection | avg 9.51 ms, max 32.47 ms |
| Snapshot capture (total incl. frame waits) | avg 197.69 ms, max 2556.73 ms |
| Manual snapshot | state 12.19 ms, capture 67.94 ms, post 0.20 ms (PNG 2560x1440) |
| Diagnostics self-cost (`diag_overhead`) | avg 33.3 us/frame, max 32,541 us (32.5 ms) |
| Asset audit | 17,029 nodes, 3,372 meshes, scan_ms 1129.94, 4 NULL_MESH doors, 10 audio players without stream |
| Freeze dumps | 2 (3390 ms, 3233 ms) |

### 4. Diagnostics post-fix (chunked audio scan, off-thread event JSON), 300 s walk

| Metric | Value |
| --- | --- |
| Game scene timer advance | 231.7 s of 300 s wall (77.2 %; scene timer only 44.2 at walk start, load still in progress) |
| FrameStalls >100 ms | 63 (mean 987.7 ms, median 213.5 ms, p90 2396.2 ms, max 10346.0 ms) |
| >250 ms / >500 ms | 31 / 28 |
| Session | 469.6 s, 7721 frames, clean_exit true |
| Performance summary | fps_avg 16.5, fps_1pct_low 4.7, frame avg 60.75 ms, p99 214.0 ms, worst 44079.5 ms; hitches >50/250/1000 ms: 2208 / 72 / 45 |
| Snapshots | 20 auto, 13 event, 1 manual, 1 asset audit |
| Snapshot state collection | **avg 0.23 ms, max 0.47 ms** |
| Snapshot capture (total incl. frame waits) | avg 227.39 ms, max 3151.17 ms |
| Manual snapshot | state 0.06 ms, capture 142.02 ms (wait 91.46 ms + read 50.50 ms), post 0.23 ms |
| Diagnostics self-cost (`diag_overhead`) | **avg 28.8 us/frame, max 824 us (0.82 ms)** |
| Asset audit | 20,272 nodes, 4,378 meshes, scan_ms 16452.04 (wall across frames while the game stalled), 5 NULL_MESH (4 doors plus PrewarVaultElevatorREF), 9 audio players without stream |
| Freeze dumps | 7 (3025-3379 ms), all between 08:51:27 and 08:54:53 during the slow load |
| Scene fallback | last_known_state.scene = res://scenes/play/sanctuary_prewar.tscn |

## What the runs show

1. **The fix worked on diagnostics self-cost.** Snapshot state collection dropped from
   9.51 ms avg / 32.47 ms max to 0.23 ms avg / 0.47 ms max (the synchronous tree-wide audio
   scan is gone). `diag_overhead` max per frame dropped from 32,541 us to 824 us, average
   28.8 us/frame - about 0.003 % of a 1 s frame and negligible at any playable frame rate.
2. **Snapshot capture readback is the real remaining cost.** The manual snapshot spent
   91.46 ms waiting on `frame_post_draw` and 50.50 ms in the 2560x1440 readback; auto and
   event JPEG snapshots read back 23-73 ms. This is GPU-to-CPU synchronisation and does
   not depend on implementation language (see `docs/rust-evaluation.md`).
3. **Run-to-run game variance is large and is not caused by the autoload.** Run 4 hit a
   much slower prewar load than run 3 (scene timer only 44.2 at walk start versus 121.7,
   a 44 s main-thread stall at 08:52:16, seven 3 s freezes all before 08:54:53). The watchdog only observed those stalls (its own callback runs on a separate thread); the
   autoload's own measured main-thread cost stayed under 1 ms per frame for the whole
   session. Run 2 (baseline) similarly had 49 stalls in only 150 s while run 1 (baseline)
   had 4 in 300 s, confirming the variance comes from the game/loader, not the diagnostics.
4. **The log data is honest and useful.** The same asset audit that found 4 null-mesh doors
   in run 3 found a 5th (`PrewarVaultElevatorREF_0CA85A_Fallout4_esm`) in run 4, plus 9-10
   audio players with null streams, without stalling the main thread (chunked 300 nodes
   per frame). Wall/readback numbers are reported separately so waits are not mistaken for
   CPU cost.

## Notes and limits

- Full comparison requires warm pipeline caches: the earlier 439 s cold run had a mean
  frame of 422 ms and 849 stalls >250 ms with diagnostics, versus 198 ms and 40 on a
  baseline run; that gap was first-run shader/pipeline compilation, not diagnostics.
- The 150 s load wait before each walk is fixed, so a slower load pushes streaming stalls
  into the walk window; walk stats are only comparable when the game reached gameplay at
  the same scene-time point.
- Test artifacts live in `/home/athny/.hermes/cache/scratch/gfr/garden_play/` (sessions,
  Godot logs, walk screenshots) and are not committed.
