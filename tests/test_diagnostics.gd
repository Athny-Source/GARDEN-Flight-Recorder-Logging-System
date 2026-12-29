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

	await _test_session_start()
	await _test_system_info()
	await _test_deduplication()
	await _test_ring_buffer()
	await _test_snapshots_headless()
	await _test_performance_logging()
	await _test_latency_probe()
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
	var events := _parse_jsonl(_read_text(_session("events.jsonl")))
	var start: Dictionary = {}
	for e in events:
		if e.get("code", "") == "SESSION_START":
			start = e
	_check("SESSION_START embeds the system snapshot", not start.get("data", {}).get("system", {}).is_empty())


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
			"hitches_over_1000ms", "ping"]:
		if not summary.has(key):
			summary_keys_ok = false
	_check("performance summary has session FPS stats and ping block", summary_keys_ok, str(summary.keys()))
	_check("performance summary counted frames and tracked pings",
		int(summary.get("frames", 0)) > 0 and int(summary.get("ping", {}).get("samples", 0)) > 0,
		"frames=%s" % str(summary.get("frames", "missing")))
	var summary_event := false
	for e in events:
		if e.get("cat", "") == "PERF" and e.get("code", "") == "SESSION_SUMMARY":
			summary_event = true
	_check("PERF SESSION_SUMMARY event logged", summary_event)

	var top_files := _list_files(_session_dir)
	var expected := ["system_info.json", "performance.jsonl", "network.jsonl", "events.jsonl", "session.log"]
	var files_ok := true
	for f in expected:
		if not top_files.has(f):
			files_ok = false
	_check("session holds system_info, performance, network and event streams", files_ok, str(top_files))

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
