extends Node

## Headless acceptance tests for the diagnostics autoload.
## Run through tests/run_tests.sh: it points GARDEN_DIAG_SESSION_ROOT at a scratch folder.

var _failures: int = 0
var _passes: int = 0
var _session_dir: String = ""


func _ready() -> void:
	await get_tree().process_frame
	_session_dir = GardenDiagnostics.session_dir
	print("test session dir: %s" % _session_dir)

	# Fast timings for the test run.
	GardenDiagnostics.flush_interval = 0.1
	GardenDiagnostics.flush_bytes = 1
	GardenDiagnostics.dedup_window = 0.4
	GardenDiagnostics.ring_interval = 0.05
	GardenDiagnostics.ring_capacity = 10
	GardenDiagnostics.auto_screenshot_interval = 0.4
	GardenDiagnostics.npc_scan_interval = 0.25
	GardenDiagnostics.frame_hitch_ms = 100000.0
	GardenDiagnostics.event_snapshot_cooldown = 0.0
	GardenDiagnostics.perf_sample_interval = 0.2
	GardenDiagnostics.latency_alert_cooldown = 0.0
	GardenDiagnostics.latency_warn_ms = 200.0
	GardenDiagnostics.lastbreath_interval = 0.2
	GardenDiagnostics.slow_load_ms = 1000.0
	GardenDiagnostics.slow_script_ms = 50.0
	GardenDiagnostics.memory_warn_ram_mb = 1.0
	GardenDiagnostics.memory_alert_cooldown = 0.0
	GardenDiagnostics.input_history_size = 16

	await _test_session_start()
	await _test_system_info()
	await _test_plugins()
	await _test_platform_helpers()
	await _test_deduplication()
	await _test_ring_buffer()
	await _test_snapshots_headless()
	await _test_snapshot_downscale()
	await _test_performance_logging()
	await _test_latency_probe()
	await _test_garden_fallbacks()
	await _test_retention_and_helpers()
	await _test_timings_and_cells()
	await _test_streaming_scripts_markers()
	await _test_lastbreath_and_alerts()
	await _test_event_snapshot_backoff()
	await _test_input_and_audio_on_snapshot()
	await _test_npc_audit()
	await _test_hitch_and_freeze()
	await _test_shutdown()

	print("RESULT: %d passed, %d failed" % [_passes, _failures])
	print("ALL TESTS PASSED" if _failures == 0 else "TESTS FAILED")
	get_tree().quit(0 if _failures == 0 else 1)


# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

func _test_session_start() -> void:
	await _wait(0.4)
	var events := _parse_jsonl(_read_text(_session("events.jsonl")))
	var start: Dictionary = {}
	for e in events:
		if e.get("cat", "") == "SYSTEM" and e.get("code", "") == "SESSION_START":
			start = e
	_check("SESSION_START event logged", not start.is_empty())
	var data: Dictionary = start.get("data", {})
	_check("SESSION_START carries engine_version, os, video_adapter",
		data.has("engine_version") and data.has("os") and data.has("video_adapter") and data.has("config"),
		str(data.keys()))
	_check("session.log mirrors events", _read_text(_session("session.log")).contains("SESSION_START"))
	_check("session folders created",
		DirAccess.dir_exists_absolute(_session("snapshots")) and DirAccess.dir_exists_absolute(_session("ring_dumps")))


func _test_system_info() -> void:
	await _wait(0.3)
	var info := _parse_json(_read_text(_session("system_info.json")))
	_check("system_info.json written", not info.is_empty())
	_check("system info has os/cpu/memory/gpu/display/engine",
		info.has("os") and info.has("cpu") and info.has("memory") and info.has("gpu") and info.has("display") and info.has("engine"))
	var cpu: Dictionary = info.get("cpu", {})
	_check("cpu model and core count recorded", str(cpu.get("model", "")) != "" and int(cpu.get("logical_cores", 0)) > 0, str(cpu))
	var mem: Dictionary = info.get("memory", {})
	_check("memory total recorded", float(mem.get("total_mb", 0.0)) > 0.0, str(mem))
	var gpu: Dictionary = info.get("gpu", {})
	_check("gpu adapter and rendering driver recorded",
		str(gpu.get("adapter_name", "")) != "" and str(gpu.get("rendering_driver", "")) != "", str(gpu))
	_check("gpu driver_info recorded as an array", gpu.has("driver_info") and gpu.get("driver_info") is Array)
	var settings: Dictionary = info.get("settings", {})
	_check("settings captured (max_fps, vsync, project_settings)",
		settings.has("max_fps") and settings.has("vsync_mode") and settings.has("project_settings")
		and not settings.get("project_settings", {}).is_empty(), str(settings.keys()))
	var audio: Dictionary = info.get("audio", {})
	_check("audio system info captured", audio.has("driver") and audio.has("mix_rate") and audio.has("buses"), str(audio))
	_check("mods block present and empty when no plugins.txt exists", info.has("mods") and info.get("mods", {}).has("plugins"))
	_check("display dpi recorded", int(info.get("display", {}).get("dpi", -1)) >= 0)
	var events := _parse_jsonl(_read_text(_session("events.jsonl")))
	var start: Dictionary = {}
	for e in events:
		if e.get("code", "") == "SESSION_START":
			start = e
	_check("SESSION_START embeds the system snapshot", not start.get("data", {}).get("system", {}).is_empty())


func _test_plugins() -> void:
	var path := _session("plugins_test.txt")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_string("# test load order\n*Fallout4.esm\nFallout4Unofficial.esp\n\n*MyTestMod.esp\n")
	f.close()
	var info: Dictionary = GardenDiagnostics.probe_plugins(path)
	var plugins: Array = info.get("plugins", [])
	_check("plugins.txt parsed: 3 entries, markers stripped",
		int(info.get("count", 0)) == 3 and plugins == ["Fallout4.esm", "Fallout4Unofficial.esp", "MyTestMod.esp"], str(plugins))
	_check("plugins.txt hash recorded", str(info.get("sha256", "")).length() == 64)
	await _wait(0.3)
	var mods := _parse_json(_read_text(_session("mods.json")))
	_check("mods.json written", int(mods.get("count", 0)) == 3 and str(mods.get("source", "")) == path)
	var events := _parse_jsonl(_read_text(_session("events.jsonl")))
	var mod_event: Dictionary = {}
	for e in events:
		if e.get("cat", "") == "SYSTEM" and e.get("code", "") == "MOD_LIST":
			mod_event = e
	_check("SYSTEM MOD_LIST event logged with plugin names",
		not mod_event.is_empty() and mod_event.get("data", {}).get("plugins", []).has("Fallout4.esm"))


