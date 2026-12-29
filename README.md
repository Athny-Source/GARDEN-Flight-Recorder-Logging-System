# G.A.R.D.E.N: Flight Recorder & Logging System

Always-on, low-overhead diagnostic logging and flight-recorder system for **Garden Engine** (Godot 4.5+ fork running Fallout 4). It starts with the game, captures engine, script and NPC anomalies without stalling frames, takes periodic and event-triggered screenshots, dumps a 60-second telemetry ring on demand or on freeze, and answers F10 with a lossless snapshot.

Status: implemented and verified with the headless acceptance suite and a windowed screenshot smoke test on Godot 4.8 stable (Linux, Vulkan). Written against the Godot 4.5+ `Logger` API, so it runs on the Garden Engine fork without a C++ rebuild.

## What it does

| Feature | Summary |
| --- | --- |
| Native `Logger` hook | Intercepts `push_error()`, `push_warning()`, GDScript runtime errors, shader warnings and C++ `ERR_PRINT` through `OS.add_logger()`. |
| Deduplication | Identical events (file, line, message) log once immediately, then are suppressed for 5 s and reported as one summary carrying `suppressed_count`. |
| Buffered background I/O | One writer thread owns all image encoding and file writes. Lines flush at 32 KB or 2 s; `ERROR`/`CRITICAL` force an immediate flush. |
| 60-second ring buffer | One compact telemetry entry per second in RAM (FPS, frame time, VRAM, RAM, player position, cell, nearby NPC counts). Dumped on errors, hitches, F10 and freezes. |
| Snapshots | Auto JPG every 10 s; event JPG + ring dump on new engine error, frame hitch over 50 ms or NPC audit failure (max one per 5 s); manual lossless PNG + ring dump on F10. Each pairs with a state JSON. |
| Nearby NPC audit | Scans actors in the `npcs` group every 2 s within 50 m of the player: NaN transforms, fell through the world, unreachable navigation targets, null meshes, missing materials, Papyrus error metadata. |
| Freeze watchdog | Separate thread watching the main-thread heartbeat. A stall over 3 s writes `MAIN_THREAD_FREEZE` plus the ring buffer dump straight to disk. |
| PC specs | Once per launch: OS/distro/arch/locale/timezone, CPU model and cores, RAM total/free/available, GPU adapter/vendor/API/rendering driver, display and window size, engine version. Written to `system_info.json` and embedded in `SESSION_START`. |
| FPS performance logging | `performance.jsonl` sample every 5 s (avg/min FPS, frame time avg/max, hitches, draw calls, objects, VRAM, RAM, cell, ping). End-of-session `performance_summary.json` with avg FPS, 1% low, min FPS, frame-time p99/worst, and 50/250/1000 ms hitch counts. |
| Internet latency probe | Background thread measuring TCP connect time every 15 s to configurable targets (defaults Cloudflare 1.1.1.1:53 and Google 8.8.8.8:53). `network.jsonl`, WARN on failure or over 200 ms, latest ms in ring, perf samples and snapshots. |
| Diagnostics mode gate | Off unless `GARDEN_DIAGNOSTICS=1` (launcher), `--garden-diagnostics` or the build default enables it. See `docs/diagnostics-mode-proposal.md`. |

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
| `tests/test_diagnostics.gd` | 60-check headless acceptance suite (session start, system info, dedup, ring, snapshots, performance, latency, NPC audit, hitch, freeze, shutdown). |
| `tests/screenshot_smoke.gd` | Windowed smoke test: real JPG and PNG files plus paired state JSON, real GPU adapter, performance sample. |
| `tests/run_tests.sh` | Runs import, headless suite, and the windowed smoke test when a display exists. |
| `docs/design.md` | Architecture, threading model, data schemas, integration checklist, acceptance matrix, limits. |
| `docs/diagnostics-mode-proposal.md` | Launcher Diagnostics Mode proposal and full list of what gets logged. |
| `project.godot` | Minimal Godot 4.5+ project wiring the autoload, input defaults and call-stack tracking. |

