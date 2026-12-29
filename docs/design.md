# G.A.R.D.E.N: Flight Recorder & Logging System - Design

## 1. Objective

An always-on, low-overhead diagnostic logging and flight-recorder layer for Garden Engine (Godot 4.5+ fork running Fallout 4). It starts with the game, captures engine, script and NPC anomalies without frame-time stutters, takes periodic and event-triggered screenshots, keeps a 60-second telemetry ring in RAM, and answers F10 with a lossless snapshot plus ring dump. No engine rebuild is required: the native `Logger` class is the hook.

## 2. Architecture

```
main thread (GardenDiagnostics autoload, _process)        writer thread            watchdog thread
--------------------------------------------------        --------------           ---------------
_watchdog.beat()                                          waits on semaphore       sleeps poll_interval_ms
frame hitch check (> frame_hitch_ms)                      runs posted tasks:       reads heartbeat msec
engine_logger.drain() -> dedup -> events/session.log      - write buffered lines   stalled >= threshold ?
timers: ring push / auto snapshot / NPC audit             - encode JPG/PNG           -> on_freeze once
snapshots: state JSON (sync) + viewport image (post)     - write JSON / dumps         - freeze dump file
writer.flush(threshold | interval | force)                takes file mutex            - MAIN_THREAD_FREEZE
shutdown(): stop watchdog, remove logger, flush, join                                  (append_now, direct)
```

- **Main thread:** lightweight state collection, ring push, snapshot scheduling, `RenderingServer.frame_post_draw` await for the viewport texture. No file I/O, no image encoding.
- **Writer thread** (`DiagnosticWriter`): owns every buffered line write, JSON write and image encode. One worker, one queue, one file mutex.
- **Watchdog thread** (`FreezeWatchdog`): independent `Thread`, never touches the scene tree. On freeze it serializes the ring and writes files directly under the same file mutex (`write_text_now`, `append_now`), because the main thread and possibly the writer are stalled or busy.

Components:

| File | Class | Role |
| --- | --- | --- |
| `garden_diagnostics.gd` | autoload (no class_name) | Orchestration, config, timers, snapshots, NPC audit, telemetry, freeze callback, shutdown. |
| `garden_engine_logger.gd` | `GardenEngineLogger` | `extends Logger`. `_log_error` queues normalized entries under a mutex; `drain()` on main. |
| `diagnostic_writer.gd` | `DiagnosticWriter` | Buffers, flush thresholds, worker thread, direct watchdog writes, JPG/PNG encoding. |
| `error_deduplicator.gd` | `ErrorDeduplicator` | Per-key time windows, `suppressed_count` summaries. |
| `telemetry_ring_buffer.gd` | `TelemetryRingBuffer` | Mutex-protected ring of dictionaries, capacity 60. |
| `freeze_watchdog.gd` | `FreezeWatchdog` | Heartbeat watchdog thread and one-shot freeze callback. |
| `npc_auditor.gd` | `NpcAuditor` | Static `inspect()` and `scan()` over the `npcs` group. |

## 3. Session directory

```
user://diagnostic_logs/session_YYYY-MM-DD_HH-MM-SS/     (suffix _2, _3 on collision)
├── events.jsonl          machine-readable event stream, one JSON object per line
├── session.log           human-readable mirror, one formatted line per event
├── npc_errors.jsonl      dedicated actor anomaly stream (created on first record)
├── ring_dumps/
│   ├── dump_0001_143105.json     event or manual ring dump (60 entries)
│   └── freeze_0001_143110.json   watchdog freeze dump
└── snapshots/
    ├── auto_0001_143015.jpg  + auto_0001_143015.json
    ├── event_0002_143105.jpg + event_0002_143105.json
    └── manual_0003_143200.png + manual_0003_143200.json
```

`GARDEN_DIAG_SESSION_ROOT` overrides `session_root` for tests and CI.

## 4. Event model and schemas

### events.jsonl

Every event is produced by `_make_event(category, code, payload, level)`:

```json
{"ts":"2026-12-29T14:31:05","frame":18420,"level":"ERROR","cat":"ENGINE_ERR","code":"SCRIPT_ERROR","data":{"loc":"res://scripts/npc_ai.gd:142 (_update_package)","msg":"Invalid get index 'target_pos' (on base: 'Nil')","stack":["GDScript backtrace (most recent call first): ..."],"suppressed_count":0}}
```