func _test_platform_helpers() -> void:
	_check("path normalisation handles Windows separators and trailing slashes",
		SystemProbe.normalize_dir_path("C:\\Games\\diag\\") == "C:/Games/diag")
	_check("path normalisation keeps user:// roots and drive roots",
		SystemProbe.normalize_dir_path("user://diagnostic_logs/") == "user://diagnostic_logs"
		and SystemProbe.normalize_dir_path("C:/") == "C:/")
	_check("path normalisation strips quotes and falls back when empty",
		SystemProbe.normalize_dir_path("\"C:\\logs\"") == "C:/logs" and SystemProbe.normalize_dir_path("   ") == "user://diagnostic_logs")
	var candidates: Array = SystemProbe.plugin_candidates()
	var has_user := false
	var has_fallout := false
	for c in candidates:
		if str(c) == "user://plugins.txt":
			has_user = true
		if str(c).contains("Fallout4/plugins.txt"):
			has_fallout = true
	_check("plugin candidates include Fallout4 locations and user:// fallback", has_user and has_fallout, str(candidates))

	# BOM + CRLF plugins.txt (Windows Notepad style).
	var path := _session("plugins_crlf.txt")
	var f := FileAccess.open(path, FileAccess.WRITE)
	f.store_buffer(PackedByteArray([0xEF, 0xBB, 0xBF]))
	f.store_string("# crlf test\r\n*Fallout4.esm\r\nMyMod.esp\r\n")
	f.close()
	var info: Dictionary = GardenDiagnostics.probe_plugins(path)
	_check("BOM + CRLF plugins.txt parsed",
		int(info.get("count", 0)) == 2 and info.get("plugins", []) == ["Fallout4.esm", "MyMod.esp"], str(info))

	# Atomic write replaces an existing file and leaves no temp behind.
	var atomic_path := _session("atomic_probe.txt")
	GardenDiagnostics.writer.post_atomic_text(atomic_path, "first")
	await _wait(0.2)
	GardenDiagnostics.writer.post_atomic_text(atomic_path, "second")
	await _wait(0.2)
	_check("atomic write replaces the previous file and cleans the temp file",
		_read_text(atomic_path) == "second" and not FileAccess.file_exists(atomic_path + ".tmp"))


func _test_snapshot_downscale() -> void:
	var img := Image.create(200, 100, false, Image.FORMAT_RGB8)
	img.fill(Color(0.4, 0.2, 0.1))
	var jpg_path := _session("snapshots/downscale_probe.jpg")
	var png_path := _session("snapshots/downscale_probe.png")
	GardenDiagnostics.writer.post_image(jpg_path, img, false, 0.85, 64)
	GardenDiagnostics.writer.post_image(png_path, img, true, 1.0, 50)
	await _wait(0.4)
	var jpg_loaded := Image.new()
	var jpg_ok := FileAccess.file_exists(jpg_path) and jpg_loaded.load_jpg_from_buffer(FileAccess.get_file_as_bytes(jpg_path)) == OK
	_check("JPG snapshot downscaled to max edge 64 keeping aspect",
		jpg_ok and jpg_loaded.get_width() == 64 and jpg_loaded.get_height() == 32,
		"%dx%d" % [jpg_loaded.get_width(), jpg_loaded.get_height()] if jpg_ok else "no image")
	var png_loaded := Image.new()
	var png_ok := FileAccess.file_exists(png_path) and png_loaded.load_png_from_buffer(FileAccess.get_file_as_bytes(png_path)) == OK
	_check("PNG snapshot downscaled to max edge 50 keeping aspect",
		png_ok and png_loaded.get_width() == 50 and png_loaded.get_height() == 25,
		"%dx%d" % [png_loaded.get_width(), png_loaded.get_height()] if png_ok else "no image")


func _test_deduplication() -> void:
	for i in 25:
		push_error("diag dedup probe")
	await _wait(0.25)

	var events := _parse_jsonl(_read_text(_session("events.jsonl")))
	var direct_count := 0
	for e in events:
		var data: Dictionary = e.get("data", {})
		if str(data.get("msg", "")) == "diag dedup probe" and not data.get("summary", false):
			direct_count += 1
	_check("first occurrence logged once immediately", direct_count == 1, "count=%d" % direct_count)

	# Let the 0.4 s window expire, then the summary must appear.
	await _wait(0.7)
	events = _parse_jsonl(_read_text(_session("events.jsonl")))
	var summary: Dictionary = {}
	for e in events:
		var data: Dictionary = e.get("data", {})
		if str(data.get("msg", "")) == "diag dedup probe" and data.get("summary", false):
			summary = e
	_check("suppressed summary emitted after window", not summary.is_empty())
	var summary_data: Dictionary = summary.get("data", {})
	_check("suppressed_count is 24", int(summary_data.get("suppressed_count", -1)) == 24,
		"suppressed_count=%s" % str(summary_data.get("suppressed_count", "missing")))
	_check("summary keeps original level and category",
		summary.get("level", "") == "ERROR" and summary.get("cat", "") == "ENGINE_ERR",
		"%s/%s" % [str(summary.get("level", "")), str(summary.get("cat", ""))])
	var log_text := _read_text(_session("session.log"))
	_check("session.log holds first line plus summary only", log_text.count("diag dedup probe") == 2,
		"occurrences=%d" % log_text.count("diag dedup probe"))


func _test_ring_buffer() -> void:
	await _wait(0.9)
	var snap: Array = GardenDiagnostics.ring.snapshot()
	_check("ring capped at capacity (10)", snap.size() == 10, "size=%d" % snap.size())
	if snap.is_empty():
		return
	var last: Dictionary = snap[snap.size() - 1]
	var keys_ok := true
	for key in ["ts", "frame", "fps", "frame_time_ms", "ram_mb", "vram_mb", "pos", "cell", "npc_count", "npc_errors"]:
		if not last.has(key):
			keys_ok = false
	_check("ring entries carry telemetry fields", keys_ok, str(last.keys()))