## Quick start (Garden Engine integration)

1. Copy `systems/diagnostics/` into the game's `res://systems/diagnostics/`.
2. Register the autoload: Project Settings -> Globals -> Autoload -> `GardenDiagnostics` = `res://systems/diagnostics/garden_diagnostics.gd`.
3. Enable `debug/settings/gdscript/always_track_call_stacks = true` (already set in this repo's `project.godot`) so release builds keep stack traces.
4. Put the player controller in the `player` group and every spawned Fallout 4 actor in the `npcs` group.
5. On spawn, set actor metadata: `form_id`, `editor_id`, `current_ai_package`. When the Papyrus VM or AI runner raises on an actor, append the string to `papyrus_errors`.
6. Optional: set `get_tree().root.set_meta("current_cell", "<cell name>")` so snapshots and telemetry record the cell.
7. The `diag_snapshot` action (F10) is added to the InputMap automatically if missing.

Logs land in `user://diagnostic_logs/session_YYYY-MM-DD_HH-MM-SS/`.

```
system_info.json          # PC specs snapshot (OS, CPU, RAM, GPU, display, engine)
events.jsonl              # every structured event, one JSON object per line
session.log               # same events, human-readable
performance.jsonl         # FPS sample per perf_sample_interval (5 s)
performance_summary.json  # end-of-session FPS stats, 1% low, hitch counts, ping block
network.jsonl             # latency probe results (TCP connect ms per target)
npc_errors.jsonl          # actor anomaly records
ring_dumps/               # dump_NNNN_HHMMSS.json (event/manual), freeze_NNNN_HHMMSS.json (watchdog)
snapshots/                # auto_*.jpg/.json, event_*.jpg/.json, manual_*.png/.json
```

Diagnostics mode gating: the autoload runs when `GARDEN_DIAGNOSTICS` is `1` (or unset with `default_enabled = true`). Set `GARDEN_DIAGNOSTICS=0` to disable; a Garden Engine build sets `default_enabled = false` so only the launcher switch enables it. See `docs/diagnostics-mode-proposal.md`.

## Configuration

All knobs are exported on the `GardenDiagnostics` node (editable in the inspector or from script):

| Setting | Default | Meaning |
| --- | --- | --- |
| `session_root` | `user://diagnostic_logs` | Parent folder of timestamped sessions. `GARDEN_DIAG_SESSION_ROOT` env var overrides it. |
| `auto_screenshot_interval` | 10.0 | Seconds between periodic snapshots. |
| `use_jpg_for_auto` | true | JPG (0.85) for auto and event snapshots; false uses PNG. Manual is always PNG. |
| `npc_scan_interval` / `npc_scan_radius` | 2.0 / 50.0 | NPC audit cadence and radius (horizontal meters). |
| `ring_interval` / `ring_capacity` | 1.0 / 60 | Telemetry ring sampling and length. |
| `dedup_window` | 5.0 | Suppression window for identical events. |
| `flush_bytes` / `flush_interval` | 32768 / 2.0 | Buffered write thresholds. |
| `frame_hitch_ms` | 50.0 | Frame time that counts as a hitch. |
| `event_snapshot_cooldown` | 5.0 | Minimum seconds between event-triggered snapshots. |
| `freeze_threshold_ms` / `watchdog_poll_ms` | 3000 / 500 | Freeze watchdog thresholds. |
| `enable_engine_logger` / `enable_watchdog` | true | Kill switches. |
| `default_enabled` | true | Build default for Diagnostics mode when no env var or CLI flag says otherwise (set false in the engine build). |
| `perf_sample_interval` | 5.0 | Seconds between `performance.jsonl` samples. |
| `enable_latency_probe` | true | Start the internet latency probe. |
| `latency_interval` / `latency_timeout_ms` | 15.0 / 1500 | Probe cadence and per-target connect timeout. |
| `latency_warn_ms` / `latency_alert_cooldown` | 200.0 / 60.0 | High-latency threshold and alert cooldown. |
| `latency_targets` | Cloudflare 1.1.1.1:53, Google 8.8.8.8:53 | List of `{label, host, port}` targets; point at the game server if preferred. |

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

Verified output on Godot 4.8 stable: headless suite 60 passed, 0 failed; windowed smoke test all checks passed (real 5.6 KB JPGs and a 5.4 KB PNG paired with state JSON, real NVIDIA adapter in `system_info.json`, `performance.jsonl` written); demo run recorded `NPC_ERROR` for both broken actors, `FRAME_HITCH`, `SNAPSHOT AUTO/EVENT` and a clean `SESSION_END` with exit code 0. Gate check: `GARDEN_DIAGNOSTICS=0` creates no session folder.

## Proposed: Diagnostics mode (launcher)

The intended use is a **Diagnostics mode** switch in the GARDEN launcher. Off by default; when checked, the launcher starts the game with `GARDEN_DIAGNOSTICS=1` and the game writes one zip-able session folder. Everything is local, no uploads. Full proposal: `docs/diagnostics-mode-proposal.md`. Launcher UI is not built yet; the engine side is implemented and tested here.

### List of loggings

| Stream | File | Cadence | What is recorded |
| --- | --- | --- | --- |
| Session lifecycle | `events.jsonl`, `session.log` | start / end | engine version, project, config, session path, duration, frames, freeze dump count |
| PC specs | `system_info.json` | once | OS/distro/arch/locale/timezone, CPU model + cores, RAM total/free/available, GPU adapter/vendor/API/rendering method+driver, display and window size, engine version |
| Engine errors and warnings | `events.jsonl`, `session.log` | live | `push_error`, `push_warning`, GDScript runtime errors, shader warnings, C++ `ERR_PRINT`; location, message, backtraces; 5 s dedup with `suppressed_count` summary |
| FPS performance | `performance.jsonl` | every 5 s | frames, `fps_avg`, `fps_min`, frame time avg/max, hitch count, draw calls, active objects, VRAM, RAM, cell, NPC count, ping ms |
| FPS session summary | `performance_summary.json` + `PERF SESSION_SUMMARY` | at exit | duration, frames, `fps_avg`, `fps_1pct_low`, `fps_min`, frame time avg/p99/worst, hitches over 50/250/1000 ms, ping block |
| Telemetry ring (60 s) | `ring_dumps/*.json` | 1 Hz in RAM, dumped on event/F10/freeze | FPS, frame time, RAM, VRAM, player pos, cell, NPC count/errors, ping |
| Snapshots | `snapshots/*.jpg` or `*.png` + `.json` | auto 10 s, event (max 1 per 5 s), manual F10 | image plus state: perf block, player pos/cell, nearby NPC list and errors, trigger reason |
| NPC anomalies | `npc_errors.jsonl`, `NPC_ERROR` events | every 2 s within 50 m | NaN transform, fell below y = -500, unreachable nav target, null mesh, missing material, no meshes, Papyrus errors; id, form id, distance, position, AI package, nav state |
| Hitches and freezes | `events.jsonl` (`FRAME_HITCH`, `MAIN_THREAD_FREEZE`) | live, watchdog 500 ms | frame over threshold; stall over 3 s with freeze dump written from the watchdog thread |
| Internet latency | `network.jsonl`, `NET LATENCY_HIGH` / `NET LATENCY_FAILED` | every 15 s per target | TCP connect ms and outcome per target (defaults Cloudflare/Google DNS; configurable), WARN over 200 ms or on failure, ping in ring/perf/snapshots |

## Notes and limits

- Headless runs have no viewport image: snapshots write state JSON with `image_error` and skip the image. Use a real display for screenshots.
- The NPC radius filter uses horizontal (XZ) distance on purpose: an actor at y = -600 must still be inside the radius so `FELL_THROUGH_WORLD` is reported.
- `FRAME_HITCH` has its own dedup key, so a burst of long frames becomes one entry plus a summary.
- The reporter does not patch engine C++ and does not need any external service. See `docs/design.md` for the optional C++ error-handler hook and SQLite/Sentry notes.
