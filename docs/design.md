# G.A.R.D.E.N: Flight Recorder & Logging System - Design

## 1. Objective

An always-on diagnostic logging and flight-recorder layer for Garden Engine (Godot 4.5+ fork running Fallout 4). It starts with the game, captures engine, script and NPC anomalies, takes periodic and event-triggered screenshots, keeps a 60-second telemetry ring in RAM, and answers F10 with a lossless snapshot plus ring dump. No engine rebuild is required: the native `Logger` class is the hook. Measured cost is in `BENCHMARKS.md`: autoload `_process` is 29-42 us average (0.8-1.6 ms max); snapshot GPU readback is 20-70 ms each and the overall 0.5-1 % average FPS impact is a model, not a completed warm A/B.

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
| `system_probe.gd` | `SystemProbe` | One-shot PC specs collection (OS, CPU, memory, GPU, display, engine). |
| `performance_tracker.gd` | `PerformanceTracker` | Frame-time accumulator, interval samples, histogram summary. |
| `latency_probe.gd` | `LatencyProbe` | Background TCP-connect latency thread with queued results. |

Diagnostics mode gate: `GardenDiagnostics._ready()` returns early (no logger, no watchdog, no files, `_process` off) unless `_diagnostics_enabled()` is true. Order: `GARDEN_DIAGNOSTICS` env var (`0`/`false`/`off` disable, anything else enables), then `--garden-diagnostics` / `--no-garden-diagnostics` in engine or user args, then `default_enabled` (true in this standalone repo, false in the Garden Engine build so the launcher switch controls it). `is_enabled()` exposes the state.

## 3. Session directory

```
user://diagnostic_logs/session_YYYY-MM-DD_HH-MM-SS/     (suffix _2, _3 on collision)
├── system_info.json      PC specs snapshot (OS, CPU, RAM, GPU, display, engine)
├── events.jsonl          machine-readable event stream, one JSON object per line
├── session.log           human-readable mirror, one formatted line per event
├── performance.jsonl     FPS/performance sample per perf_sample_interval
├── performance_summary.json  end-of-session FPS stats, hitch counts, ping block
├── network.jsonl         latency probe results per target
├── network_session.jsonl in-game network stats samples (host-driven)
├── timings.jsonl         load/transition timings
├── mods.json             active plugin list + plugins.txt hash
├── markers.jsonl         game breadcrumb markers
├── scripts.jsonl         script call timings
├── streaming.jsonl       streaming backlog / cache miss samples
├── assets.jsonl          asset audit results
├── last_known_state.json last-breath marker (atomic rewrite)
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
| `PERF` | WARN | `FRAME_HITCH` | wall-clock frame time over `frame_hitch_ms` |
| `PERF` | INFO | `SESSION_SUMMARY` | end-of-session performance summary |
| `NET` | WARN | `LATENCY_HIGH`, `LATENCY_FAILED` | latency probe result over `latency_warn_ms` or failed, with alert cooldown |
| `PERF` | WARN | `SLOW_TIMING`, `MEMORY_HIGH` | load timing over `slow_load_ms`; RAM/VRAM over the configured thresholds |
| `SCRIPT` | WARN | `SLOW_CALL` | script call at or above `slow_script_ms` |
| `CELL` | INFO | `CELL_ENTER`, `CELL_EXIT` | cell change (auto from root meta or explicit `log_cell_enter`/`log_cell_exit`) |
| `GAME` | INFO | `QUEST_STAGE`, `LOCATION`, `SAVE`, `LOAD`, `PLAYER_STATE` | game breadcrumbs via `mark()` wrappers |
| `ASSET` | INFO / WARN | `AUDIT` | asset audit result (WARN when issues exist) |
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

A telemetry entry is pushed every `ring_interval` (1 s) with: `ts`, `frame`, `fps`, `frame_time_ms`, `ram_mb`, `vram_mb`, `pos`, `cell`, `npc_count`, `npc_errors`, `ping_ms`, `ping_target`. `events.jsonl` freezes carry `data.freeze_ms`, `data.threshold_ms`, `data.ring_dump`, `data.ring_entries`, `data.last_entry`.

### Display info cross-platform

`system_info.json.display` holds `server`, `screen_count`, `current_screen`, `screen_width`/`screen_height` of the current monitor, `window_width`/`window_height`, `dpi`, `refresh_rate` (0.0 when the OS does not report it) and `scale` (1.0 unless `DisplayServer.screen_get_scale` exists). In headless mode the display server is `"headless"` and sizes are 0 or dummy values.

### Cross-platform notes

- `SystemProbe.normalize_dir_path` runs on `session_root` at startup: strips quotes, converts `\` to `/`, removes trailing separators except `user://` and `C:/`, and falls back to `user://diagnostic_logs` when empty.
- `SystemProbe.plugin_candidates()` returns per-platform plugins.txt locations: on Windows `%LOCALAPPDATA%\Fallout4\plugins.txt` then `%USERPROFILE%\Documents\My Games\Fallout4\plugins.txt`; on Linux Garden Engine's data root `~/.local/share/Fallout4/plugins.txt`, the Steam Proton `compatdata/377160` path, then `STEAM_COMPAT_DATA_PATH`; finally `user://plugins.txt`. `probe_plugins` strips a UTF-8 BOM and handles CRLF via `strip_edges` per line.
- `_write_atomic_locked` (last-breath marker, both via the worker and the watchdog) retries a failed rename after removing the target (Windows can refuse to rename over a locked file) and falls back to a direct write.
- Snapshot capture: `snapshot_max_edge` (default 2560; 0 = full) uses a small `SubViewport` mirror when the rendered frame is larger, so only the capped render target is read back; the writer applies the same cap before encoding as a safety net (bilinear, aspect preserved). `display.refresh_rate` reports 0.0 when the OS does not expose it (headless/unknown).

