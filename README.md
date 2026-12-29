# G.A.R.D.E.N: Flight Recorder & Logging System

Always-on diagnostic logging and flight-recorder system for **Garden Engine** (Godot 4.5+ fork running Fallout 4). It starts with the game, captures engine, script and NPC anomalies, takes periodic and event-triggered screenshots, dumps a 60-second telemetry ring on demand or on freeze, and answers F10 with a lossless snapshot.

Status: implemented and verified with a 123-check headless acceptance suite and a windowed screenshot smoke test (Godot 4.8 stable, Linux/Vulkan), plus in-game runs on the Garden Engine 4.9 dev fork. Written against the Godot 4.5+ `Logger` API (only `_log_error` is implemented; tested on 4.8 and 4.9, 4.5-4.7 untested). No CI is configured; run `tests/run_tests.sh` locally.

Performance up front (details and raw runs in `BENCHMARKS.md` and `TEST-RESULTS.md`): measured autoload cost is **29-42 us per frame average, 0.8-1.6 ms maximum**; because of the synchronous 2560x1440 GPU readback per snapshot (20-70 ms), the overall average impact is **modelled at 0.5-1 % FPS** - an estimate, not a completed warm A/B. Known gaps and the response to an external review are in `docs/independent-review-response.md`.

## What it does

| Feature | Summary |
| --- | --- |
| Native `Logger` hook | Intercepts `push_error()`, `push_warning()`, GDScript runtime errors, shader warnings and C++ `ERR_PRINT` through `OS.add_logger()`. |
| Deduplication | Events (file, line, message) log once immediately, then are suppressed for 5 s and reported as one summary carrying `suppressed_count`. Engine warning/error keys normalise variable tokens (hex ids and numbers collapse to `#`) so changing form ids/frame numbers dedup together. `npc_errors.jsonl` is rate-limited to one row per actor+signature per 30 s. |
| Buffered background I/O | One writer thread owns all image encoding and file writes. Lines flush at 32 KB or 2 s; `ERROR`/`CRITICAL` force an immediate flush. |
| 60-second ring buffer | One compact telemetry entry per second in RAM (FPS, frame time, VRAM, RAM, player position, cell, nearby NPC counts). Dumped on errors, hitches, F10 and freezes. |
| Snapshots | Auto JPG every 20 s (deferred on slow frames); event JPG + ring dump on new engine error, frame hitch over 50 ms or NPC audit failure (backoff 5, 10, 20, 40 s...); manual lossless PNG + ring dump on F10. Each pairs with a state JSON. Hitch frames during a capture are still logged as `FRAME_HITCH` with `diag_snapshot: true` and counted in the summary. |
| Nearby NPC audit | Scans the `npcs` group every 2 s within 50 m of the player, falling back to Garden Engine's `actors`/`creatures` groups and `fo4_*` metadata when `npcs` is empty: NaN transforms, fell through the world, unreachable navigation targets, null meshes, missing materials, Papyrus error metadata. |
| Freeze watchdog | Separate thread watching the main-thread heartbeat. A stall over 3 s writes `MAIN_THREAD_FREEZE` plus the ring buffer dump straight to disk; dumps carry `context: scene_load` (within 10 s of start/scene change) or `runtime`. |
| PC specs | Once per launch: OS/distro/arch/locale/timezone, CPU model and cores, RAM total/free/available, GPU adapter/vendor/API/rendering driver, display and window size, engine version. Written to `system_info.json` and embedded in `SESSION_START`. |
| FPS performance logging | `performance.jsonl` sample every 5 s (avg/min FPS, frame time avg/max, hitches, draw calls, objects, VRAM, RAM, cell, ping). End-of-session `performance_summary.json` with avg FPS, 1% low, min FPS, frame-time p99/worst, and 50/250/1000 ms hitch counts. |
| Internet latency probe | **Opt-in (off by default)**. Background thread measuring TCP connect time to configured targets; point `latency_targets` at the game server. Example targets (Cloudflare/Google DNS) are only used if enabled. `network.jsonl`, WARN on failure or over 200 ms, latest ms in ring, perf samples and snapshots. |
| Diagnostics mode gate | Off unless `GARDEN_DIAGNOSTICS=1` (launcher), `--garden-diagnostics` or the build default enables it. See `docs/diagnostics-mode-proposal.md`. |
| Load / transition timing | `timings.jsonl`: `startup_to_first_frame`, cell loads, shader warmup, saves and any host-timed transition through `log_timing()` / `begin_timing()` + `end_timing()`. Over `slow_load_ms` also logs `PERF SLOW_TIMING` WARN. |
| Mods / load order and settings | `system_info.json` gains `settings` (max FPS, vsync, window mode, physics ticks, AA/scaling/lighting project settings), `audio` (driver, mix rate, output latency, buses), `gpu.driver_info`, `display.dpi`, optional `cmdline_user_args` (opt-in), and `mods` parsed from `plugins.txt` (hash + list). `probe_plugins()` / `record_plugins()` write `mods.json` and log `SYSTEM MOD_LIST`. |
| Last-breath marker | `last_known_state.json`, rewritten atomically every 2 s with uptime, frame, FPS, frame time, cell, position, last event, last input, NPC and ping state, `clean_exit: false`. A watchdog freeze writes `frozen: true` + freeze dump path; clean shutdown writes `clean_exit: true`. Atomic write never deletes the target first: on rename failure the old file is moved to `.prev`, the new file placed, and `.prev` removed only on success (or the old file restored). Survives hard crashes as a post-mortem anchor. |
| Retention | At session start, `session_*` folders under `session_root` are pruned to `max_sessions` (default 5) and `max_total_session_mb` (default 256), oldest first; the current session and files outside `session_*` are never touched. |
| Schema version | Every output carries `schema_version` (currently 1): events, `system_info.json`, snapshots, ring dumps, freeze dumps, `last_known_state.json`, `performance_summary.json`, `mods.json`, `assets.jsonl`. |
| Memory growth and alerts | `performance.jsonl` adds `memory_static_mb`, `peak_ram_mb`, `peak_vram_mb`, per-sample `fps_1pct_low` and `frame_time_p99_ms`. `PERF MEMORY_HIGH` WARN when RAM/VRAM crosses `memory_warn_ram_mb` / `memory_warn_vram_mb`. Summary carries memory peaks and `frame_hitch_events`. |
| Cell, streaming, scripts | Auto `CELL CELL_ENTER` / `CELL_EXIT` (with `time_in_cell_s`) from root meta `current_cell`; `log_cell_enter(cell, load_ms)` adds a `cell_load` timing; `log_streaming({...})` writes `streaming.jsonl` (backlog, HLOD/texture/material misses); `log_script_call(name, ms)` writes `scripts.jsonl` and warns `SCRIPT SLOW_CALL` over `slow_script_ms`. |
| Repro and game breadcrumbs | Input breadcrumb ring (keys/buttons only, no text) attached to snapshot state as `recent_input` and to the last-breath marker. Game markers via `log_quest_stage`, `log_location`, `log_save`, `log_load`, `log_player_state` / `mark(kind, data)` write `markers.jsonl` and `GAME` events. |
| Asset, audio and network session checks | Manual snapshots run `run_asset_audit()`: `assets.jsonl` + `ASSET AUDIT` event listing null meshes / missing materials (max 50 paths). Snapshot state gains `audio` (player/playing/missing-stream counts) and `network` (latest `log_network_stats()` sample: bytes, packets, loss %, jitter, RTT, peers). |