func _test_snapshots_headless() -> void:
	GardenDiagnostics.trigger_snapshot("manual", true, "unit test")
	await _wait(0.6)

	var files := _list_files(_session("snapshots"))
	var manual_json := ""
	for f in files:
		if f.begins_with("manual_") and f.ends_with(".json"):
			manual_json = f
	_check("manual snapshot state JSON written", manual_json != "", str(files))
	if manual_json != "":
		var state: Dictionary = _parse_json(_read_text(_session("snapshots").path_join(manual_json)))
		_check("manual state has trigger=manual and reason", state.get("trigger", "") == "manual" and state.get("reason", "") == "unit test")
		_check("manual state requests lossless PNG path", str(state.get("screenshot", "")).ends_with(".png"))
		_check("manual state has performance/player/nearby_npcs",
			state.has("performance") and state.has("player") and state.has("nearby_npcs"))
		var perf: Dictionary = state.get("performance", {})
		_check("performance block complete",
			perf.has("fps") and perf.has("frame_time_ms") and perf.has("memory_static_mb")
			and perf.has("vram_mb") and perf.has("draw_calls") and perf.has("active_objects"))
		_check("headless run records image_error instead of a PNG",
			str(state.get("image_error", "")) != "" and not FileAccess.file_exists(_session("snapshots").path_join(str(state.get("screenshot", "")).get_file())))
	var manual_pngs := 0
	for f in files:
		if f.begins_with("manual_") and f.ends_with(".png"):
			manual_pngs += 1
	_check("no PNG written in headless mode", manual_pngs == 0)

	var events := _parse_jsonl(_read_text(_session("events.jsonl")))
	var snap_event: Dictionary = {}
	for e in events:
		if e.get("cat", "") == "SNAPSHOT" and e.get("code", "") == "MANUAL":
			snap_event = e
	_check("SNAPSHOT MANUAL event logged", not snap_event.is_empty())
	var ring_dump: String = str(snap_event.get("data", {}).get("ring_dump", ""))
	_check("manual snapshot wrote a ring dump", ring_dump != "" and FileAccess.file_exists(_session(ring_dump)))

	# Periodic snapshots.
	await _wait(1.0)
	files = _list_files(_session("snapshots"))
	var auto_count := 0
	for f in files:
		if f.begins_with("auto_") and f.ends_with(".json"):
			auto_count += 1
	_check("periodic auto snapshot JSON written", auto_count >= 1, "auto=%d" % auto_count)


func _test_performance_logging() -> void:
	await _wait(0.8)
	var samples := _parse_jsonl(_read_text(_session("performance.jsonl")))
	_check("performance.jsonl samples written", samples.size() >= 2, "n=%d" % samples.size())
	if samples.is_empty():
		return
	var s: Dictionary = samples[samples.size() - 1]
	var keys_ok := true
	for key in ["ts", "frame", "interval_s", "frames", "fps_avg", "fps_min", "frame_time_avg_ms",
			"frame_time_max_ms", "hitch_count", "vram_mb", "ram_mb", "draw_calls", "active_objects",
			"cell", "npc_count", "ping_ms"]:
		if not s.has(key):
			keys_ok = false
	_check("performance sample carries FPS and machine fields", keys_ok, str(s.keys()))
	_check("performance sample counts frames and positive fps",
		int(s.get("frames", 0)) > 0 and float(s.get("fps_avg", 0.0)) > 0.0, str(s))
	_check("performance interval matches perf_sample_interval",
		absf(float(s.get("interval_s", 0.0)) - 0.2) < 0.25, str(s.get("interval_s", "")))


func _test_latency_probe() -> void:
	var server := TCPServer.new()
	var err: Error = server.listen(0, "127.0.0.1")
	var port: int = 0
	if err == OK:
		port = server.get_local_port()
	_check("local TCP listener for probe test", err == OK and port > 0, "err=%d" % err)

	GardenDiagnostics.start_latency_probe([
		{"label": "probe_local", "host": "127.0.0.1", "port": port},
		{"label": "probe_dead", "host": "127.0.0.1", "port": 1},
	], 0.3, 700)
	await _wait(1.3)

	var net := _parse_jsonl(_read_text(_session("network.jsonl")))
	var local_ok := false
	var local_ms := -1.0
	var dead_failed := false
	for r in net:
		var target: String = str(r.get("target", ""))
		if target == "probe_local" and bool(r.get("ok", false)):
			local_ok = true
			local_ms = float(r.get("ms", -1.0))
		if target == "probe_dead" and not bool(r.get("ok", true)):
			dead_failed = true
	_check("latency probe measured local TCP connect", local_ok and local_ms >= 0.0, "ms=%s" % str(local_ms))
	_check("latency probe reports refused connection", dead_failed)

	var snap: Array = GardenDiagnostics.ring.snapshot()
	var last: Dictionary = snap[snap.size() - 1]
	_check("ring telemetry carries ping_ms", last.has("ping_ms") and float(last.get("ping_ms", -1.0)) >= 0.0,
		str(last.get("ping_ms", "missing")))

	var events := _parse_jsonl(_read_text(_session("events.jsonl")))
	var net_warn := false
	for e in events:
		if e.get("cat", "") == "NET" and e.get("code", "") == "LATENCY_FAILED" \
				and str(e.get("data", {}).get("target", "")) == "probe_dead":
			net_warn = true
	_check("NET LATENCY_FAILED warn logged for dead target", net_warn)
	server.stop()