### system_info.json

Collected once in `_ready()` by `SystemProbe.collect(plugins_path)`, written to `system_info.json` and embedded in `SESSION_START.data.system`:

```json
{
  "timestamp": "2026-12-29T06:44:22",
  "engine": {"version": "4.8.stable", "hash": "...", "major": 4, "minor": 8, "patch": 0, "string": "4.8-stable (official)"},
  "project": {"name": "GARDEN Flight Recorder", "version": ""},
  "os": {"name": "Linux", "version": "44", "distribution": "Nobara", "kernel": "", "architecture": "x86_64", "locale": "en_GB", "timezone": "GMT", "debug_build": true},
  "cpu": {"model": "Intel(R) Core(TM) i7-14700K", "logical_cores": 28},
  "memory": {"total_mb": 64051.9, "free_mb": 21091.8, "available_mb": 25496.3},
  "gpu": {"adapter_name": "NVIDIA GeForce RTX 4070", "adapter_vendor": "NVIDIA", "adapter_api_version": "1.4.357", "driver_info": ["i915", ""], "rendering_method": "forward_plus", "rendering_driver": "vulkan", "video_mem_used_mb": 0.0},
  "display": {"server": "X11", "screen_count": 1, "current_screen": 0, "screen_width": 3840, "screen_height": 2160, "window_width": 480, "window_height": 270, "dpi": 96, "refresh_rate": 60.0, "scale": 1.0},
  "settings": {"max_fps": 0, "physics_ticks_per_second": 60, "vsync_mode": 1, "window_mode": 1, "project_settings": {"...": "..."}},
  "audio": {"driver": "PulseAudio", "mix_rate": 48000.0, "output_latency_ms": 20.0, "buses": 1},
  "mods": {"source": "", "count": 0, "plugins": [], "sha256": ""},
  "cmdline_user_args": []
}
```

No username, hostname, MAC or public IP is collected. `kernel` stays empty on Godot versions without `OS.get_kernel_version()`; `adapter_name` is `"headless (no renderer)"` in headless runs.

### performance.jsonl

`_process` feeds every frame into `PerformanceTracker.track(delta_ms)`. Every `perf_sample_interval` seconds one line is appended:

```json
{"ts":"2026-12-29T06:44:22","frame":47,"interval_s":0.41,"frames":48,"fps_avg":118.4,"fps_min":24.3,"frame_time_avg_ms":8.45,"frame_time_max_ms":41.08,"hitch_count":0,"vram_mb":16.8,"ram_mb":69.3,"draw_calls":2,"active_objects":1568,"cell":"UNKNOWN","npc_count":0,"ping_ms":33.82}
```

`hitch_count` counts frames over the current `frame_hitch_ms`.

### performance_summary.json

Written at shutdown and logged as `PERF SESSION_SUMMARY`:

```json
{
  "duration_s": 12.4, "frames": 1450,
  "fps_avg": 116.9, "fps_1pct_low": 58.8, "fps_min": 24.3,
  "frame_time_avg_ms": 8.55, "frame_time_p99_ms": 17.0, "frame_time_worst_ms": 41.1,
  "hitches_over_50ms": 0, "hitches_over_250ms": 0, "hitches_over_1000ms": 0,
  "hitch_threshold_ms": 50.0,
  "ping": {"samples": 4, "failures": 0, "avg_ok_ms": 33.9, "last_ms": 33.82, "last_target": "google"},
  "timestamp": "2026-12-29T06:44:35"
}
```

