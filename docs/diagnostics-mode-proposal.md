# Proposed: Diagnostics Mode (launcher toggle)

Status: proposal. The engine-side system described in `docs/design.md` is implemented and tested in this repo; the launcher UI and its wiring are not built. Keep this repo separate until the mode is fully tested and verified.

## Summary

Diagnostics Mode is a user-facing switch in the GARDEN launcher that turns on the Flight Recorder & Logging System for the game run it launches. When the switch is off, nothing in the game runs and no diagnostic files are created. When it is on, the game writes one self-contained session folder that a user can zip and share with developers to diagnose crashes, stutters, NPC bugs or network trouble.

All collection is local. Nothing is uploaded automatically.

## How the launcher enables it

1. The Garden Engine build sets `default_enabled = false` on the `GardenDiagnostics` autoload (or removes the autoload when not shipped). The standalone repo here keeps `default_enabled = true` so it runs on its own.
2. When Diagnostics Mode is checked, the launcher launches the game process with the environment variable `GARDEN_DIAGNOSTICS=1` (preferred) or the command-line flag `--garden-diagnostics`. When unchecked, it sets `GARDEN_DIAGNOSTICS=0` or simply leaves it unset.
3. Optional: the launcher can set `GARDEN_DIAG_SESSION_ROOT=<absolute folder>` to place sessions where the launcher can find them (for example inside the launcher's own folder). Otherwise sessions go to `user://diagnostic_logs/`.
4. The launcher records the session path it expects for the run and can offer "Open diagnostics folder" after exit.

Gate logic in `garden_diagnostics.gd`: environment variable first (`0`, `false`, `off` disable; anything else enables), then `--garden-diagnostics` / `--no-garden-diagnostics` in engine or user args, then `default_enabled`. Verified: with `GARDEN_DIAGNOSTICS=0` the game starts and no session folder is created.

## Proposed launcher UX

- Settings -> Diagnostics section:
  - Checkbox: "Diagnostics mode (Flight Recorder & Logging)". Default off. Subtitle: "Records errors, performance, screenshots and NPC issues to a local session folder. No data leaves your PC unless you send it."
  - Read-only info: where sessions will be written, approximate disk use (snapshots and logs; roughly 5 to 50 MB per 10-minute session at defaults).
  - Button next to the toggle: **"Send diagnostics to developers"**. Manual only. See below.
  - Buttons after a run: "Open last diagnostics folder", and "Create support bundle" (zip the session folder).
- **Send diagnostics to developers** (concept): the button sits beside the Diagnostics switch. Pressing it takes the latest / selected session folder, zips it, shows a summary preview (session time, files, size, a reminder that snapshots show the game screen), and only after a second explicit confirm uploads the zip to the GARDEN developer endpoint (or opens a prefilled issue / Discord upload target). Nothing is ever sent automatically: no auto-upload, no crash-report daemon, no background telemetry. If the upload fails, the zip is kept locally with a "Save bundle" fallback. This is a launcher-side feature and is not implemented in this repo; the engine side only produces the local session folder.
- While a diagnostics run is active, the launcher may show a small badge next to the Play button so users know logging is on.

## What gets logged

| # | Stream | File(s) | Cadence | Contents |
| --- | --- | --- | --- | --- |
| 1 | Session lifecycle | `events.jsonl`, `session.log` | start and end | `SESSION_START` with engine version, project, session path, full config, system snapshot; `SESSION_END` with duration, frames, freeze dump count |
| 2 | PC specs | `system_info.json` (also embedded in `SESSION_START`) | once per launch | OS name, version, distribution, architecture, locale, timezone, debug build; CPU model and logical core count; RAM total/free/available; GPU adapter name, vendor, API version, rendering method, rendering driver, VRAM in use; display server, screen size, window size; engine version info; project name/version |
| 3 | Engine errors and warnings | `events.jsonl`, `session.log` | live | `push_error`, `push_warning`, GDScript runtime errors, shader warnings, C++ `ERR_PRINT` through the native `Logger` hook; category, code, location (file:line/function), message, script backtraces; repeated identical events suppressed for 5 s then one summary with `suppressed_count` |
| 4 | FPS performance samples | `performance.jsonl` | every 5 s | frames in interval, `fps_avg`, `fps_min`, frame time avg/max (ms), hitch count over the threshold, draw calls, active objects, VRAM MB, RAM MB, current cell, nearby NPC count, latest ping ms |
| 5 | FPS performance summary | `performance_summary.json`, `PERF SESSION_SUMMARY` event | once at exit | session duration, total frames, `fps_avg`, `fps_1pct_low` (0.5 ms histogram), `fps_min`, frame time avg / p99 / worst, counts of frames over 50 ms, 250 ms and 1000 ms, hitch threshold, ping block (samples, failures, avg ok ms, last ms and target) |
| 6 | Telemetry ring (60 s) | `ring_dumps/dump_*.json` (event/manual), `ring_dumps/freeze_*.json` (watchdog) | 1 Hz into RAM; dumped on event, F10, freeze | timestamp, frame, FPS, frame time, RAM MB, VRAM MB, player position, cell, nearby NPC count, nearby NPC error count, ping ms and target |
| 7 | Snapshots | `snapshots/auto_*` (every 10 s), `snapshots/event_*` (new error, hitch over 50 ms, NPC audit failure, max one per 5 s), `snapshots/manual_*` (F10); each is an image (JPG, or PNG for manual) plus `.json` | see left | image plus state JSON: timestamp, trigger, reason, screenshot path, performance block (FPS, frame time, RAM, VRAM, draw calls, object count, ping), player position and cell, nearby NPC list with errors |
| 8 | NPC anomalies | `npc_errors.jsonl`, `NPC_ERROR` events | every 2 s within 50 m (horizontal) | NaN/Inf transform, fell below y = -500, unreachable navigation target, null mesh, missing material, no renderable meshes, Papyrus metadata errors, plus editor_id, form_id, distance, position, AI package, nav state |
| 9 | Frame hitches and freezes | `events.jsonl` (`FRAME_HITCH` WARN, `MAIN_THREAD_FREEZE` CRITICAL) | live; watchdog polls every 500 ms | frame time and FPS over threshold; freeze duration, threshold, ring dump path, last ring entry; freeze dumps are written directly by the watchdog thread even while the main thread is stalled |
| 10 | Internet latency | `network.jsonl`, `NET LATENCY_HIGH` / `NET LATENCY_FAILED` events | every 15 s per target | TCP connect time in ms and outcome per target; defaults are Cloudflare `1.1.1.1:53` and Google `8.8.8.8:53`; targets configurable (for example the GARDEN game server); WARN event when latency exceeds 200 ms or the connection fails, with a 60 s alert cooldown |
| 11 | Load and transition timings | `timings.jsonl`, `PERF SLOW_TIMING` events | per load/transition | startup to first frame (automatic), cell loads (auto + explicit with load_ms), shader warmup, save loads, any host-timed transition with extras; WARN when a timing reaches `slow_load_ms` (2 s default) |
| 12 | Mods and settings | `system_info.json` (`mods`, `settings`, `audio`, `gpu.driver_info`, `display.dpi`, `cmdline_user_args`), `mods.json`, `SYSTEM MOD_LIST` | at launch / on probe | active plugin list and plugins.txt path + sha256; max FPS, vsync, window mode, physics ticks, AA/scaling/lighting project settings; audio driver, mix rate, output latency, bus count; GPU driver info; display DPI; user CLI args |
| 13 | Last-breath marker | `last_known_state.json` | rewritten atomically every 2 s, on freeze, at clean exit | uptime, frame, FPS, frame time, cell, player position, last event (cat/code/ts), last input, nearby NPC counts, ping, `clean_exit`; watchdog freeze writes `frozen: true`, `freeze_ms`, `freeze_dump`; clean exit writes `clean_exit: true` |
| 14 | Memory growth | `performance.jsonl` extras, `performance_summary.json` memory block, `PERF MEMORY_HIGH` events | per perf sample | static memory MB, peak RAM MB, peak VRAM MB, per-interval `fps_1pct_low` and `frame_time_p99_ms`; WARN with cooldown when RAM or VRAM crosses configured thresholds |
| 15 | Cell, streaming and scripts | `CELL CELL_ENTER` / `CELL_EXIT` events, `streaming.jsonl`, `scripts.jsonl`, `SCRIPT SLOW_CALL` events | on cell change, 1 Hz auto detect, host-driven samples | cell name, load_ms, `time_in_cell_s`; streaming backlog and HLOD/texture/material cache misses; script call name, ms and extras; WARN when a script call reaches `slow_script_ms` (50 ms default) |
| 16 | Repro and game breadcrumbs | snapshot `recent_input`, `last_known_state.json` `last_input`, `markers.jsonl`, `GAME` events | live, host-driven | last 32 key and mouse/pad button presses (key/button names only, never typed text); quest stage changes, location discoveries, save/load events, player state (death, respawn...) |
| 17 | Asset, audio and network session checks | `assets.jsonl`, `ASSET AUDIT` events, snapshot `audio`, `network_session.jsonl` | manual snapshots (asset audit) and host-driven samples | null meshes and missing materials with node paths (up to 50 listed), mesh/audio scan counts; audio player, playing and missing-stream counts; network bytes sent/received, packets, loss %, jitter, RTT, peers per sample |

## Privacy notes

- Everything is written to the local `user://diagnostic_logs/session_*` folder (or `GARDEN_DIAG_SESSION_ROOT`). No network upload happens automatically; data leaves the PC only when the user presses "Send diagnostics to developers" and confirms.
- `system_info.json` stores no username, hostname, MAC address or public IP address.
- The latency probe only records the configured target host/port, connect time and outcome. It makes no HTTP requests and sends no payload.
- Input breadcrumbs store key and mouse/pad button names and timestamps only, never typed text, clipboard content or cursor position.
- `plugins.txt` and `mods.json` contain the user's mod file names; the "Send diagnostics" preview lists what is in the bundle before anything is uploaded.
- Snapshots contain the rendered game frame; the manual F10 snapshot and periodic snapshots are on only while Diagnostics Mode is enabled.

## Sharing a session

Zip the `session_YYYY-MM-DD_HH-MM-SS` folder. `events.jsonl` and the ring dumps describe errors and state, `snapshots/` shows what the player saw, `performance.jsonl` / `performance_summary.json` cover stutters, and `network.jsonl` covers lag.

## Verification done in this repo

- Headless acceptance suite: 106 checks pass across two consecutive runs, covering session lifecycle, system info (settings, audio, GPU driver info, DPI), plugins.txt probing, error dedup, ring buffer, snapshots, performance samples and summary (1% low, peaks, memory alert), latency probe (local TCP listener success plus refused port failure), load timings and cell enter/exit, streaming/script/marker streams, last-breath marker updates and frozen marker, input/audio/asset audit in snapshots, NPC audit, frame hitch, freeze watchdog and clean shutdown.
- Windowed smoke test: real NVIDIA adapter recorded in `system_info.json`, real JPG/PNG snapshots (including the SubViewport downscale path checked by dimensions), `performance.jsonl` written.
- Live sample on the dev machine: RTX 4070, i7-14700K, 28 logical cores, 64 GB RAM, ping 33.98 ms to Cloudflare and 33.82 ms to Google at the time of the test.
- Garden Engine run (Godot 4.9 dev fork, installed runtime, C# game project, autoload added for the test and removed afterwards): headless and windowed sessions completed with exit 0 and no GDScript errors. The windowed run captured C# `PushWarning` lines through the native Logger hook, frame hitches, 2560x1440 snapshots from a display-scale 2.0 window (SubViewport downscale path), FPS summary, audio and ping data, and `clean_exit: true`.
- Live playtest through the Linux launcher (fullscreen 4K, prewar scene, ~3.3 min of scripted walking, window closed mid-session): 439 s session, exit 0, `clean_exit: true`, 2560x1440 snapshots from the 4K frame, 11 main-thread freeze dumps, 4 engine warning groups, 60 ping samples. The playtest led to fixes for wall-clock frame timing and timers (the engine clamps `_process` delta under stalls), event snapshot backoff, watchdog re-arm, and manual snapshot key handling through `_input`.
- Gate check: `GARDEN_DIAGNOSTICS=0` produces no session folder.

## Not done yet (launcher side)

- Launcher checkbox and its persisted setting.
- Passing `GARDEN_DIAGNOSTICS=1` and optional `GARDEN_DIAG_SESSION_ROOT` to the game process.
- "Send diagnostics to developers" button: bundle preview, upload to developer endpoint, "Save bundle" fallback, and the no-automatic-send guarantee.
- "Open last diagnostics folder" and "Create support bundle" buttons.
- Setting `default_enabled = false` in the Garden Engine build of this autoload (one-line change in the engine project's copy).
- Engine adapter calls so the new streams fill in the real game: `log_timing` around shader warmup and save loads, `log_cell_enter` with load_ms, `log_streaming`, `log_script_call`, game markers, `log_network_stats`, `record_plugins` from the loader, `run_asset_audit` on demand.