Categories and levels in use:

| cat | level | code | source |
| --- | --- | --- | --- |
| `SYSTEM` | INFO | `SESSION_START`, `SESSION_END` | autoload |
| `SYSTEM` | CRITICAL | `MAIN_THREAD_FREEZE` | watchdog thread |
| `ENGINE_ERR` | ERROR | `ERROR`, `SCRIPT_ERROR` | Logger type 0 / 2 |
| `ENGINE_WARN` | WARN | `WARNING`, `SHADER_ERROR` | Logger type 1 / 3 |
| `PERF` | WARN | `FRAME_HITCH` | `_process` delta over `frame_hitch_ms` |
| `NPC_ERROR` | ERROR | `<editor_id>` | NPC audit |
| `SNAPSHOT` | INFO | `AUTO`, `EVENT`, `MANUAL` | `trigger_snapshot` |

Deduplicated repeats produce a summary entry with the same `cat`, `code` and `level` and a `data` block that carries `suppressed_count` and `"summary": true` (no `stack`).

`session.log` line format:

```
[2026-12-29T14:31:05] [F:18420] [ERROR] [ENGINE_ERR] SCRIPT_ERROR | {"loc":"...","msg":"...","stack":[...],"suppressed_count":0}
```

### snapshots/<name>.json

```json
{
  "timestamp": "2026-12-29T14:31:05",
  "trigger": "manual",
  "reason": "unit test",
  "screenshot": "user://diagnostic_logs/session_.../snapshots/manual_0003_143200.png",
  "performance": {
    "fps": 58,
    "frame_time_ms": 17.24,
    "memory_static_mb": 1420.5,
    "vram_mb": 2810.2,
    "draw_calls": 1840,
    "active_objects": 42150
  },
  "player": {"position": [12.4, 1.8, -44.2], "cell": "Vault111Int"},
  "nearby_npcs": [
    {
      "editor_id": "Codsworth",
      "form_id": "0x0001CA7D",
      "distance_m": 4.12,
      "position": [15.1, 1.8, -41.0],
      "ai_package": "SandboxVault111",
      "nav_state": "MOVING",
      "errors": []
    }
  ]
}
```

`reason` is present when the snapshot came from an event trigger. In headless mode `image_error` is set and no image file is written.

### ring_dumps and freeze dumps

```json
{"timestamp":"2026-12-29T14:31:05","trigger":"freeze","freeze_ms":3042,"entries":[{"ts":"...","frame":18420,"fps":58.0,"frame_time_ms":17.24,"ram_mb":1420.0,"vram_mb":2810.0,"pos":[12.4,1.8,-44.2],"cell":"Vault111Int","npc_count":4,"npc_errors":1}]}
```

A telemetry entry is pushed every `ring_interval` (1 s) with: `ts`, `frame`, `fps`, `frame_time_ms`, `ram_mb`, `vram_mb`, `pos`, `cell`, `npc_count`, `npc_errors`. `events.jsonl` freezes carry `data.freeze_ms`, `data.threshold_ms`, `data.ring_dump`, `data.ring_entries`, `data.last_entry`.

## 5. Deduplication (`ErrorDeduplicator`)

Key: engine errors use `file:line|msg` (the Logger fills file/line for runtime errors and uses the pushed message for `push_error`), NPC errors use `NPC|<editor_id>|<errors joined>`, frame hitches use the constant key `FRAME_HITCH`.

- First occurrence inside a window is emitted immediately with `suppressed_count: 0`.
- Repeats within `dedup_window` (5 s) increment a counter and are dropped.
- When the window expires, one summary is emitted with `suppressed_count` = dropped count (on the next occurrence or from `flush_expired` on the next tick).
- The key table is capped (`max_keys` 1024) so a runaway generator of unique messages cannot grow memory without bound.

## 6. Buffered writer (`DiagnosticWriter`)

- `append(stream, line)` is main-thread only and touches RAM.
- `flush(force, now_ms, flush_bytes, interval_ms)` swaps the per-stream buffers under a mutex and posts one task that appends the swapped lines to disk with `FileAccess`.
- Triggers: 32 KB buffered, 2 s elapsed, or `force` (`ERROR`/`CRITICAL` events and shutdown).
- Images and whole files (`post_image`, `post_text`) are posted as tasks: encoding and writing happen on the worker thread.
- Watchdog direct writes (`append_now`, `write_text_now`) and worker writes share `_file_mutex`, so a freeze dump cannot interleave with a normal flush. The watchdog does not use the buffer queue because the main thread is frozen.
- If the writer is not running (not started or already shut down), `post` and `flush` run inline so code paths stay safe in tests.
- `write_errors` counts failed opens/saves; the writer never calls `push_error` itself (that would recurse through the logger).