`fps_1pct_low` comes from a 0.5 ms frame-time histogram (500 buckets up to 250 ms plus an overflow bucket): the 99th percentile frame time is looked up and converted with 1000 / p99. When the 99th percentile falls in the overflow bucket the worst frame time is used.

### network.jsonl

One line per target per probe round:

```json
{"ts":"2026-12-29T06:44:22","target":"cloudflare","host":"1.1.1.1","port":53,"ok":true,"ms":33.98,"reason":""}
{"ts":"2026-12-29T06:44:22","target":"probe_dead","host":"127.0.0.1","port":1,"ok":false,"ms":-1.0,"reason":"connect_failed"}
```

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
| `auto` | every `auto_screenshot_interval` (20 s) | JPG 0.85 (`use_jpg_for_auto`) | no | yes |
| `event` | new unique engine error, frame hitch, NPC audit failure; backoff `event_snapshot_cooldown` (5 s) x1, x2, x4 ... up to `event_snapshot_max_backoff` (8), reset after 60 s quiet | JPG 0.85 | yes | yes |
| `manual` | F10 (`diag_snapshot`) or `trigger_snapshot("manual", true)` | lossless PNG | yes | yes |

Flow: state JSON is collected synchronously (performance monitors, player position, cell, fresh NPC scan), then the coroutine awaits `RenderingServer.frame_post_draw`. If the rendered frame's longest edge is larger than `snapshot_max_edge` (2560 by default), the frame texture is drawn into a lazily created, otherwise-disabled `SubViewport` (texture rect, stretch scale, linear filter) sized to the capped edge and only that small render target is read back (`_capture_downscaled`, UPDATE_ONCE, two post-draw waits). This avoids a full-resolution GPU-to-CPU copy on 4K/high-DPI windows. Otherwise, or when the downscaled capture yields nothing, `get_viewport().get_texture().get_image()` is used directly (full resolution; `snapshot_max_edge = 0` forces this path). The resulting image size is recorded as `image_size` in the state JSON and the image is posted to the writer together with the state JSON task and the `SNAPSHOT` event. The writer still applies the same max edge before encoding as a safety net. In headless mode the await is skipped, `image_error` is recorded in the state JSON and the event payload, and no image is written.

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

## 9a. FPS performance logging (`PerformanceTracker`)

Every `_process` frame calls `perf.track(delta_ms)`. The tracker keeps session totals (frames, time, worst frame, counts over 50/250/1000 ms, 0.5 ms histogram with 500 buckets + overflow) and interval accumulators. Every `perf_sample_interval` (5 s) `take_interval()` returns one `performance.jsonl` sample with `frames`, `fps_avg = frames / interval_s`, `fps_min = 1000 / max_frame_ms`, frame time avg/max, `hitch_count` (frames over `frame_hitch_ms`) plus `vram_mb`, `ram_mb`, `draw_calls`, `active_objects`, `cell`, `npc_count`, `ping_ms` and resets interval state. At shutdown `summary(duration_s)` produces `performance_summary.json` and a `PERF SESSION_SUMMARY` event; `fps_1pct_low` is derived from the histogram's 99th percentile frame time.

Cost per frame: a handful of floating-point ops and one histogram increment on the main thread. No allocation, no I/O.

## 9b. Internet latency probe (`LatencyProbe`)

A dedicated `Thread` connects to each configured target with `StreamPeerTCP` every `latency_interval` (15 s). For each target it measures the time from `connect_to_host()` to `STATUS_CONNECTED` (this is a TCP handshake time, not ICMP echo; DNS resolution is included for hostname targets). The polling loop sleeps 1 ms per iteration and exits immediately on timeout (`latency_timeout_ms`) or on `stop()`, so reconfiguring or shutting down does not wait for a slow target.

Results are queued under a mutex and drained on the main thread (`poll_results()`), where `_handle_latency_result()` appends them to `network.jsonl`, updates `_last_ping_ms` / `_last_ping_target` (latest successful ms, `-1` when none), and emits `NET LATENCY_HIGH` (ok but above `latency_warn_ms`) or `NET LATENCY_FAILED` (connect failed, timed out or refused) as WARN events with dedup and a separate `latency_alert_cooldown` (60 s). Slow targets are not allowed to block the main thread or the writer.

Privacy: the probe only opens TCP connections to configured `{label, host, port}` targets and stores host, port, connect time and outcome. No payload is sent, nothing is uploaded. In the Garden Engine build the default targets can be replaced with the GAME server so the latency figures reflect the real session path.

## 9c. Timings, mods, streaming, scripts, markers and asset audit

