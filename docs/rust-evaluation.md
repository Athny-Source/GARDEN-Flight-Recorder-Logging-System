# Could the diagnostics be written in Rust?

Short answer: yes, technically (as a GDExtension), but it is unlikely to make the diagnostics meaningfully faster, and it adds ABI and build risk against Garden Engine's Godot 4.9 dev fork. The measured cost is engine-bound rather than GDScript-bound, so the effort is better spent keeping the hot path lean in GDScript (done in the performance pass) or, if a native build is ever wanted, using the C# already shipped inside Garden Engine rather than a separate Rust toolchain.

## What actually costs time

The three real costs in an in-game diagnostics session are:

1. **Snapshot capture.** Reading the frame back to CPU memory and rendering the downscale pass. At 3840x2160 the main viewport is a 33 MB RGBA readback; the SubViewport path draws the scene again at 2560x1440 and reads back 14.7 MB. Both are GPU-to-CPU synchronisation points that block the main thread regardless of which language asked for them. This is the dominant cost and it exists in any language.
2. **Serialization and disk I/O.** Snapshot state, ring dumps, last-breath markers and JSONL lines. These now run on the GDScript worker thread (Native OS thread); moving the code to Rust would at best reduce JSON serialization CPU time, which is measured per snapshot in the SESSION SNAPSHOT events (`state_collect_ms`, `post_ms`).
3. **Main-thread bookkeeping.** The autoload's `_process` body: clock read, perf counters, watchdog heartbeat, timer scheduling. This is now measured directly in every `performance.jsonl` sample as `diag_frame_avg_us` and `diag_frame_max_us`, and in the summary as `diag_overhead`. On a 4K session where frames take milliseconds, this is a few hundred microseconds at most.

The earlier large difference between a diagnostics run and a baseline run was dominated by first-run Vulkan pipeline/shader compilation (the pipeline cache is 1.9 GB and was being populated during the diagnostics run). With warm caches, the baseline 300 s walk ran with only 4 main-thread stalls over 100 ms and the game scene timer advanced 296.5 s in 300 s. Language choice has no effect on that.

## Rust GDExtension route

Feasible in principle:

- The machine has cargo/rustc nightly 1.103 (`~/.cargo/bin`), so a GDExtension crate could be built here.
- godot-rust (`gdext`) generates bindings from the target Godot's `extension_api.json`; the runtime would need the API dump from the Garden Engine fork binary and a gdext version that accepts its version tag. The fork reports `4.9.dev-double9.mono.custom_build`; gdext has historically lagged new Godot minor versions and validates API compatibility, so this is the main friction.
- A Rust plugin could:
  - implement `Logger` natively (no GDScript callback per engine warning),
  - keep the ring buffer and writer on native threads with fewer allocations,
  - call `RenderingServer` for snapshots (same readback cost as GDScript).
- It cannot remove the GPU readback/extra pass, the JSON work in practice (unless a Rust JSON serializer is used, which saves microseconds), or the fact that the engine's `frame_post_draw` wait is on the main thread.
- Packaging: Garden Engine ships a Godot runtime plus a game tree; a `.gdextension` library would have to be built for each platform and revalidated whenever the fork bumps its API. The diagnostics would stop being a drop-in GDScript autoload.

## C# route (already in the engine)

Garden Engine already runs .NET/Mono on this fork. A C# implementation could implement the same Logger/threads/writer with a stable ABI (no GDExtension API surface to chase), but it would still pay the identical viewport readback cost. The GDScript version is already a single autoload plus small helper scripts with no native build step, and it is what the launcher and game can load today.

## Verdict

- Keep the diagnostics in GDScript for now.
- Use the new self-instrumentation (`diag_frame_avg_us`, `diag_frame_max_us`, `state_collect_ms`, `image_capture_ms`, `post_ms`, `diag_overhead`) to measure the real cost on a warm session. If `diag_frame_avg_us` is negligible and snapshot capture dominates, the remaining wins are snapshot policy (frequency, max edge, capture mode), not the implementation language.
- If a native logger is wanted later, choose C# inside Garden Engine first; only build a Rust GDExtension if the project adopts GDExtensions for other systems too and is prepared to track the fork's `extension_api.json`.