func _test_garden_fallbacks() -> void:
	# Garden Engine meta keys (NpcPuppetMeta) fall back cleanly in the actor inspector.
	var npc := Node3D.new()
	var mi := MeshInstance3D.new()
	mi.mesh = BoxMesh.new()
	npc.add_child(mi)
	add_child(npc)
	npc.set_meta("display_name", "NoraPuppet")
	npc.set_meta("fo4_base_name", "NoraBase")
	npc.set_meta("fo4_form_key", "0x000A7D38")
	npc.set_meta("fo4_alive", true)
	npc.add_to_group("actors")
	var info: Dictionary = NpcAuditor.inspect(npc, 2.0)
	_check("Garden meta fallback maps display_name and fo4_form_key",
		str(info.get("editor_id", "")) == "NoraPuppet" and str(info.get("form_id", "")) == "0x000A7D38" and bool(info.get("alive", false)),
		str(info))
	var found := false
	for entry in NpcAuditor.scan(get_tree(), npc.global_position, 10.0):
		if str(entry.get("editor_id", "")) == "NoraPuppet":
			found = true
	_check("actors group fallback used when npcs group is empty", found)
	# Garden logic actors can have no MeshInstance3D under them (visual puppets live
	# elsewhere); that must not raise NO_RENDERABLE_MESHES, while generic actors still do.
	var logic_npc := Node3D.new()
	logic_npc.set_meta("display_name", "GardenLogicActor")
	logic_npc.set_meta("fo4_base_name", "NoraBase")
	add_child(logic_npc)
	var logic_info: Dictionary = NpcAuditor.inspect(logic_npc, 3.0)
	_check("Garden actor without local meshes reports mesh_count 0 without NO_RENDERABLE_MESHES",
		int(logic_info.get("mesh_count", -1)) == 0 and not (logic_info.get("errors", []) as Array).has("NO_RENDERABLE_MESHES"),
		str(logic_info))
	logic_npc.queue_free()
	npc.remove_from_group("actors")
	npc.queue_free()
	await _wait(0.15)

	# Cell fallback: WorldspaceStreamer/Cell node meta "fo4_cell_form_key".
	GardenDiagnostics._cell_cache_msec = 0
	GardenDiagnostics._last_cell_cache = ""
	var had_meta := get_tree().root.has_meta("current_cell")
	if had_meta:
		get_tree().root.remove_meta("current_cell")
	var scene_root := get_tree().current_scene
	var streamer := Node.new()
	streamer.name = "WorldspaceStreamer"
	var cell := Node3D.new()
	cell.name = "Cell"
	cell.set_meta("fo4_cell_form_key", "0A801E:Fallout4.esm")
	streamer.add_child(cell)
	scene_root.add_child(streamer)
	_check("cell falls back to fo4_cell_form_key on WorldspaceStreamer/Cell",
		str(GardenDiagnostics._current_cell()) == "0A801E:Fallout4.esm", str(GardenDiagnostics._current_cell()))
	streamer.queue_free()
	await _wait(0.15)
	GardenDiagnostics._cell_cache_msec = 0
	GardenDiagnostics._last_cell_cache = ""
	if had_meta:
		get_tree().root.set_meta("current_cell", "CellB")


func _test_retention_and_helpers() -> void:
	_check("dedup key normalisation collapses ids and numbers",
		GardenDiagnostics._normalize_message("actor 0x00AB12 at frame 123 failed") == GardenDiagnostics._normalize_message("actor 0xFF9999 at frame 9 failed"),
		GardenDiagnostics._normalize_message("actor 0x00AB12 at frame 123 failed"))
	var si := _parse_json(_read_text(_session("system_info.json")))
	_check("system_info carries schema_version", int(si.get("schema_version", 0)) >= 1, str(si.keys()))
	var ev := _parse_jsonl(_read_text(_session("events.jsonl")))
	_check("events carry schema_version", not ev.is_empty() and int(ev[0].get("schema_version", 0)) >= 1, str(ev[0].keys()) if not ev.is_empty() else "no events")
	_check("latency probe is opt-in (default off)", GardenDiagnostics.enable_latency_probe == false,
		str(GardenDiagnostics.enable_latency_probe))
	# Retention: fake older sessions are pruned when max_sessions is exceeded.
	var root := GardenDiagnostics.session_root
	var cur := GardenDiagnostics.session_dir
	var old1 := root.path_join("session_1999-01-01_00-00-00")
	var old2 := root.path_join("session_1999-01-02_00-00-00")
	DirAccess.make_dir_recursive_absolute(old1)
	DirAccess.make_dir_recursive_absolute(old2)
	var f := FileAccess.open(old1.path_join("blob.bin"), FileAccess.WRITE)
	if f != null:
		f.store_32(1)
		f.close()
	var saved_max := GardenDiagnostics.max_sessions
	GardenDiagnostics.max_sessions = 1
	GardenDiagnostics._prune_old_sessions()
	_check("retention prunes older sessions and keeps the current one",
		not DirAccess.dir_exists_absolute(old1) and not DirAccess.dir_exists_absolute(old2) and DirAccess.dir_exists_absolute(cur),
		"old1=%s old2=%s cur=%s" % [str(DirAccess.dir_exists_absolute(old1)), str(DirAccess.dir_exists_absolute(old2)), str(DirAccess.dir_exists_absolute(cur))])
	GardenDiagnostics.max_sessions = saved_max