## Repository layout

| Path | Contents |
| --- | --- |
| `systems/diagnostics/garden_diagnostics.gd` | Autoload singleton: orchestration, timers, snapshots, NPC audit, telemetry, shutdown. |
| `systems/diagnostics/garden_engine_logger.gd` | `extends Logger` native error hook queue. |
| `systems/diagnostics/diagnostic_writer.gd` | Background writer thread, buffered flush, direct watchdog writes, image encoding. |
| `systems/diagnostics/error_deduplicator.gd` | Time-window deduplication and `suppressed_count` summaries. |
| `systems/diagnostics/telemetry_ring_buffer.gd` | Thread-safe fixed-capacity ring of telemetry entries. |
| `systems/diagnostics/freeze_watchdog.gd` | Heartbeat watchdog thread. |
| `systems/diagnostics/npc_auditor.gd` | NPC inspection and radius scan. |
| `systems/diagnostics/system_probe.gd` | PC specs collector (OS, CPU, RAM, GPU, display, engine). |
| `systems/diagnostics/performance_tracker.gd` | Frame-time accumulator, FPS interval samples, histogram-based 1% low summary. |
| `systems/diagnostics/latency_probe.gd` | Background TCP-connect latency probe with configurable targets. |
| `demo/` | Manual demo scene: fake player, healthy actor and two broken actors, F10 support. |
| `tests/test_diagnostics.gd` | 123-check headless acceptance suite (session start, system info, plugins, dedup, ring, snapshots, performance, latency, Garden fallbacks, timings/cells, streaming/scripts/markers, last-breath/memory alerts, input/audio/asset audit, NPC audit, hitch, freeze, shutdown). |
| `tests/screenshot_smoke.gd` | Windowed smoke test: real JPG and PNG files plus paired state JSON, real GPU adapter, performance sample. |
| `tests/run_tests.sh` | Runs import, headless suite, and the windowed smoke test when a display exists. |
| `docs/design.md` | Architecture, threading model, data schemas, integration checklist, acceptance matrix, limits. |
| `BENCHMARKS.md` | Measured runs, diagnostics self-cost, snapshot costs, and the modelled overhead estimate with its limits. |
| `docs/independent-review-response.md` | Point-by-point status of the external review and remaining gaps. |
| `docs/rust-evaluation.md` | Whether a Rust GDExtension or C# rewrite would help. |
| `docs/diagnostics-mode-proposal.md` | Launcher Diagnostics Mode proposal and full list of what gets logged. |
| `project.godot` | Minimal Godot 4.5+ project wiring the autoload, input defaults and call-stack tracking. |

