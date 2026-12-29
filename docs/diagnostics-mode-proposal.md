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
  - Checkbox: "Diagnostics mode (Flight Recorder & Logging)". Default off. Subtitle: "Records errors, performance, screenshots and NPC issues to a local session folder. No data leaves your PC."
  - Read-only info: where sessions will be written, approximate disk use (snapshots and logs; roughly 5 to 50 MB per 10-minute session at defaults).
  - Button after a run: "Open last diagnostics folder".
  - Optional button: "Create support bundle" (zip the session folder).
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

## Privacy notes

- Everything is written to the local `user://diagnostic_logs/session_*` folder (or `GARDEN_DIAG_SESSION_ROOT`). No network upload.
- `system_info.json` stores no username, hostname, MAC address or public IP address.
- The latency probe only records the configured target host/port, connect time and outcome. It makes no HTTP requests and sends no payload.
- Snapshots contain the rendered game frame; the manual F10 snapshot and periodic snapshots are on only while Diagnostics Mode is enabled.

## Sharing a session

Zip the `session_YYYY-MM-DD_HH-MM-SS` folder. `events.jsonl` and the ring dumps describe errors and state, `snapshots/` shows what the player saw, `performance.jsonl` / `performance_summary.json` cover stutters, and `network.jsonl` covers lag.

## Verification done in this repo

- Headless acceptance suite: 60 checks pass, covering system info, performance samples, performance summary, latency probe (local TCP listener success plus refused port failure), ring ping, and the earlier session/error/snapshot/NPC/freeze/shutdown checks.
- Windowed smoke test: real NVIDIA adapter recorded in `system_info.json`, real JPG/PNG snapshots, `performance.jsonl` written.
- Live sample on the dev machine: RTX 4070, i7-14700K, 28 logical cores, 64 GB RAM, ping 33.98 ms to Cloudflare and 33.82 ms to Google at the time of the test.
- Gate check: `GARDEN_DIAGNOSTICS=0` produces no session folder.

## Not done yet (launcher side)

- Launcher checkbox and its persisted setting.
- Passing `GARDEN_DIAGNOSTICS=1` and optional `GARDEN_DIAG_SESSION_ROOT` to the game process.
- "Open last diagnostics folder" and "Create support bundle" buttons.
- Setting `default_enabled = false` in the Garden Engine build of this autoload (one-line change in the engine project's copy).
