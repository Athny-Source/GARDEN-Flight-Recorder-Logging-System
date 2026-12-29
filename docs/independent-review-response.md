# Response to the independent review

Status of each point from the external review, and what is still open. Written without
running further game tests.

| # | Review point | Status | What changed / what remains |
| --- | --- | --- | --- |
| 1 | "Low overhead" not demonstrated by a warm A/B | Acknowledged, partly fixed | `BENCHMARKS.md` now separates measured self-cost from the modelled 0.5-1 % estimate and states plainly that no warm A/B of the optimised build was completed. README no longer claims a proven figure. Remaining: run the controlled warm A/B (procedure in `BENCHMARKS.md`). |
| 2 | Screenshot capture excluded from hitch detection | Fixed | Capture frames are still measured and logged as `FRAME_HITCH` with `diag_snapshot: true` (own dedup key), counted in `performance_summary.json.hitch_events_on_snapshot_frames`. They do not trigger another event snapshot (prevents self-amplifying spirals) but are no longer invisible. |
| 3 | Freeze dumps noisy and unclassified | Fixed | Freeze ring dumps, last-breath markers and `MAIN_THREAD_FREEZE` payloads now carry `context: "scene_load"` (within 10 s of session start or scene change) or `"runtime"`. Detection threshold unchanged (3 s). |
| 4 | No retention or size cap | Fixed | `max_sessions` (default 5) and `max_total_session_mb` (default 256) prune oldest `session_*` folders under `session_root` at session start, never touching the current session or files outside `session_*`. Unit test added. Auto snapshot count is halved (20 s) versus the reviewed build. |
| 5 | Windows "atomic" write deletes target first | Fixed | On rename failure the old file is moved aside to `.prev`, the new file placed, and `.prev` removed only on success; on failure the old file is restored. A crash leaves either old or new state readable. Direct in-place write remains only as a last resort if the old file cannot be moved. |
| 6 | Dedup only exact repeats | Partly fixed | Engine warning/error dedup keys now normalise messages (hex ids `0x...` and decimal numbers collapsed to `#`), so changing form ids/frame numbers dedup together. `npc_errors.jsonl` is rate-limited to one row per actor+error signature per 30 s (serialised on the writer thread). Still open: a general per-event token-bucket cap and normalisation for host events outside the engine logger. |
| 7 | Latency probe default-on, third-party connects | Fixed | `enable_latency_probe` now defaults to **false** (opt-in). Docs say to point `latency_targets` at the game server; the Cloudflare/Google entries remain only as example targets when enabled. |
| 8 | Privacy under-addressed | Improved, send flow open | `collect_cmdline_user_args` defaults to false (`cmdline_user_args` is empty unless enabled). README has a Privacy section listing everything collected. The "send to developers" button lives in the launcher, not this repo; it still needs a preview/redaction step there (strip home paths/user names, show file list) before upload. |
| 9 | Evidence narrower than "checks" implies; no schema version; no CI | Partly fixed | `schema_version` (1) is now in events, system_info, snapshots, ring dumps, freeze dumps, last-breath markers, performance summary, mods and assets records. `BENCHMARKS.md` states what the 123 checks do and do not cover, that no CI exists, and the compatibility matrix (tested 4.8 stable and 4.9 dev fork; 4.5-4.7 untested; Windows untested). Still open: CI runner setup. |
| 10 | README 10 s vs 20 s contradiction | Fixed | README feature/logging tables and design doc now state auto snapshots every 20 s; the historical ad743aa run is labelled as using the old 10 s interval. |

## Known remaining gaps

- Warm A/B benchmark of the optimised build (biggest unproven claim; see `BENCHMARKS.md`).
- Launcher send-flow redaction/preview (outside this repo).
- General per-event rate limiter beyond the specific dedup, NPC-error and event-snapshot limits.
- Windows run, Godot 4.5-4.7 verification, CI pipeline.
- Papyrus errors, AI package names and mod lists require the host to populate metadata/files.
- Native renderer crashes cannot be caught in-process (last-breath marker + unclean-exit detection only).