## Quick start (Garden Engine integration)

1. Copy `systems/diagnostics/` into the game's `res://systems/diagnostics/`.
2. Register the autoload: Project Settings -> Globals -> Autoload -> `GardenDiagnostics` = `res://systems/diagnostics/garden_diagnostics.gd`.
3. Optional: enable `debug/settings/gdscript/always_track_call_stacks = true` (set in this repo's `project.godot`) if you want script stack traces for release-build errors; it adds GDScript call-stack tracking cost to the whole project, so leave it off for performance measurements.
4. Put the player controller in the `player` group and every spawned Fallout 4 actor in the `npcs` group. Garden Engine compatibility: the player is already in `player`; when `npcs` is empty the actor scan falls back to the game's `actors`/`creatures` groups (player excluded, cleared corpses skipped) and reads Garden's actor metadata (`fo4_form_key`, `fo4_resolved_npc_key`, `display_name`, `fo4_base_name`, `fo4_alive`).
5. On spawn, set actor metadata: `form_id`, `editor_id`, `current_ai_package`. When the Papyrus VM or AI runner raises on an actor, append the string to `papyrus_errors`.
6. Optional: set `get_tree().root.set_meta("current_cell", "<cell name>")` so snapshots and telemetry record the cell. Without it, the cell is read from the loaded cell node's `fo4_cell_form_key` meta at `WorldspaceStreamer/Cell` (Garden Engine), cached for 0.5 s.
7. The `diag_snapshot` action (F10) is added to the InputMap automatically if missing.

Logs land in `user://diagnostic_logs/session_YYYY-MM-DD_HH-MM-SS/`.

```
system_info.json          # PC specs: OS, CPU, RAM, GPU, display, settings, audio, mods, engine
events.jsonl              # every structured event, one JSON object per line
session.log               # same events, human-readable
performance.jsonl         # FPS sample per perf_sample_interval (5 s) with 1% low, peaks, ping
performance_summary.json  # end-of-session FPS stats, 1% low, hitch counts, memory peaks, ping block
network.jsonl             # latency probe results (TCP connect ms per target)
network_session.jsonl     # in-game network stats samples (bytes, packets, loss, jitter, RTT)
timings.jsonl             # load/transition timings (startup, cell loads, shader warmup, saves)
mods.json                 # active plugin list + plugins.txt hash
markers.jsonl             # game breadcrumbs (quest stage, location, save, load, player state)
scripts.jsonl             # script call timings (+ SCRIPT SLOW_CALL events over threshold)
streaming.jsonl           # streaming backlog / HLOD / cache miss samples
npc_errors.jsonl          # actor anomaly records
assets.jsonl              # asset audit results (null meshes, missing materials, audio)
last_known_state.json     # last-breath marker, rewritten every 2 s and on freeze/shutdown
ring_dumps/               # dump_NNNN_HHMMSS.json (event/manual), freeze_NNNN_HHMMSS.json (watchdog)
snapshots/                # auto_*.jpg/.json, event_*.jpg/.json, manual_*.png/.json
```

Diagnostics mode gating: the autoload runs when `GARDEN_DIAGNOSTICS` is `1` (or unset with `default_enabled = true`). Set `GARDEN_DIAGNOSTICS=0` to disable; a Garden Engine build sets `default_enabled = false` so only the launcher switch enables it. See `docs/diagnostics-mode-proposal.md`.

## Configuration

All knobs are exported on the `GardenDiagnostics` node (editable in the inspector or from script):

| Setting | Default | Meaning |
| --- | --- | --- |
| `session_root` | `user://diagnostic_logs` | Parent folder of timestamped sessions. `GARDEN_DIAG_SESSION_ROOT` env var overrides it. |
| `auto_screenshot_interval` | 20.0 | Seconds between periodic snapshots. Deferred on frames over 250 ms unless 4x overdue. |
| `use_jpg_for_auto` | true | JPG (0.85) for auto and event snapshots; false uses PNG. Manual is always PNG. |
| `npc_scan_interval` / `npc_scan_radius` | 2.0 / 50.0 | NPC audit cadence and radius (horizontal meters). |
| `ring_interval` / `ring_capacity` | 1.0 / 60 | Telemetry ring sampling and length. |
| `dedup_window` | 5.0 | Suppression window for matching events (engine keys normalised; summaries repeat each window while suppressed). |
| `flush_bytes` / `flush_interval` | 32768 / 2.0 | Buffered write thresholds. |
| `frame_hitch_ms` | 50.0 | Frame time that counts as a hitch. |
| `event_snapshot_cooldown` | 5.0 | Base seconds between event-triggered snapshots. While triggers keep firing the interval backs off x2 each time (5, 10, 20, 40, 40...) up to `event_snapshot_max_backoff`, and resets after 60 s of quiet, so a hitch storm cannot cause a snapshot storm. |
| `event_snapshot_max_backoff` | 8.0 | Maximum multiplier applied to `event_snapshot_cooldown` by the backoff. |
| `freeze_threshold_ms` / `watchdog_poll_ms` | 3000 / 500 | Freeze watchdog thresholds. |
| `enable_engine_logger` / `enable_watchdog` | true | Kill switches. |
| `default_enabled` | true | Build default for Diagnostics mode when no env var or CLI flag says otherwise (set false in the engine build). |
| `perf_sample_interval` | 5.0 | Seconds between `performance.jsonl` samples. |
| `enable_latency_probe` | false | Opt-in internet latency probe (opens outbound TCP connections). |
| `max_sessions` / `max_total_session_mb` | 5 / 256.0 | Retention: prune oldest `session_*` folders at session start. |
| `collect_cmdline_user_args` | false | Include user CLI arguments in `system_info.json` (can contain account names/paths). |
| `latency_interval` / `latency_timeout_ms` | 15.0 / 1500 | Probe cadence and per-target connect timeout. |
| `latency_warn_ms` / `latency_alert_cooldown` | 200.0 / 60.0 | High-latency threshold and alert cooldown. |
| `latency_targets` | Cloudflare 1.1.1.1:53, Google 8.8.8.8:53 | List of `{label, host, port}` targets, only used when `enable_latency_probe` is true; point at the game server. |
| `plugins_txt_path` | "" | Explicit plugins.txt path; otherwise `GARDEN_PLUGINS_TXT` env var, then `user://plugins.txt`. |
| `slow_load_ms` / `slow_script_ms` | 2000.0 / 50.0 | Thresholds for `SLOW_TIMING` and `SLOW_CALL` warnings. |
| `lastbreath_interval` | 2.0 | Seconds between last-breath marker rewrites. |
| `memory_warn_ram_mb` / `memory_warn_vram_mb` | 8192.0 / 0.0 | `MEMORY_HIGH` thresholds (0 disables). |
| `memory_alert_cooldown` | 60.0 | Minimum seconds between memory alerts. |
| `input_history_size` | 32 | Input breadcrumbs kept in RAM (key/button names only). |
| `asset_audit_on_snapshot` | true | Run the tree-wide asset audit on manual snapshots. |
| `asset_audit_nodes_per_frame` | 300 | Asset audit is chunked across frames so a big scene does not stall the main thread. |
| `audio_scan_nodes_per_frame` | 400 | Audio state refresh is chunked across frames (snapshot state never scans the tree synchronously); `audio.sample_age_ms` records cache age. |
| `GARDEN_DIAG_SNAPSHOT_KEY` (env) | F10 | Overrides the manual snapshot key name for QA automation (synthetic F-key injection is unreliable on some desktops). |
| `snapshot_max_edge` | 2560 | Longest edge of saved snapshots. When the window frame is bigger, the frame is drawn into a small SubViewport and only that image is read back (no full-resolution GPU-to-CPU copy); 0 = full window resolution via direct readback. |

## Host API for engine hooks

Call these from the G.A.R.D.E.N adapter (all are safe no-ops for slots that do not exist yet):

| Call | Purpose |
| --- | --- |
| `log_timing(name, ms, extra)` / `begin_timing()` + `end_timing(name, start)` | Shader warmup, cell loads, save loads, any timed transition. |
| `log_cell_enter(cell, load_ms, extra)` / `log_cell_exit(cell)` | Explicit cell transitions; auto-detected from `current_cell` meta too. |
| `log_streaming({backlog, hlod_misses, texture_misses, ...})` | Streaming queue / cache samples. |
| `log_script_call(name, ms, extra)` | Slow Papyrus/GDScript call timings. |
| `log_quest_stage(quest, stage)`, `log_location(name)`, `log_save(name)`, `log_load(name)`, `log_player_state(state, extra)` | Game-state breadcrumbs. |
| `log_network_stats({bytes_sent, bytes_received, loss_pct, jitter_ms, rtt_ms, peers, ...})` | In-game session network stats. |
| `probe_plugins(path)` / `record_plugins(plugins, source)` | Load order from plugins.txt or from the game's loader. |
| `run_asset_audit()` | Chunked mesh/audio integrity scan (also runs on manual snapshots); result arrives asynchronously in `assets.jsonl` and `ASSET AUDIT` with `nodes_scanned`/`scan_ms`. |

## Running the tests

```
tests/run_tests.sh                 # headless suite + windowed smoke test if a display exists
tests/run_tests.sh --no-visual     # headless suite only
```

Or manually:

```
godot --headless --path . --import
GARDEN_DIAG_SESSION_ROOT=/tmp/gfr godot --headless --path . res://tests/test_diagnostics.tscn
godot --path . --resolution 480x270 res://tests/screenshot_smoke.tscn
godot --path . --quit-after 1400   # manual demo scene
```

Verified output on Godot 4.8 stable: headless suite 123 passed, 0 failed; windowed smoke test all checks passed (real JPG/PNG snapshots paired with state JSON, real NVIDIA adapter in `system_info.json`, `performance.jsonl` written, full-res and SubViewport downscaled captures checked by dimensions); demo run recorded `NPC_ERROR` for both broken actors, `FRAME_HITCH`, `SNAPSHOT AUTO/EVENT` and a clean `SESSION_END` with exit code 0. Gate check: `GARDEN_DIAGNOSTICS=0` creates no session folder.

Performance pass (GDScript hot-path work): maintenance throttled (engine error drain 10 Hz, dedup expiry + flush trigger 4 Hz, latency poll 4 Hz), watchdog heartbeat reuses the frame clock read, JSON serialization for snapshot state, ring dumps, last-breath markers and the asset audit line runs on the writer thread, asset audit is chunked across frames, event/auto snapshots reuse cached NPC and audio scans (manual stays fresh), warning backtraces are skipped by default, auto snapshots defer on slow frames, and hitch frames during a capture are still logged as `FRAME_HITCH` with `diag_snapshot: true` and counted in `hitch_events_on_snapshot_frames` (they do not trigger further event snapshots). Freeze dumps carry `context: scene_load|runtime`; engine error dedup keys normalise hex ids and numbers; sessions are pruned by `max_sessions` / `max_total_session_mb`; every output carries `schema_version`. Every snapshot event now carries `state_collect_ms`, `image_capture_ms`, `image_wait_ms` (frame waits), `image_read_ms` (readback) and `post_ms`; every `performance.jsonl` sample carries `diag_frame_avg_us` / `diag_frame_max_us` (the autoload's own `_process` cost) and `performance_summary.json` carries `diag_overhead`. Audio counts refresh incrementally (`audio_scan_nodes_per_frame`, `audio.sample_age_ms`) and event JSON is serialized on the writer thread. See `TEST-RESULTS.md` for the in-game measurements.

Live Garden Engine playtest (beta.5 runtime launched from the Linux launcher, fullscreen 4K, RTX 4070, 439 s session: prewar scene, intro skipped, ~3.3 min of scripted walking, window closed mid-session): diagnostics captured the full session with zero script errors - 4 `ENGINE_WARN` groups from the game's C# warnings, 11 `MAIN_THREAD_FREEZE` dumps (3-4 s stalls while the prewar scene loaded, plus one 24 s stall), `PERF` frame hitches, 6 auto and 69 event snapshots (all 2560x1440 JPGs, avg 203 KB), 60 ping samples (all OK, 20-38 ms), audio state, and `clean_exit: true` after a window-close quit. That run exposed delta-clamped timings, event snapshot storms and repeated watchdog freeze dumps, all fixed and covered by tests. It also showed the manual snapshot key never firing; later probing proved the automation tool's synthetic F10 arrives in Godot as Ctrl on this desktop (xdotool and raw XTEST both), so the game was not shown to consume F10. The input path was still hardened (`_input` handled before game scripts via root child ordering) and `GARDEN_DIAG_SNAPSHOT_KEY` was added for QA injection.

Warm-cache comparison (after several runs had populated the 1.9 GB Vulkan pipeline cache): a 300 s scripted baseline walk with the autoload removed ran near real-time (game scene timer advanced 296.5 s of 300 s wall) with only 4 main-thread stalls over 100 ms (mean 453 ms, max 798 ms). The earlier large cold-run gap (mean 422 ms vs 198 ms, stalls over 250 ms 849 vs 40) was therefore dominated by first-run shader/pipeline compilation, not by the diagnostics. A fixed-build diagnostics run (ad743aa) was started warm and interrupted mid-walk: 406 s session, `clean_exit: true`, 39 auto + 12 event snapshots, 2 freeze dumps, 12 stalls over 100 ms in the partial walk window (~3.8 min) vs 4 in the 5 min baseline. That points at snapshot capture cost (auto every 10 s in that build; 20 s now) as the main remaining diagnostics cost; the performance pass above targets it. A complete warm 5 min A/B of the optimised build was not run; instead a warm 300 s follow-up was run on the fixed build: snapshot state collection dropped from 9.51 ms avg / 32.47 ms max to 0.23 ms avg / 0.47 ms max, and `diag_overhead` max per frame dropped from 32,541 us to 824 us (avg 28.8 us). That run hit a slower game load (scene timer 44.2 at walk start vs 121.7, a 44 s game stall, 7 freeze dumps) which dominated its walk stalls; full tables in `TEST-RESULTS.md`.

Garden Engine run (Godot 4.9 dev fork, installed runtime, autoload added to the C# game project): headless 300-frame run and windowed 1200-frame run (1152x648 window, display scale 2.0, RTX 4070). Windowed session captured `ENGINE_WARN` through the native Logger hook, `PERF FRAME_HITCH`, auto and event snapshots downscaled to 2560x1440 through the SubViewport path, performance summary (1199 frames, avg 117.5 FPS, 1% low 71.4, worst frame 63.9 ms, 2 hitches over 50 ms, peak 831 MB RAM / 1122 MB VRAM), ping 30.2 ms, `clean_exit: true` and exit code 0, with no GDScript errors from the diagnostics scripts.

## Proposed: Diagnostics mode (launcher)

The intended use is a **Diagnostics mode** switch in the GARDEN launcher. Off by default; when checked, the launcher starts the game with `GARDEN_DIAGNOSTICS=1` and the game writes one zip-able session folder. Everything is local and automatic upload is explicitly out of scope: next to the Diagnostics switch the launcher concept has a **"Send diagnostics to developers"** button that the user presses to send the latest session (see the proposal doc). Full proposal: `docs/diagnostics-mode-proposal.md`. Launcher UI is not built yet; the engine side is implemented and tested here.

### List of loggings

| Stream | File | Cadence | What is recorded |
| --- | --- | --- | --- |
| Session lifecycle | `events.jsonl`, `session.log` | start / end | engine version, project, config, session path, duration, frames, freeze dump count |
| PC specs | `system_info.json` | once | OS/distro/arch/locale/timezone, CPU model + cores, RAM total/free/available, GPU adapter/vendor/API/rendering method+driver, display and window size, engine version |
| Engine errors and warnings | `events.jsonl`, `session.log` | live | `push_error`, `push_warning`, GDScript runtime errors, shader warnings, C++ `ERR_PRINT`; location, message, backtraces; 5 s dedup with `suppressed_count` summary |
| FPS performance | `performance.jsonl` | every 5 s | frames, `fps_avg`, `fps_min`, frame time avg/max, hitch count, draw calls, active objects, VRAM, RAM, cell, NPC count, ping ms |
| FPS session summary | `performance_summary.json` + `PERF SESSION_SUMMARY` | at exit | duration, frames, `fps_avg`, `fps_1pct_low`, `fps_min`, frame time avg/p99/worst, hitches over 50/250/1000 ms, ping block |
| Telemetry ring (60 s) | `ring_dumps/*.json` | 1 Hz in RAM, dumped on event/F10/freeze | FPS, frame time, RAM, VRAM, player pos, cell, NPC count/errors, ping |
| Snapshots | `snapshots/*.jpg` or `*.png` + `.json` | auto 20 s, event (backoff 5-40 s), manual F10 | image plus state: perf block, player pos/cell, nearby NPC list and errors, trigger reason |
| NPC anomalies | `npc_errors.jsonl`, `NPC_ERROR` events | every 2 s within 50 m | NaN transform, fell below y = -500, unreachable nav target, null mesh, missing material, no meshes, Papyrus errors; id, form id, distance, position, AI package, nav state |
| Hitches and freezes | `events.jsonl` (`FRAME_HITCH`, `MAIN_THREAD_FREEZE`) | live, watchdog 500 ms | frame over threshold; stall over 3 s with freeze dump written from the watchdog thread |
| Internet latency (opt-in) | `network.jsonl`, `NET LATENCY_HIGH` / `NET LATENCY_FAILED` | every 15 s per target when enabled | TCP connect ms and outcome per target (point at the game server), WARN over 200 ms or on failure, ping in ring/perf/snapshots |
| Load / transition timings | `timings.jsonl`, `PERF SLOW_TIMING` | per event | startup to first frame (auto), cell loads, shader warmup, saves, host-timed transitions with ms and extras; WARN over 2 s |
| Mods and settings | `system_info.json` (`mods`, `settings`, `audio`, `gpu.driver_info`, `display.dpi`, opt-in `cmdline_user_args`), `mods.json`, `SYSTEM MOD_LIST` | once per launch / on probe | plugins.txt path, hash, ordered plugin list; max FPS, vsync, window mode, physics ticks, AA/scaling/lighting settings; audio driver, mix rate, latency, buses; GPU driver info; DPI; optional user CLI args |
| Last-breath marker | `last_known_state.json` | every 2 s, on freeze, at exit | uptime, frame, FPS, frame time, cell, position, last event, last input, NPC and ping state, `clean_exit` flag; watchdog freeze adds `frozen`, `freeze_ms`, `freeze_dump` |
| Memory growth and alerts | `performance.jsonl` extras, `PERF MEMORY_HIGH` | per perf sample | static memory MB, peak RAM/VRAM, per-interval 1% low and frame-time p99; WARN when RAM/VRAM crosses configured thresholds (peak also in summary) |
| Cell / streaming / scripts | `CELL CELL_ENTER` / `CELL_EXIT` events, `streaming.jsonl`, `scripts.jsonl`, `SCRIPT SLOW_CALL` | cell change, 1 Hz auto; host-driven | cell name, load_ms, time in cell; streaming backlog and HLOD/texture/material misses; script call name + ms, WARN over 50 ms |
| Repro breadcrumbs | snapshot state `recent_input`, `last_known_state.json` `last_input`, `markers.jsonl`, `GAME` events | live / host-driven | last 32 key and mouse/pad button presses (no text entry); quest stages, locations, saves, loads, player state (death, respawn...) |
| Asset / audio / network session | `assets.jsonl`, `ASSET AUDIT`, snapshot state `audio`, `network_session.jsonl` | manual snapshots, host-driven | null meshes and missing materials with node paths, audio player/playing/missing-stream counts, audio config; network bytes, packets, loss %, jitter, RTT, peers per sample |

## Platform notes (Windows, Linux, other setups and resolutions)

- Everything uses platform-neutral Godot APIs (FileAccess/DirAccess, DisplayServer, OS, StreamPeerTCP, Thread). No shell calls, no platform-specific binaries.
- **Paths**: `session_root` and `GARDEN_DIAG_SESSION_ROOT` are normalised (`\` to `/`, quotes stripped, trailing separators removed, drive roots and `user://` preserved). On Windows the default resolves to `%APPDATA%\Godot\app_userdata\<project>\diagnostic_logs\` or wherever the launcher points `GARDEN_DIAG_SESSION_ROOT`.
- **Atomic marker writes**: temp file + rename; if Windows refuses the rename (existing/locked target), the target is removed and the rename retried once, then a direct write is used. Temp files are cleaned up.
- **plugins.txt lookup**: explicit path, then `GARDEN_PLUGINS_TXT`, then platform candidates: Windows `%LOCALAPPDATA%\Fallout4\plugins.txt` and `%USERPROFILE%\Documents\My Games\Fallout4\plugins.txt`; Linux Garden Engine data root `~/.local/share/Fallout4/plugins.txt`, the Steam Proton `compatdata/377160` path and `STEAM_COMPAT_DATA_PATH`; then `user://plugins.txt`. UTF-8 BOM and CRLF line endings are handled.
- **Displays**: `system_info.json.display` records server, monitor count, current monitor, monitor size, window size, DPI, refresh rate (0.0 when the OS does not report it) and scale (when the OS reports it), so multi-monitor and high-DPI setups are identifiable.
- **Resolutions / 4K**: `snapshot_max_edge` defaults to 2560. When the rendered frame is larger, the frame is drawn into a small SubViewport and only the capped image is read back, so 4K and high-DPI windows do not pay a full-resolution GPU-to-CPU copy on the main thread. Verified live in Garden Engine running fullscreen 4K (3840x2160): auto and event snapshots were written at 2560x1440. Set 0 for full-resolution snapshots.
- **Wall-clock timing**: frame time, FPS, hitches and all telemetry timers use `Time.get_ticks_usec()` wall time, not the `_process` delta argument. Garden Engine clamps `_process` delta to about 66.7 ms under heavy stalls, which made delta-based FPS read about 40 FPS while the game actually delivered 6 FPS and 3 s stalls. With wall-clock timing the same session reports the real numbers.
- **Snapshot key**: the manual snapshot action is checked in `_input`, and the autoload moves itself to the end of the scene tree root on its first frame so its input callback runs before game scripts that consume keys (Godot delivers input in reverse child order). `GARDEN_DIAG_SNAPSHOT_KEY=<key name>` overrides the default F10 binding for QA automation.
- **Scene fallback**: every snapshot, ring entry, perf sample and last-breath marker carries a `scene` field (the current scene file path) so a session still has location context when the host does not set the `current_cell` meta.
- **Verified on**: Linux (Nobara, Godot 4.8, Vulkan, RTX 4070) and inside Garden Engine (Godot 4.9 dev fork, installed runtime, C# project): headless 300-frame run and windowed 1200-frame run both wrote complete sessions. The Windows code paths (path normalisation, plugins.txt candidates, rename fallback, BOM/CRLF parsing) are implemented and unit-tested in platform-neutral form, but the project has not been run on a Windows machine yet. Godot 4.5-4.7 are untested; the `Logger` hook signature was verified on 4.8 and 4.9.
- **Benchmark honesty**: the 0.5-1 % average FPS impact is a model built from measured self-cost and snapshot readback times, not a completed warm A/B. `BENCHMARKS.md` lists what was measured, what is estimated, and what would settle it.
- **Test evidence**: 123 headless checks + windowed smoke test verify schema, behaviour, threading and fallbacks; the in-game runs in `TEST-RESULTS.md` are the real-world evidence. No CI pipeline is configured in this repo.
- **Retention**: defaults keep at most 5 sessions / 256 MB under `session_root`; older `session_*` folders are pruned at startup.
- **Network**: the latency probe is off by default. When enabled it opens outbound TCP connections to the configured targets, nothing else does network I/O.

## Privacy

There is no auto-upload or crash reporting in this repo; everything is written locally under `session_root`. What a session folder contains (and would expose if shared):

- `system_info.json`: OS, CPU model/cores, RAM, GPU adapter/vendor/driver, display settings, project settings, audio driver, mod list/plugins.txt path, command-line engine args. User CLI args are **excluded by default** (`collect_cmdline_user_args = false`); user name/hostname/MAC/public IP are not collected.
- Snapshots and events: absolute scene/node paths, player position and cell, nearby actor ids/positions, input breadcrumbs (key/button names only, no typed text), quest/location/save breadcrumbs, local file paths of session outputs.
- Log text can include file paths from engine warnings, which may contain a home directory or user name.

Before sending a session to anyone, remove or redact locally identifying paths. The "send to developers" button belongs to the launcher, which should preview the file list and redact home paths/user names before upload; that flow is not part of this repo.

## Notes and limits

- Headless runs have no viewport image: snapshots write state JSON with `image_error` and skip the image. Use a real display for screenshots.
- The NPC radius filter uses horizontal (XZ) distance on purpose: an actor at y = -600 must still be inside the radius so `FELL_THROUGH_WORLD` is reported.
- `FRAME_HITCH` has its own dedup key, so a burst of long frames becomes one entry plus a summary.
- The reporter does not patch engine C++ and does not need any external service. See `docs/design.md` for the optional C++ error-handler hook and SQLite/Sentry notes.