## 7. Snapshots

| Tag | Trigger | Image | Ring dump | State JSON |
| --- | --- | --- | --- | --- |
| `auto` | every `auto_screenshot_interval` (10 s) | JPG 0.85 (`use_jpg_for_auto`) | no | yes |
| `event` | new unique engine error, frame hitch, NPC audit failure; cooldown `event_snapshot_cooldown` (5 s) | JPG 0.85 | yes | yes |
| `manual` | F10 (`diag_snapshot`) or `trigger_snapshot("manual", true)` | lossless PNG | yes | yes |

Flow: state JSON is collected synchronously (performance monitors, player position, cell, fresh NPC scan), then the coroutine awaits `RenderingServer.frame_post_draw`, grabs `get_viewport().get_texture().get_image()`, posts the image task, posts the state JSON task and logs the `SNAPSHOT` event. In headless mode the await is skipped, `image_error` is recorded in the state JSON and the event payload, and no image is written.

## 8. NPC scanner and auditor

`NpcAuditor.scan(tree, player_pos, radius)` walks the `npcs` group and filters on horizontal (XZ) distance. Horizontal filtering is deliberate: an actor that fell to y = -600 is still "nearby" in the world and must reach `inspect()` so `FELL_THROUGH_WORLD` can fire. `inspect()` checks:

1. `global_position` finite (`INVALID_TRANSFORM_NAN_OR_INF`), otherwise `y < -500` (`FELL_THROUGH_WORLD`).
2. `NavigationAgent3D` child: `NAV_TARGET_UNREACHABLE` when a valid navigation map exists and the target is unreachable; `nav_state` is `MOVING`, `FINISHED` or `NONE`.
3. Descendant `MeshInstance3D` nodes: `NULL_MESH_ON_<name>`, `MISSING_MATERIAL_ON_<name>` when `get_active_material(0)` is null; `NO_RENDERABLE_MESHES` when there are none.
4. Metadata `papyrus_errors` array entries become `PAPYRUS: <text>`; `editor_id`, `form_id` and `current_ai_package` are read with safe defaults.

Every audit tick records `npc_count` and `npc_errors` for telemetry. Actors with errors are appended to `npc_errors.jsonl`, logged as `NPC_ERROR` events (deduplicated per actor and error set), and trigger an event snapshot (cooldown applies).

## 9. Freeze watchdog

`FreezeWatchdog` sleeps `poll_interval_ms` (500 ms), reads the heartbeat set by `GardenDiagnostics._process` every frame, and fires `on_freeze(stalled_ms)` once when `now - heartbeat >= freeze_threshold_ms` (3000 ms). The flag resets when the heartbeat is fresh again, so a second freeze fires again.

`_on_main_thread_freeze` runs on the watchdog thread and only uses thread-safe pieces: `ring.snapshot()`, `JSON.stringify`, `writer.write_text_now`, `writer.append_now`. It writes `ring_dumps/freeze_NNNN_HHMMSS.json`, appends the `MAIN_THREAD_FREEZE` CRITICAL event to `events.jsonl` and a matching line to `session.log`, and uses the last ring entry's frame number because the scene tree must not be touched.

## 10. Shutdown order

`_exit_tree()` calls `shutdown()` (idempotent):

1. Stop the watchdog and join its thread (prevents a freeze dump during teardown).
2. `OS.remove_logger(engine_logger)`, then drain any last queued errors into the logs; drop the logger reference.
3. Append `SESSION_END` (duration, frames, freeze dump count).
4. Force-flush the writer, mark it stopping, wake it, and join the worker thread. All queued tasks complete first.

## 11. Integration checklist for Garden Engine