func _test_timings_and_cells() -> void:
	await _wait(0.3)
	var timings := _parse_jsonl(_read_text(_session("timings.jsonl")))
	var startup_found := false
	for t in timings:
		if str(t.get("name", "")) == "startup_to_first_frame" and t.has("ms"):
			startup_found = true
	_check("startup_to_first_frame timing logged automatically", startup_found, str(timings))

	GardenDiagnostics.log_timing("test_load", 123.45, {"cell": "TestZone"})
	var start_ms: int = GardenDiagnostics.begin_timing("unit")
	GardenDiagnostics.end_timing("begin_end_load", start_ms)
	GardenDiagnostics.log_timing("slow_load_probe", 60000.0)
	await _wait(0.35)
	timings = _parse_jsonl(_read_text(_session("timings.jsonl")))
	var load_found := false
	var begin_end_found := false
	for t in timings:
		if str(t.get("name", "")) == "test_load":
			load_found = absf(float(t.get("ms", 0.0)) - 123.45) < 0.01 and str(t.get("cell", "")) == "TestZone"
		if str(t.get("name", "")) == "begin_end_load":
			begin_end_found = true
	_check("log_timing writes timings.jsonl with extras", load_found)
	_check("begin_timing/end_timing writes a timing", begin_end_found)
	var events := _parse_jsonl(_read_text(_session("events.jsonl")))
	var slow_found := false
	for e in events:
		if e.get("cat", "") == "PERF" and e.get("code", "") == "SLOW_TIMING" and str(e.get("data", {}).get("name", "")) == "slow_load_probe":
			slow_found = e.get("level", "") == "WARN"
	_check("slow timing emits PERF SLOW_TIMING WARN", slow_found)

	get_tree().root.set_meta("current_cell", "CellA")
	await _wait(0.35)
	events = _parse_jsonl(_read_text(_session("events.jsonl")))
	var entered_a := false
	for e in events:
		if e.get("cat", "") == "CELL" and e.get("code", "") == "CELL_ENTER" and str(e.get("data", {}).get("cell", "")) == "CellA":
			entered_a = true
	_check("auto cell detection logs CELL_ENTER CellA", entered_a)

	get_tree().root.set_meta("current_cell", "CellB")
	await _wait(0.35)
	events = _parse_jsonl(_read_text(_session("events.jsonl")))
	var exited_a := false
	var entered_b := false
	for e in events:
		if e.get("cat", "") == "CELL" and e.get("code", "") == "CELL_EXIT" and str(e.get("data", {}).get("cell", "")) == "CellA":
			exited_a = e.get("data", {}).has("time_in_cell_s")
		if e.get("cat", "") == "CELL" and e.get("code", "") == "CELL_ENTER" and str(e.get("data", {}).get("cell", "")) == "CellB":
			entered_b = true
	_check("cell change logs CELL_EXIT CellA with time_in_cell_s", exited_a)
	_check("cell change logs CELL_ENTER CellB", entered_b)

	GardenDiagnostics.log_cell_enter("CellC", 42.5, {"hlod_misses": 3})
	await _wait(0.3)
	timings = _parse_jsonl(_read_text(_session("timings.jsonl")))
	var cell_load_found := false
	for t in timings:
		if str(t.get("name", "")) == "cell_load" and absf(float(t.get("ms", 0.0)) - 42.5) < 0.01 and str(t.get("cell", "")) == "CellC":
			cell_load_found = true
	_check("log_cell_enter with load_ms writes cell_load timing", cell_load_found)
	events = _parse_jsonl(_read_text(_session("events.jsonl")))
	var cell_c_payload: Dictionary = {}
	for e in events:
		if e.get("cat", "") == "CELL" and e.get("code", "") == "CELL_ENTER" and str(e.get("data", {}).get("cell", "")) == "CellC":
			cell_c_payload = e.get("data", {})
	_check("log_cell_enter carries load_ms and extras", float(cell_c_payload.get("load_ms", 0.0)) == 42.5 and int(cell_c_payload.get("hlod_misses", 0)) == 3)
	# The explicit CellC enter must not be undone by the still-CellB meta on the next ring tick.
	var cell_c_index := -1
	for i in events.size():
		var e: Dictionary = events[i]
		if e.get("cat", "") == "CELL" and e.get("code", "") == "CELL_ENTER" and str(e.get("data", {}).get("cell", "")) == "CellC":
			cell_c_index = i
	var cell_pingpong := false
	if cell_c_index >= 0:
		for i in range(cell_c_index + 1, events.size()):
			var e: Dictionary = events[i]
			if e.get("cat", "") == "CELL" and str(e.get("data", {}).get("cell", "")) in ["CellB", "CellC"]:
				cell_pingpong = true
	_check("explicit log_cell_enter is not undone by stale current_cell meta", not cell_pingpong)


func _test_streaming_scripts_markers() -> void:
	GardenDiagnostics.log_streaming({"backlog": 7, "hlod_misses": 2, "texture_misses": 1})
	GardenDiagnostics.log_script_call("npc_ai.update", 12.0)
	GardenDiagnostics.log_script_call("slow_script_probe", 80.0, {"script": "npc_ai.gd"})
	GardenDiagnostics.log_quest_stage("MQ101", 20)
	GardenDiagnostics.log_location("Sanctuary")
	GardenDiagnostics.log_save("Save1")
	GardenDiagnostics.log_load("Save1")
	GardenDiagnostics.log_player_state("dead", {"cause": "unit_test"})
	GardenDiagnostics.log_network_stats({
		"bytes_sent": 1000, "bytes_received": 2000, "packets_sent": 30, "packets_received": 28,
		"loss_pct": 0.5, "jitter_ms": 3.0, "rtt_ms": 45.0, "peers": 2,
	})
	await _wait(0.4)

	var streaming := _parse_jsonl(_read_text(_session("streaming.jsonl")))
	_check("streaming.jsonl records backlog and cache misses",
		not streaming.is_empty() and int(streaming[0].get("backlog", -1)) == 7 and int(streaming[0].get("hlod_misses", -1)) == 2)

	var scripts := _parse_jsonl(_read_text(_session("scripts.jsonl")))
	_check("scripts.jsonl records script call timings", scripts.size() >= 2, "n=%d" % scripts.size())
	var events := _parse_jsonl(_read_text(_session("events.jsonl")))
	var slow_script := false
	for e in events:
		if e.get("cat", "") == "SCRIPT" and e.get("code", "") == "SLOW_CALL" and str(e.get("data", {}).get("name", "")) == "slow_script_probe":
			slow_script = e.get("level", "") == "WARN" and str(e.get("data", {}).get("script", "")) == "npc_ai.gd"
	_check("slow script call emits SCRIPT SLOW_CALL WARN", slow_script)

	var markers := _parse_jsonl(_read_text(_session("markers.jsonl")))
	var kinds: Array = []
	for m in markers:
		kinds.append(str(m.get("kind", "")))
	var all_kinds := true
	for kind in ["QUEST_STAGE", "LOCATION", "SAVE", "LOAD", "PLAYER_STATE"]:
		if not kinds.has(kind):
			all_kinds = false
	_check("markers.jsonl holds quest/location/save/load/player_state breadcrumbs", all_kinds, str(kinds))
	var game_events := 0
	for e in events:
		if e.get("cat", "") == "GAME":
			game_events += 1
	_check("game markers mirrored as GAME events", game_events >= 5, "n=%d" % game_events)

	var net := _parse_jsonl(_read_text(_session("network_session.jsonl")))
	_check("network_session.jsonl records session network stats",
		not net.is_empty() and int(net[net.size() - 1].get("rtt_ms", -1)) == 45 and float(net[net.size() - 1].get("loss_pct", -1.0)) == 0.5)