- **Load/transition timings** (`log_timing`, `begin_timing`/`end_timing`): one `timings.jsonl` line `{"ts","frame","name","ms",...extras}`; `startup_to_first_frame` is logged automatically on the first `_process` tick. At or above `slow_load_ms` (2000 ms) a `PERF SLOW_TIMING` WARN is emitted, deduplicated per timing name.
- **Mods** (`probe_plugins` / `record_plugins`): `SystemProbe.probe_plugins` reads `plugins.txt` (explicit path, then `GARDEN_PLUGINS_TXT`, then `user://plugins.txt`), strips `#` comments and `*` markers, and records `source`, `count`, ordered `plugins` and the file `sha256`. The info is embedded in `system_info.json.mods`, written to `mods.json` and logged as `SYSTEM MOD_LIST`. At startup the probe runs automatically; hosts with their own loader call `record_plugins`.
- **Settings** (`system_info.json.settings`): runtime `max_fps`, `physics_ticks_per_second`, vsync mode, window mode plus selected project settings when present (rendering method, MSAA, screen-space AA, 3D scaling mode, default vsync, max FPS, physics ticks, call-stack tracking, `garden/lighting_tier`). Also `audio` (driver, mix rate, output latency ms, buses), `gpu.driver_info` (from `OS.get_video_adapter_driver_info()`), `display.dpi` and `cmdline_user_args`.
- **Cells** (auto + explicit): every telemetry push compares root meta `current_cell` with the last known cell; a change logs `CELL_EXIT` (with `time_in_cell_s`) for the old cell and `CELL_ENTER` for the new one. Explicit `log_cell_enter(cell, load_ms)` also writes a `cell_load` timing and carries extras (for example `hlod_misses`).
- **Streaming** (`log_streaming`): appends the host's sample plus `ts`/`frame` to `streaming.jsonl` (backlog, HLOD/texture/material misses, whatever the adapter reports).
- **Script telemetry** (`log_script_call`): writes every call to `scripts.jsonl`; at or above `slow_script_ms` (50 ms) emits a `SCRIPT SLOW_CALL` WARN, deduplicated per script call name.
- **Game markers** (`mark`, `log_quest_stage`, `log_location`, `log_save`, `log_load`, `log_player_state`): each writes a `markers.jsonl` line and a `GAME` event (code = kind.upper()).
- **Asset audit** (`run_asset_audit`, also run on manual snapshots when `asset_audit_on_snapshot` is true): `AssetAuditor` scans `MeshInstance3D` nodes for `NULL_MESH` / `MISSING_MATERIAL` (first 50 issues by path, full count) and counts audio players / playing / missing stream. Result goes to `assets.jsonl` plus an `ASSET AUDIT` event (WARN when issues exist). Tree-wide scan cost is why it is manual-only.
- **Network session stats** (`log_network_stats`): host-driven samples (bytes, packets, loss %, jitter, RTT, peers) go to `network_session.jsonl`; the latest sample is cached in `_network_stats` and attached to snapshot state as `network`.
- **Audio state** (snapshots): counts of `AudioStreamPlayer` / `2D` / `3D` nodes, playing count and missing-stream count, attached as `audio` when `collect_audio_in_state` is true.

## 9d. Last-breath marker and memory alerts

`_publish_last_known_state(clean_exit)` writes `last_known_state.json` atomically (temp file + rename on the writer thread) every `lastbreath_interval` (2 s) and at clean shutdown (`clean_exit: true`). Contents: timestamp, session dir, uptime, frame, FPS, frame time, cell, player position, last emitted event (cat/code/ts), last input breadcrumb, nearby NPC counts, latest ping, headless flag. A watchdog freeze writes the same file from the watchdog thread using only ring data, with `frozen: true`, `freeze_ms`, `freeze_dump` and the last ring entry, so a stalled or crashed game leaves a readable marker.

Memory: `_flush_perf_sample` adds `memory_static_mb`, `peak_ram_mb`, `peak_vram_mb` to each sample; `_check_memory_alerts` emits `PERF MEMORY_HIGH` (WARN, cooldown `memory_alert_cooldown`) when `memory_warn_ram_mb` (default 8192) or `memory_warn_vram_mb` (0 = off) is reached. The summary carries `memory` peaks and `frame_hitch_events`.

Input breadcrumbs: `_input` records key, mouse-button and joypad-button presses as `"Key:<name>"`, `"Mouse:<n>"`, `"Pad:<n>"` with a timestamp into a capped array (`input_history_size`, default 32). It never records text, clipboard or cursor position. The array is attached to snapshots as `recent_input` and the last item is in the last-breath marker.

## 10. Shutdown order

`_exit_tree()` calls `shutdown()` (idempotent):

