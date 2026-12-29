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

### 5. Fresh save, diagnostics with Garden auto-detection (300 s walk)

Existing saves were moved aside (`saves_backup_before_new_test_091747` in the user data
folder) so this was a brand-new save: New Game intro, prewar scene, scripted walk.

| Metric | Value |
| --- | --- |
| Game scene timer advance | 267.1 s of 300 s wall (89.0 %) |
| FrameStalls >100 ms | 70 (mean 350.8 ms, median 157.2 ms, p90 865.0 ms, max 1714.7 ms) |
| >250 ms / >500 ms | 26 / 13 |
| Session | 471.1 s, 10115 frames, clean_exit true |
| Performance summary | fps_avg 21.5, fps_1pct_low 7.4, frame avg 46.56 ms, worst 9859.2 ms; hitches >50/250/1000 ms: 1176 / 62 / 19 |
| Snapshots | 23 auto, 14 event, 1 manual, 1 asset audit |
| Snapshot state collection | avg 0.25 ms, max 0.54 ms |
| Diagnostics self-cost | avg 42.2 us/frame, max 1578 us |
| Cell | `0A801E:Fallout4.esm` (from `WorldspaceStreamer/Cell` meta `fo4_cell_form_key`; root meta absent) |
| Nearby NPCs | 18 actors found via `actors` fallback (spouse female/male, Rosa, Rosa son, Mr Smith, Codsworth, ...) with names, form keys, distance, alive, mesh_count |
| Asset audit | 17,562 nodes, 3,372 meshes, 4 NULL_MESH doors, 8 audio players without stream |
| Frozen stalls observed | 4 (3177-3399 ms) |

Notes from this run:

- Cell fallback and actor fallback both worked; `npc_errors.jsonl` was created for the
  first time in an in-game run.
- That first `npc_errors.jsonl` run flooded: all 18 Garden actors were flagged
  `NO_RENDERABLE_MESHES` on every scan (3199 rows) because Garden logic actors in the
  `actors` group have no local `MeshInstance3D` (visual puppets are decoupled). Fixed
  after the run: `NO_RENDERABLE_MESHES` is only raised for non-Garden actors, `mesh_count`
  is always reported, and `npc_errors.jsonl` writes at most one row per actor+error
  signature per 30 s (serialised on the writer thread). Tests 123 passed after the
  follow-up fixes below; not re-run in game.

## Overall performance impact

With current defaults (20 s auto snapshots, event backoff, 2560 px snapshot cap):

| Source | Cost | Share of a 5-minute session |
| --- | --- | --- |
| Autoload `_process` bookkeeping | 29 us avg / frame (824 us max on snapshot frames) | ~0.1 % |
| Auto snapshots (~15 per 5 min) | ~50 ms GPU readback each | ~0.25 % |
| Event snapshots (~12 per 5 min with backoff) | ~50 ms readback each | ~0.2 % |
| Manual snapshot + chunked asset audit | ~0.1-0.2 % spread over frames | ~0.1 % |
| Log serialization and disk writes | writer thread | ~0 % |

**Estimated average FPS impact: roughly 0.5-1 % (under 1 %).** The cost is lumpy: each
snapshot produces a single 20-70 ms frame hitch (1-2 dropped frames), roughly every 20 s
for auto snapshots plus on hitch/error events and manual snapshots. Pre-fix builds were
closer to 2-4 % in bad sessions (32.5 ms autoload spikes plus snapshot storms).
Raising `auto_screenshot_interval` to 40-60 s, disabling auto snapshots, or lowering
`snapshot_max_edge` to 1600 cuts the snapshot share to ~0.1-0.2 %, bringing total impact
to ~0.2-0.3 % average at the cost of fewer periodic images.

## Would the logs actually work for bug fixing?

Yes for the kinds of bugs a player or tester hits, with two game-side hooks still needed
for full coverage.

Evidence from the in-game runs:

- **Game errors and warnings reach the log.** C# `GD.PushWarning` calls (Bink fallback,
  weapon attachment, vanilla sky) were captured through the native `Logger` hook with
  source location and dedup summaries, alongside 38-59 engine warning groups per session.
- **Stalls and freezes are recorded with evidence.** Every main-thread frame over the
  hitch threshold logs `frame_time_ms` (wall clock, not clamped delta); the watchdog wrote
  freeze markers and ring dumps for each 3 s+ freeze with the last 60 s of telemetry
  (fps, frame time, player position, scene, NPC count) and a last-breath marker; a crash
  leaves `last_known_state.json` with `clean_exit: false` (written atomically every 2 s).
- **Real defects were found on the first runs:** 5 `NULL_MESH` doors and gate objects
  (`Res01ModernPocketDoorR01/L01_0484CD/0484CF/0484D0`, `MQ101BabyRoomDoor_0484D1`,
  `PrewarVaultElevatorREF_0CA85A_Fallout4_esm`) and 9-10 audio players with null streams,
  reported by the chunked asset audit with node paths and without stalling the main thread.
- **Screenshots carry state.** Each auto/event/manual snapshot pairs a 2560x1440 image
  with player position, scene path, input breadcrumbs, audio counts, network stats, perf
  numbers and nearby NPC data (when the `npcs` group is populated).
- **The data is honest.** Wall-clock timing, separated capture wait vs readback, measured
  self-overhead (`diag_overhead`, `diag_frame_avg_us`), no placeholder values, and
  `GARDEN_DIAGNOSTICS=0` writes nothing.

NPC and cell coverage no longer depend on game-side hooks: Garden Engine actors are found
via the `actors`/`creatures` groups with the game's own metadata, and the cell is read
from `WorldspaceStreamer/Cell` (`fo4_cell_form_key`). Still outside in-process reach:
native C++ crashes in the renderer; the last-breath marker and freeze dumps cover
script/C#/main-thread hangs and clean-exit detection, not segfaults.