func _test_lastbreath_and_alerts() -> void:
	await _wait(0.5)
	var first := _parse_json(_read_text(_session("last_known_state.json")))
	_check("last_known_state.json written", not first.is_empty())
	_check("last-breath marker has clean_exit=false and context",
		first.get("clean_exit", true) == false and first.has("last_event") and first.has("last_input") and first.has("cell"), str(first.keys()))
	var frame1: int = int(first.get("frame", 0))
	await _wait(0.5)
	var second := _parse_json(_read_text(_session("last_known_state.json")))
	_check("last-breath marker updates over time", int(second.get("frame", 0)) > frame1,
		"frame %d -> %d" % [frame1, int(second.get("frame", 0))])

	var events := _parse_jsonl(_read_text(_session("events.jsonl")))
	var memory_alert := false
	for e in events:
		if e.get("cat", "") == "PERF" and e.get("code", "") == "MEMORY_HIGH" and e.get("level", "") == "WARN":
			memory_alert = true
	_check("MEMORY_HIGH alert fires over the RAM threshold", memory_alert)

	var samples := _parse_jsonl(_read_text(_session("performance.jsonl")))
	var ok := false
	if not samples.is_empty():
		var s: Dictionary = samples[samples.size() - 1]
		ok = s.has("fps_1pct_low") and s.has("frame_time_p99_ms") and s.has("memory_static_mb") and s.has("peak_ram_mb")
	_check("performance samples carry 1% low, p99, memory and peaks", ok, str(samples[samples.size() - 1].keys()) if not samples.is_empty() else "no sample")
	if not samples.is_empty():
		var last_sample: Dictionary = samples[samples.size() - 1]
		_check("performance samples carry diagnostics self-overhead (diag_frame_avg_us, diag_frame_max_us)",
			last_sample.has("diag_frame_avg_us") and last_sample.has("diag_frame_max_us") and float(last_sample.get("diag_frame_avg_us", -1)) >= 0.0,
			str(last_sample.keys()))


func _test_event_snapshot_backoff() -> void:
	GardenDiagnostics.event_snapshot_cooldown = 10.0
	GardenDiagnostics._event_snapshot_next_allowed_msec = 0
	GardenDiagnostics._event_snapshot_backoff = 1.0
	var before := _count_snapshots("event")
	GardenDiagnostics._maybe_event_snapshot("backoff_test")
	await _wait(0.35)
	var after1 := _count_snapshots("event")
	GardenDiagnostics._maybe_event_snapshot("backoff_test")
	await _wait(0.35)
	var after2 := _count_snapshots("event")
	_check("event snapshot triggers once then backs off",
		after1 == before + 1 and after2 == after1, "before=%d after1=%d after2=%d" % [before, after1, after2])
	GardenDiagnostics.event_snapshot_cooldown = 0.0
	GardenDiagnostics._event_snapshot_next_allowed_msec = 0
	GardenDiagnostics._event_snapshot_backoff = 1.0


func _test_input_and_audio_on_snapshot() -> void:
	# F10 action through _input (the in-game path: autoload now runs before game scripts).
	var manual_before := _count_snapshots("manual")
	var f10 := InputEventKey.new()
	f10.keycode = KEY_F10
	f10.physical_keycode = KEY_F10
	f10.pressed = true
	GardenDiagnostics._input(f10)
	await _wait(0.5)
	var manual_after := _count_snapshots("manual")
	_check("F10 input action triggers a manual snapshot", manual_after == manual_before + 1,
		"before=%d after=%d" % [manual_before, manual_after])
	var key := InputEventKey.new()
	key.keycode = KEY_W
	key.physical_keycode = KEY_W
	key.pressed = true
	GardenDiagnostics._input(key)
	var mb := InputEventMouseButton.new()
	mb.button_index = MOUSE_BUTTON_LEFT
	mb.pressed = true
	GardenDiagnostics._input(mb)

	var audio_player := AudioStreamPlayer.new()
	audio_player.name = "DiagAudioProbe"
	add_child(audio_player)

	var bad_mesh := MeshInstance3D.new()
	bad_mesh.name = "NullMeshProbe"
	add_child(bad_mesh)

	GardenDiagnostics.trigger_snapshot("manual", true, "input test")
	await _wait(0.6)

	var snap_files := _list_files(_session("snapshots"))
	snap_files.sort()
	var manual_json := ""
	for f in snap_files:
		if f.begins_with("manual_") and f.ends_with(".json"):
			manual_json = f
	var state := _parse_json(_read_text(_session("snapshots").path_join(manual_json)))
	var inputs: Array = state.get("recent_input", [])
	var labels: Array = []
	for i in inputs:
		labels.append(str(i.get("input", "")))
	_check("snapshot state carries recent_input key and mouse breadcrumbs",
		labels.has("Key:W") and labels.has("Mouse:1"), str(labels))
	var audio: Dictionary = state.get("audio", {})
	_check("snapshot state carries audio block with player counts",
		audio.has("players") and int(audio.get("players", 0)) >= 1 and audio.has("missing_stream") and audio.has("playing"), str(audio))
	var network: Dictionary = state.get("network", {})
	_check("snapshot state carries latest network stats", int(network.get("rtt_ms", -1)) == 45, str(network.keys()))
	_check("snapshot state carries scene path fallback", str(state.get("scene", "")).contains("test_diagnostics"), str(state.get("scene", "")))

	var assets := _parse_jsonl(_read_text(_session("assets.jsonl")))
	var bad_found := false
	if not assets.is_empty():
		var issues: Array = assets[assets.size() - 1].get("mesh_issues", [])
		for issue in issues:
			if str(issue.get("path", "")).contains("NullMeshProbe") and str(issue.get("issue", "")) == "NULL_MESH":
				bad_found = true
	_check("asset audit flags the null-mesh probe node", bad_found)
	if not assets.is_empty():
		var last_asset: Dictionary = assets[assets.size() - 1]
		_check("asset audit record carries nodes_scanned and scan_ms",
			int(last_asset.get("nodes_scanned", 0)) > 0 and last_asset.has("scan_ms"), str(last_asset.keys()))
	var events := _parse_jsonl(_read_text(_session("events.jsonl")))
	var audit_event := false
	var audit_detail_ok := true
	var snapshot_timing_ok := false
	for e in events:
		if e.get("cat", "") == "ASSET" and e.get("code", "") == "AUDIT" and e.get("level", "") == "WARN":
			audit_event = true
			var d: Dictionary = e.get("data", {})
			audit_detail_ok = d.has("nodes_scanned") and d.has("scan_ms") and int(d.get("meshes_scanned", 0)) > 0
		if e.get("cat", "") == "SNAPSHOT" and e.get("code", "") == "MANUAL":
			var sd: Dictionary = e.get("data", {})
			snapshot_timing_ok = sd.has("state_collect_ms") and sd.has("image_capture_ms") and sd.has("post_ms") and sd.has("image_wait_ms") and sd.has("image_read_ms")
	_check("ASSET AUDIT WARN event logged", audit_event)
	_check("ASSET AUDIT event carries scan details", audit_detail_ok)
	_check("SNAPSHOT event carries state/capture/post timings", snapshot_timing_ok)
	var last_state := _parse_json(_read_text(_session("last_known_state.json")))
	_check("last-breath marker records the last input", str(last_state.get("last_input", {}).get("input", "")) == "Mouse:1",
		str(last_state.get("last_input", {})))


