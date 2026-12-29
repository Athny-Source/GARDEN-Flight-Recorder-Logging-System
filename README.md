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
| `demo/` | Manual demo scene: fake player, healthy actor and two broken actors, F10 support. |
| `tests/test_diagnostics.gd` | 39-check headless acceptance suite (session start, dedup, ring, snapshots, NPC audit, hitch, freeze, shutdown). |
| `tests/screenshot_smoke.gd` | Windowed smoke test: real JPG and PNG files plus paired state JSON. |
| `tests/run_tests.sh` | Runs import, headless suite, and the windowed smoke test when a display exists. |
| `docs/design.md` | Architecture, threading model, data schemas, integration checklist, acceptance matrix, limits. |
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
events.jsonl        # every structured event, one JSON object per line
session.log         # same events, human-readable
npc_errors.jsonl    # actor anomaly records
ring_dumps/         # dump_NNNN_HHMMSS.json (event/manual), freeze_NNNN_HHMMSS.json (watchdog)
snapshots/          # auto_*.jpg/.json, event_*.jpg/.json, manual_*.png/.json
```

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

Verified output on Godot 4.8 stable: headless suite 39 passed, 0 failed; windowed smoke test all checks passed (real 5600-byte JPGs and a 5400-byte PNG paired with state JSON); demo run recorded `NPC_ERROR` for both broken actors, `FRAME_HITCH`, `SNAPSHOT AUTO/EVENT` and a clean `SESSION_END` with exit code 0.

## Notes and limits

- Headless runs have no viewport image: snapshots write state JSON with `image_error` and skip the image. Use a real display for screenshots.
- The NPC radius filter uses horizontal (XZ) distance on purpose: an actor at y = -600 must still be inside the radius so `FELL_THROUGH_WORLD` is reported.
- `FRAME_HITCH` has its own dedup key, so a burst of long frames becomes one entry plus a summary.
- The reporter does not patch engine C++ and does not need any external service. See `docs/design.md` for the optional C++ error-handler hook and SQLite/Sentry notes.