1. Stop the watchdog and join its thread (prevents a freeze dump during teardown).
2. Stop the latency probe and drain its final results.
3. `OS.remove_logger(engine_logger)`, then drain any last queued errors into the logs; drop the logger reference.
4. Write `performance_summary.json` and log `PERF SESSION_SUMMARY`.
5. Append `SESSION_END` (duration, frames, freeze dump count).
6. Force-flush the writer, mark it stopping, wake it, and join the worker thread. All queued tasks complete first.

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
| Clean exit removes the `Logger`, joins the watchdog, flushes buffers, writes `SESSION_END`, no crash | `test_shutdown` (writer drained, watchdog/latency null, logger null, performance_summary written, idempotent) and exit code 0 |
| PC specs are recorded once per session | `test_system_info` (os/cpu/memory/gpu/display/engine keys, real CPU model and cores, RAM total, adapter + driver, embedded in `SESSION_START`); `screenshot_smoke` checks the real NVIDIA adapter in windowed mode |
| FPS performance is logged periodically and summarised at exit | `test_performance_logging` (performance.jsonl samples with interval, frames, fps, hitch count and machine fields); `test_shutdown` (performance_summary.json keys, ping block, PERF SESSION_SUMMARY event) |
| Internet latency is probed without blocking the main thread | `test_latency_probe` (local TCP listener measured ok, refused port reported failed, latest ping in ring telemetry, NET LATENCY_FAILED event) |
| Diagnostics mode gate | Manual check: `GARDEN_DIAGNOSTICS=0` creates no session folder (0 files in session root) |
| Load timings, cell enter/exit, streaming, scripts, markers, network session stats | `test_timings_and_cells` (startup timing, log/begin-end timing, SLOW_TIMING WARN, auto CELL_ENTER/EXIT + time_in_cell_s, explicit cell_load timing + extras), `test_streaming_scripts_markers` (streaming.jsonl, scripts.jsonl + SLOW_CALL, markers kinds + GAME events, network_session.jsonl) |
| Mods, settings, audio, GPU driver info, DPI | `test_system_info` (settings/audio/driver_info/dpi/mods blocks), `test_plugins` (plugins.txt parsed, hash, mods.json, SYSTEM MOD_LIST) |
| Last-breath marker, frozen marker, memory alert, 1% low per sample | `test_lastbreath_and_alerts` (clean_exit=false, updates over time, MEMORY_HIGH, sample fields), `test_hitch_and_freeze` (watchdog writes frozen marker with freeze_ms + freeze_dump), `test_shutdown` (clean_exit=true) |
| Input breadcrumbs, audio state, asset audit, network in snapshot | `test_input_and_audio_on_snapshot` (Key:W + Mouse:1 in recent_input, audio counts, network rtt in state, ASSET AUDIT WARN flagging NullMeshProbe, last_input in marker) |
| 4K / high-DPI snapshot readback stays capped | `screenshot_smoke` (full-res PNG matches viewport size; `snapshot_max_edge = 128` produces a 128x72 PNG via the SubViewport path; auto JPGs capped; `image_size` recorded in state); Garden Engine windowed run produced 2560x1440 JPGs at display scale 2.0 |

## 13. Verified runs

Environment: Godot 4.8.stable.official.6b1d9928d, Nobara Linux, Vulkan Forward+, RTX 4070.

- `tests/run_tests.sh --no-visual`: 123 passed, 0 failed.
- Windowed `tests/screenshot_smoke.tscn` at 480x270: 5 auto JPGs and one manual PNG with correct magic bytes, all paired state JSONs without `image_error`; `system_info.json` recorded `NVIDIA GeForce RTX 4070` (vulkan, forward_plus); `performance.jsonl` written; smoke passed twice.
- Live sample at 480x270 on the RTX 4070: `fps_avg` 118.4, `fps_min` 24.3, `frame_time_max_ms` 41.08; latency probe measured 33.98 ms (cloudflare) and 33.82 ms (google); `system_info.json` carries settings, audio, `gpu.driver_info: ["i915", ""]` (Mesa probe on this run) and DPI 96.
- Demo (`demo/demo.tscn`, `--quit-after 1400`): `events.jsonl` contains `SESSION_START`, `FRAME_HITCH`, `NPC_ERROR BrokenBot`, `NPC_ERROR FellBot`, `SNAPSHOT AUTO`, `SNAPSHOT EVENT`, `SESSION_END`; `npc_errors.jsonl` has both broken actors; exit code 0.
- Gate check: `GARDEN_DIAGNOSTICS=0` produced 0 files under the session root.

### Garden Engine (Godot 4.9 dev fork, installed runtime, C# game project)

The autoload was added to the installed runtime's `project.godot` alongside the game's C# autoloads for the test and removed afterwards. The engine refuses direct launches outside the launcher unless headless or `GARDEN_UNGATED_RUN=1` (its documented packaged/CI exemption).