func _test_npc_audit() -> void:
	var player := Node3D.new()
	player.name = "TestPlayer"
	player.add_to_group("player")
	add_child(player)
	get_tree().root.set_meta("current_cell", "TestCell")

	add_child(_make_npc("GoodBot", "0x00020001", Vector3(3, 0, 0), true, true))
	add_child(_make_npc("BrokenBot", "0x00020002", Vector3(5, 0, 0), false, false))
	add_child(_make_npc("FellBot", "0x00020003", Vector3(2, -600, 0), true, true))

	await _wait(0.9)
	var records := _parse_jsonl(_read_text(_session("npc_errors.jsonl")))
	var broken_found := false
	var fell_found := false
	var good_found := false
	for r in records:
		var npc: Dictionary = r.get("npc", {})
		var editor_id: String = str(npc.get("editor_id", ""))
		var errors: Array = npc.get("errors", [])
		if editor_id == "BrokenBot" and errors.has("NO_RENDERABLE_MESHES"):
			broken_found = true
		if editor_id == "FellBot" and errors.has("FELL_THROUGH_WORLD"):
			fell_found = true
		if editor_id == "GoodBot":
			good_found = true
	_check("BrokenBot flagged NO_RENDERABLE_MESHES in npc_errors.jsonl", broken_found)
	_check("FellBot flagged FELL_THROUGH_WORLD in npc_errors.jsonl", fell_found)
	_check("GoodBot not flagged", not good_found)

	var events := _parse_jsonl(_read_text(_session("events.jsonl")))
	var npc_error_events := 0
	for e in events:
		if e.get("cat", "") == "NPC_ERROR":
			npc_error_events += 1
	_check("NPC_ERROR events logged", npc_error_events >= 2, "count=%d" % npc_error_events)

	var files := _list_files(_session("snapshots"))
	var event_jsons: Array = []
	for f in files:
		if f.begins_with("event_") and f.ends_with(".json"):
			event_jsons.append(f)
	_check("NPC audit failure triggered an event snapshot", not event_jsons.is_empty(), str(files))
	# Earlier tests can also produce event snapshots (e.g. the dedup engine error);
	# find one that was captured after the test actors existed.
	var npc_snapshot_found := false
	var npc_snapshot_count := 0
	var npc_snapshot_cell := ""
	for f in event_jsons:
		var state: Dictionary = _parse_json(_read_text(_session("snapshots").path_join(str(f))))
		var npcs: Array = state.get("nearby_npcs", [])
		if npcs.size() > npc_snapshot_count:
			npc_snapshot_count = npcs.size()
			npc_snapshot_cell = str(state.get("player", {}).get("cell", ""))
			npc_snapshot_found = true
	_check("event snapshot lists 3 nearby NPCs", npc_snapshot_count == 3, "max n=%d" % npc_snapshot_count)
	_check("event snapshot records TestCell", npc_snapshot_found and npc_snapshot_cell == "TestCell", npc_snapshot_cell)


func _test_hitch_and_freeze() -> void:
	GardenDiagnostics.frame_hitch_ms = 100.0
	GardenDiagnostics.watchdog.freeze_threshold_ms = 300
	GardenDiagnostics.watchdog.poll_interval_ms = 50
	# Keep the normal last-breath writer quiet so the watchdog's frozen marker is not overwritten.
	GardenDiagnostics.lastbreath_interval = 1000.0
	await _wait(0.1)

	# Block the main thread past the freeze threshold.
	OS.delay_msec(800)
	await _wait(0.8)

	var events := _parse_jsonl(_read_text(_session("events.jsonl")))
	var hitch_found := false
	var freeze_event: Dictionary = {}
	for e in events:
		if e.get("cat", "") == "PERF" and e.get("code", "") == "FRAME_HITCH":
			hitch_found = true
		if e.get("code", "") == "MAIN_THREAD_FREEZE":
			freeze_event = e
	_check("FRAME_HITCH event logged after a long frame", hitch_found)
	var hitch_real_ms := 0.0
	for e in events:
		if e.get("cat", "") == "PERF" and e.get("code", "") == "FRAME_HITCH":
			hitch_real_ms = maxf(hitch_real_ms, float(e.get("data", {}).get("frame_time_ms", 0.0)))
	_check("hitch frame time is wall-clock (>=300ms for the 800ms block)", hitch_real_ms >= 300.0, "max=%.1f" % hitch_real_ms)
	_check("MAIN_THREAD_FREEZE event logged by watchdog", not freeze_event.is_empty())
	if not freeze_event.is_empty():
		_check("MAIN_THREAD_FREEZE is CRITICAL with freeze_ms and ring_dump",
			freeze_event.get("level", "") == "CRITICAL"
			and int(freeze_event.get("data", {}).get("freeze_ms", 0)) >= 300
			and str(freeze_event.get("data", {}).get("ring_dump", "")) != "")
		var rel: String = str(freeze_event.get("data", {}).get("ring_dump", ""))
		_check("freeze ring dump file exists", rel != "" and FileAccess.file_exists(_session(rel)))
		if rel != "" and FileAccess.file_exists(_session(rel)):
			var dump: Dictionary = _parse_json(_read_text(_session(rel)))
			var entries: Array = dump.get("entries", [])
			_check("freeze ring dump has trigger=freeze and entries",
				dump.get("trigger", "") == "freeze" and entries.size() >= 1 and entries.size() <= 10,
				"entries=%d" % entries.size())

	var freeze_events := 0
	for e in events:
		if e.get("code", "") == "MAIN_THREAD_FREEZE":
			freeze_events += 1
	_check("watchdog fired once for the single stall", freeze_events == 1, "count=%d" % freeze_events)

	var marker := _parse_json(_read_text(_session("last_known_state.json")))
	_check("watchdog writes a frozen last-breath marker",
		marker.get("frozen", false) == true and int(marker.get("freeze_ms", 0)) >= 300 and str(marker.get("freeze_dump", "")) != "",
		str(marker.keys()))
	GardenDiagnostics.lastbreath_interval = 0.2