1. Copy `systems/diagnostics/` into the project.
2. Add the autoload `GardenDiagnostics` -> `res://systems/diagnostics/garden_diagnostics.gd`.
3. Set `debug/settings/gdscript/always_track_call_stacks = true` in `project.godot`.
4. Put the player node in group `player`; put every spawned FO4 actor in group `npcs`.
5. When the ESM/ESP loader spawns an actor set metadata `form_id`, `editor_id`, `current_ai_package`, and append Papyrus/AI exception strings to `papyrus_errors`.
6. Optionally set `get_tree().root.set_meta("current_cell", "<cell>")`.
7. F10 works out of the box: the `diag_snapshot` action is created with a KEY_F10 event if the InputMap lacks it.

Optional C++ hook for hard crashes (only if the fork wants it): in `main/main.cpp` register an error handler via `add_error_handler(&eh)` that forwards file, line, function and the error string into the active `session.log` and flushes immediately. This repo does not need it: the `Logger` script hook covers errors that reach the scripting layer.

Optional external telemetry: Sentry Godot SDK 2.4+ can sit alongside this system for minidumps and traces. The design intentionally keeps zero network dependencies.

Optional SQLite (WAL) extension: if 2+ hour sessions make JSONL awkward, add a worker that mirrors `events.jsonl` rows and snapshot paths into a WAL-mode SQLite DB for live queries. Not implemented here; the event stream is already line-oriented JSON for trivial offline loading.

## 12. Acceptance criteria matrix

| Criterion | Where verified |
| --- | --- |
| Launch creates a timestamped session folder and logs `SESSION_START` with GPU, OS, engine version | `test_session_start` (headless); demo run |
| Periodic JPG + paired JSON every X seconds with low main-thread cost | `test_snapshots_headless` (JSON), `screenshot_smoke` (real JPG + PNG files, magic bytes, sizes), async writer by design |
| F10 saves lossless PNG + state dump + 60-second ring dump | `test_snapshots_headless` and `test_hitch_and_freeze` (manual JSON, reason, ring dump file, headless image_error); `screenshot_smoke` for real PNG; F10 binding in `_setup_default_keybind` |
| `push_error()` loop logs once, suppresses 5 s, emits `suppressed_count` summary | `test_deduplication` (25 calls -> 1 entry + summary with `suppressed_count: 24`, session.log has 2 lines) |
| Test NPC with null mesh or `y = -600` triggers `NPC_ERROR` in `npc_errors.jsonl` and an event snapshot | `test_npc_audit` (BrokenBot `NO_RENDERABLE_MESHES`, FellBot `FELL_THROUGH_WORLD`, GoodBot clean, event snapshot lists 3 NPCs); demo run reproduces both |
| Clean exit removes the `Logger`, joins the watchdog, flushes buffers, writes `SESSION_END`, no crash | `test_shutdown` (39th check group, writer drained, watchdog null, logger null, idempotent) and exit code 0 |

## 13. Verified runs

Environment: Godot 4.8.stable.official.6b1d9928d, Nobara Linux, Vulkan Forward+, RTX 4070.

- `tests/run_tests.sh --no-visual`: 39 passed, 0 failed.
- Windowed `tests/screenshot_smoke.tscn` at 480x270: 5 auto JPGs (5664 bytes each) and one manual PNG (5476 bytes) with correct magic bytes, all paired state JSONs without `image_error`.
- Demo (`demo/demo.tscn`, `--quit-after 1400`): `events.jsonl` contains `SESSION_START`, `FRAME_HITCH`, `NPC_ERROR BrokenBot`, `NPC_ERROR FellBot`, `SNAPSHOT AUTO`, `SNAPSHOT EVENT`, `SESSION_END`; `npc_errors.jsonl` has both broken actors; exit code 0.

## 14. Limits and notes

- Screenshots need a real display; headless snapshots write state JSON with `image_error`.
- `Logger` only exposes `_log_error` in the 4.5+ Godot API used here (`_log_message(String, bool)` has a different signature and is left unimplemented).
- Engine error dedup uses file, line and message. `push_error` and `push_warning` report the engine-side call site, so identical messages from different scripts share one key; runtime script errors report their script file and line and dedup precisely.
- The watchdog is a GDScript thread: a native crash or engine deadlock in the render thread is outside its reach; use the optional C++ hook or minidump tooling for those.
- Frame-hitch detection is based on `_process` delta; the first 5 frames are ignored to skip startup shader warmup noise only partially (a long first warmup frame can still log one hitch, which is desirable evidence).
- Actor metadata names are conventions (`form_id`, `editor_id`, `current_ai_package`, `papyrus_errors`, `current_cell`); adapt them in one place if the game uses different ones.