- Headless `--quit-after 300`: complete session (`events.jsonl`, `performance_summary.json`, `last_known_state.json`, `timings.jsonl`, `network.jsonl`). Captured `ENGINE_WARN` from a C# `GD.PushWarning` (MainMenu Bink fallback) through the native Logger hook, `PERF SLOW_TIMING` for `startup_to_first_frame` 2821 ms, 300 frames, ping 22 to 24 ms, `clean_exit: true`, exit 0, no GDScript errors.
- Windowed `--quit-after 1200` (1152x648 window, display scale 2.0, DPI 52, refresh 119.9, RTX 4070, driver_info `["nvidia", "620.85.02"]`): 4 `ENGINE_WARN` captured, `PERF FRAME_HITCH`, `SNAPSHOT EVENT` and `SNAPSHOT AUTO` both 2560x1440 JPGs (76 KB) via the SubViewport downscale path (display scale 2 made the frame larger than the cap), audio state (3 players, 1 playing), performance summary: 1199 frames, avg 117.5 FPS, 1% low 71.4, min 15.6, avg frame 8.51 ms, p99 14.0 ms, worst 63.9 ms, 2 hitches over 50 ms (1 event), peak 831 MB RAM / 1122 MB VRAM, ping avg 30.2 ms, `clean_exit: true`, exit 0.
- The run surfaced one real gap: Garden's GameLoader looks for `~/.local/share/Fallout4/plugins.txt`, which the Linux candidate list did not include. Added as the first Linux candidate.

### Live Garden Engine playtest via the launcher (fullscreen 4K, beta.5 runtime)

Launched through `GardenPlay-linux-x64` (Convert & Play), skipped the intro, walked the prewar bathroom scene with scripted X11 input for about 3.3 minutes, then closed the window mid-session. Session duration 439 s, 2635 frames, exit 0, `clean_exit: true`.