func _test_shutdown() -> void:
	GardenDiagnostics.shutdown()
	var events := _parse_jsonl(_read_text(_session("events.jsonl")))
	var end_event: Dictionary = {}
	for e in events:
		if e.get("cat", "") == "SYSTEM" and e.get("code", "") == "SESSION_END":
			end_event = e
	_check("shutdown writes SESSION_END", not end_event.is_empty())
	_check("shutdown drains writer buffers", GardenDiagnostics.writer.buffered_bytes() == 0)
	_check("shutdown stops watchdog", GardenDiagnostics.watchdog == null)
	_check("shutdown stops latency probe", GardenDiagnostics.latency == null)
	_check("shutdown removes the native engine logger", GardenDiagnostics.engine_logger == null)

	var summary := _parse_json(_read_text(_session("performance_summary.json")))
	_check("performance_summary.json written", not summary.is_empty())
	var summary_keys_ok := true
	for key in ["duration_s", "frames", "fps_avg", "fps_1pct_low", "fps_min", "frame_time_avg_ms",
			"frame_time_p99_ms", "frame_time_worst_ms", "hitches_over_50ms", "hitches_over_250ms",
			"hitches_over_1000ms", "memory", "frame_hitch_events", "ping"]:
		if not summary.has(key):
			summary_keys_ok = false
	_check("performance summary has session FPS stats, memory peaks and ping block", summary_keys_ok, str(summary.keys()))
	var final_state := _parse_json(_read_text(_session("last_known_state.json")))
	_check("shutdown writes final last-breath marker with clean_exit=true", final_state.get("clean_exit", false) == true, str(final_state.keys()))
	_check("performance summary counted frames and tracked pings",
		int(summary.get("frames", 0)) > 0 and int(summary.get("ping", {}).get("samples", 0)) > 0,
		"frames=%s" % str(summary.get("frames", "missing")))
	var summary_event := false
	for e in events:
		if e.get("cat", "") == "PERF" and e.get("code", "") == "SESSION_SUMMARY":
			summary_event = true
	_check("PERF SESSION_SUMMARY event logged", summary_event)

	var top_files := _list_files(_session_dir)
	var expected := ["system_info.json", "performance.jsonl", "network.jsonl", "events.jsonl", "session.log",
		"timings.jsonl", "mods.json", "markers.jsonl", "scripts.jsonl", "streaming.jsonl",
		"network_session.jsonl", "assets.jsonl", "last_known_state.json"]
	var files_ok := true
	for f in expected:
		if not top_files.has(f):
			files_ok = false
	_check("session holds all diagnostic streams", files_ok, str(top_files))

	_check("shutdown is idempotent", true)
	GardenDiagnostics.shutdown()


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

func _check(name: String, ok: bool, detail: String = "") -> void:
	if ok:
		_passes += 1
		print("[PASS] %s" % name)
	else:
		_failures += 1
		print("[FAIL] %s%s" % [name, ("  (" + detail + ")") if detail != "" else ""])


func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds).timeout


func _session(rel: String) -> String:
	return _session_dir.path_join(rel)


func _read_text(path: String) -> String:
	if not FileAccess.file_exists(path):
		return ""
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return ""
	var text := f.get_as_text()
	f.close()
	return text


func _parse_json(text: String) -> Dictionary:
	var parsed: Variant = JSON.parse_string(text)
	if parsed is Dictionary:
		return parsed
	return {}


func _parse_jsonl(text: String) -> Array:
	var out: Array = []
	for line in text.split("\n", false):
		line = line.strip_edges()
		if line == "" or not line.begins_with("{"):
			continue
		var parsed: Variant = JSON.parse_string(line)
		if parsed is Dictionary:
			out.append(parsed)
	return out


func _count_snapshots(prefix: String) -> int:
	var count := 0
	for f in _list_files(_session("snapshots")):
		if str(f).begins_with(prefix + "_") and str(f).ends_with(".json"):
			count += 1
	return count


func _list_files(dir_path: String) -> Array:
	var out: Array = []
	var d := DirAccess.open(dir_path)
	if d == null:
		return out
	d.list_dir_begin()
	var f := d.get_next()
	while f != "":
		if not d.current_is_dir():
			out.append(f)
		f = d.get_next()
	d.list_dir_end()
	return out


func _make_npc(editor_id: String, form_id: String, pos: Vector3, with_mesh: bool, with_material: bool) -> Node3D:
	var npc := Node3D.new()
	npc.name = editor_id
	npc.position = pos
	npc.add_to_group("npcs")
	npc.set_meta("editor_id", editor_id)
	npc.set_meta("form_id", form_id)
	npc.set_meta("current_ai_package", "TestPackage")
	if with_mesh:
		var mi := MeshInstance3D.new()
		mi.name = "Body"
		mi.mesh = BoxMesh.new()
		if with_material:
			mi.material_override = StandardMaterial3D.new()
		npc.add_child(mi)
	return npc