Captured: 4 unique `ENGINE_WARN` groups (C# Bink fallback warnings etc.), 1 dedup summary, 11 `MAIN_THREAD_FREEZE` events with ring dumps (3-4 s stalls during prewar loading, one 24.3 s stall), 6 auto + 69 event snapshots (all 2560x1440 JPG, avg 203 KB, total 15.4 MB), 60 ping samples (all OK, 20-38 ms), audio block (19 players, 7 playing, 8 null stream), no `npc_errors.jsonl` (no NPCs in the `npcs` group), no `assets.jsonl` (manual snapshot did not fire because F10 was consumed by the game), `cell` = `UNKNOWN` everywhere (the game does not set the `current_cell` meta).

What the logs showed:
- Delta clamping: `performance.jsonl` reported `fps_avg` around 40 while 2635 frames over 439 s is 6.0 FPS; `fps_min` was exactly 15.0 in every sample and `frame_time_max_ms` was exactly 66.67, while the game's own monitor and our snapshot `fps` field showed 3 FPS and frame times of 313 ms. Fixed by switching to wall-clock timing.
- Event snapshot storm: a hitch every few seconds produced one event snapshot every 5 s (69 in 7 minutes), each doing a SubViewport capture, JPEG encode, state dump and ring dump while the game was already struggling. Fixed by exponential backoff plus the 60 s reset.
- Watchdog repeats: one loading episode fired 8 freeze dumps because the main thread briefly ticked between 3 s stalls and the watchdog treated any thaw as re-arm. Fixed by requiring a healthy window of a full threshold before re-arming.
- F10 did not fire the manual snapshot. Later probing showed synthetic F10 from xdotool/XTest arrives in Godot as Ctrl on this desktop, so this was an automation issue rather than proof the game consumes F10. The input path was hardened anyway (action handled in `_input`, autoload moved last among root children, covered by a test feeding a synthetic F10 key event through `_input`) and `GARDEN_DIAG_SNAPSHOT_KEY` was added for QA automation.
- Scene context was missing entirely when `cell` was not set. Added a `scene` field everywhere.

Comparison with the baseline run (same launcher flow, same scripted walking, autoload removed, 342 s): baseline main-thread frames over 100 ms averaged 197.6 ms vs 421.5 ms with diagnostics; stalls over 250 ms: 40 vs 849; stalls over 500 ms: 24 vs 121; max stall: 5.95 s vs 24.29 s; game scene timer advanced 176 s in 342 s (baseline) vs 50 s in 439 s (diagnostics). The baseline was smoother, consistent with the feel test. Caveat: the diagnostics run was the first to enter prewar gameplay after the converter rebuilt caches, so shader/pipeline compilation and OS file cache warming also contributed; the Vulkan pipeline cache (1.9 GB) was rewritten during the runs.

Warm-cache follow-up: a 300 s scripted baseline walk after the pipeline cache was warm ran near real-time (scene timer 296.5 s in 300 s, 4 FrameStalls over 100 ms, mean 453 ms, max 798 ms). A warm fixed-build diagnostics session (ad743aa) was stopped during the walk at the user's request after 406 s: clean_exit true, 39 auto + 12 event snapshots, 2 freeze dumps, 12 stalls over 100 ms in the partial walk window (~3.8 min) against 4 in the 5 min baseline. The remaining diagnostics cost therefore sits in snapshot capture frequency and capture mechanics (extra SubViewport pass plus readback), which the performance pass reduces by halving auto snapshot frequency, deferring auto snapshots on slow frames, tagging capture frame times, and instrumenting capture cost. A complete warm 5 min A/B of the optimized build was not run. A warm 300 s run of the fixed build validated the main-thread fixes: snapshot state collection 0.23 ms avg / 0.47 ms max (was 9.51 / 32.47 ms), diag_overhead avg 28.8 us / max 824 us per frame (was 33.3 us / 32,541 us). Snapshot capture split shows the remaining cost: manual snapshot wait 91.46 ms + readback 50.50 ms. That run hit a slower game load (scene timer 44.2 at walk start, 44 s stall, 7 freezes) so its walk stalls are not comparable to the baseline; full tables in TEST-RESULTS.md.

## 14. Limits and notes

- Screenshots need a real display; headless snapshots write state JSON with `image_error`.
- `Logger` only exposes `_log_error` in the 4.5+ Godot API used here (`_log_message(String, bool)` has a different signature and is left unimplemented).
- Engine error dedup uses file, line and message. `push_error` and `push_warning` report the engine-side call site, so identical messages from different scripts share one key; runtime script errors report their script file and line and dedup precisely.
- The watchdog is a GDScript thread: a native crash or engine deadlock in the render thread is outside its reach; use the optional C++ hook or minidump tooling for those.
- Frame-hitch detection is based on wall-clock frame time (`Time.get_ticks_usec()` difference between `_process` calls), not the `_process` delta argument. Garden Engine (4.9 dev fork) clamps `delta` to about 66.7 ms even when a frame really took several seconds, so delta-based hitches, FPS and timers all under-reported (a 439 s session reported `fps_avg` 40.6 while delivering 2635 frames, i.e. 6.0 FPS; every sample's `fps_min` sat exactly at 15.0 = 1000/66.7). All timers driven in `_process` (ring, auto snapshot, NPC scan, perf sample, last-breath, latency poll) accumulate the same wall delta. The first 5 frames are ignored to skip startup shader warmup noise only partially (a long first warmup frame can still log one hitch, which is desirable evidence).
- The main thread freeze watchdog re-arms only after the heartbeat has been fresh for a full `freeze_threshold_ms` window. In the 4K playtest a stuttering scene load delivered a few-millisecond process slice every 3.2 s; the old "thaw = re-arm" logic fired 8 freeze dumps for one loading episode. Re-arming after sustained health records one freeze per episode.
- The manual snapshot action is handled in `_input`; the autoload moves itself to the end of the root's children on its first `_process` frame so its `_input` runs before game scripts (Godot calls `_input` in reverse child order). During the first in-game playtest the manual key did not fire; later probing with a minimal Godot window showed that synthetic F10 from both xdotool and raw XTEST keycode 76 arrives in Godot as `Ctrl` on this KDE desktop, so the missing snapshot was an automation artefact rather than proof that the game consumes F10. The input path is still hardened, and `GARDEN_DIAG_SNAPSHOT_KEY=<key name>` overrides the default F10 binding for QA automation; the autoload does not mark the event handled.
- Performance pass (measured approach): per-frame work is kept to clock read, perf histograms, watchdog beat, timer checks and the throttle gates. Engine error draining runs at 10 Hz; dedup expiry, buffered flush triggers, latency polling and last-breath publishing are similarly decoupled from per-frame work. JSON serialization of snapshot state, ring dumps, last-breath markers and the asset audit line runs on the writer thread. The asset audit is chunked across frames (`asset_audit_nodes_per_frame`, default 300) instead of one tree-wide scan. Event and auto snapshots reuse cached NPC and audio scans (manual stays fresh). Warning backtraces are not formatted unless enabled (`capture_warning_traces`). Auto snapshots defer on frames over 250 ms unless 4x overdue, and hitch detection skips frames where a snapshot capture is in flight so diagnostics cannot self-trigger more snapshots (frame time is still recorded honestly in performance.jsonl). Self-cost is instrumented in every perf sample (`diag_frame_avg_us`, `diag_frame_max_us`), in the summary (`diag_overhead`) and per snapshot event (`state_collect_ms`, `image_capture_ms`, `post_ms`).
- Audio state is refreshed by a chunked tree walk (`audio_scan_nodes_per_frame`, default 400) instead of synchronous `find_children` inside snapshot collection; `audio.sample_age_ms` reports cache age. Event lines (`events.jsonl`) are serialized on the writer thread. The writer drains any buffered lines left after queued tasks when shutting down (tasks posted just before shutdown add lines after the final flush). Snapshot events report `image_wait_ms` separately from `image_read_ms` so frame waits are not mistaken for CPU cost.
- All context records include a `scene` field with `get_tree().current_scene.scene_file_path`. `cell` prefers the host's `current_cell` root meta and otherwise reads the Garden Engine `fo4_cell_form_key` meta on `WorldspaceStreamer/Cell` (cached 0.5 s).
- Actor discovery: the `npcs` group when populated, else Garden Engine's `actors`/`creatures` groups (player excluded, cleared corpses skipped). Metadata falls back from generic `editor_id`/`form_id` to Garden's `display_name`/`fo4_base_name`/`fo4_form_key`/`fo4_resolved_npc_key`/`fo4_marker`/`fo4_base_form_key`, and `fo4_alive` is reported. No scene-tree mutation and no game code changes are required.
- Actor metadata names are conventions (`form_id`, `editor_id`, `current_ai_package`, `papyrus_errors`, `current_cell`); adapt them in one place if the game uses different ones.
- Headless runs report `gpu.adapter_name = "headless (no renderer)"`, empty vendor and API version, and zero VRAM; windowed runs report the real adapter.
- `kernel` is only filled on Godot builds that expose `OS.get_kernel_version()`; otherwise it stays empty.
- Latency is TCP connect time (1 ms polling resolution), not ICMP ping, so it reflects reachability and handshake latency to a port. The probe is opt-in: `enable_latency_probe` defaults to false because it opens outbound connections. The example targets are public DNS resolvers and only used when enabled; point `latency_targets` at the actual game server for gameplay-relevant numbers. Probes stop immediately on shutdown.
- First frames after load can contain startup stalls; they are counted in `frame_time_worst_ms` and `hitches_over_*` and therefore lower `fps_min` / `fps_avg` on very short sessions. Use `performance.jsonl` intervals to separate load from gameplay.
- The asset audit is a full-tree scan; it runs on manual snapshots and explicit calls only, never per frame, and caps the listed issues at 50 paths while still counting the total.
- Streaming, script-call timing, cell load_ms, network session stats and game markers are host-driven: the standalone project has no game logic, so the G.A.R.D.E.N adapter calls `log_streaming`, `log_script_call`, `log_cell_enter(..., load_ms)`, `log_network_stats` and the `mark()` wrappers. The demo scene shows example calls.
- `last_known_state.json` is meant for post-mortems; while the game runs its `clean_exit` is false and only a clean `shutdown()` sets it true. A frozen marker from the watchdog can be overwritten by the next normal 2 s update if the main thread recovers.
- `cmdline_user_args` are excluded by default (`collect_cmdline_user_args = false`) because they can contain paths or account names. When enabled they are recorded verbatim. `plugins.txt` and `mods.json` contain mod file names. Session files also include absolute node paths in snapshots/asset audits. The "Send diagnostics" bundle preview/redaction belongs to the launcher and is not implemented in this repo; the README Privacy section lists everything collected.
- Retention: `_prune_old_sessions()` runs at session start and deletes the oldest `session_*` folders under `session_root` until at most `max_sessions` (default 5) remain and their total is under `max_total_session_mb` (default 256). The current session is never pruned.
- Engine warning/error dedup keys pass through `_normalize_message()` (hex ids and decimal numbers collapsed to `#`) so messages with changing form ids or frame numbers dedup together. `npc_errors.jsonl` records at most one row per actor+error signature per 30 s.
- Freeze dumps, freeze markers and `MAIN_THREAD_FREEZE` payloads carry `context`: `scene_load` when the freeze happened within 10 s of session start or a scene change (or before frame 30), otherwise `runtime`.
- Snapshot capture frames are not excluded from hitch accounting: a frame over `frame_hitch_ms` during a capture logs `PERF FRAME_HITCH` with `diag_snapshot: true`, uses its own dedup key, and increments `performance_summary.json.hitch_events_on_snapshot_frames`. Capture frames do not trigger further event snapshots.
- Atomic marker writes never delete the target first: on rename failure the old file is moved to `.prev`, the new file placed, and `.prev` removed only on success (or the old file restored). This closes the delete-then-crash data-loss window.
- `schema_version` (1) is written into events, `system_info.json`, snapshots, ring dumps, freeze dumps, `last_known_state.json`, `performance_summary.json`, `mods.json` and `assets.jsonl`.
