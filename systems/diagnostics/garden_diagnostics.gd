extends Node

## GARDEN: Flight Recorder & Logging System (autoload singleton).
##
## Always-on, low-overhead diagnostic layer for Garden Engine:
##   - native Logger hook (push_error, push_warning, runtime errors, shader warnings) with
##     5-second deduplication and suppressed_count summaries
##   - buffered background disk I/O (32 KB or 2 s, forced on ERROR)
##   - 60-second telemetry ring buffer in RAM, dumped on errors, hitches, F10 and freezes
##   - periodic JPG, event JPG, manual PNG snapshots paired with full state JSON
##   - nearby NPC scanner and auditor (2 s) with a dedicated npc_errors.jsonl stream
##   - main-thread freeze watchdog (3 s) running on its own thread
##
## Session layout under user://diagnostic_logs/session_YYYY-MM-DD_HH-MM-SS/:
##   events.jsonl, session.log, npc_errors.jsonl, ring_dumps/, snapshots/

const WriterScript = preload("res://systems/diagnostics/diagnostic_writer.gd")
const LoggerScript = preload("res://systems/diagnostics/garden_engine_logger.gd")
const DedupScript = preload("res://systems/diagnostics/error_deduplicator.gd")
const RingScript = preload("res://systems/diagnostics/telemetry_ring_buffer.gd")
const WatchdogScript = preload("res://systems/diagnostics/freeze_watchdog.gd")
const NpcAuditorScript = preload("res://systems/diagnostics/npc_auditor.gd")
const SystemProbeScript = preload("res://systems/diagnostics/system_probe.gd")
const PerfTrackerScript = preload("res://systems/diagnostics/performance_tracker.gd")
const LatencyProbeScript = preload("res://systems/diagnostics/latency_probe.gd")

# --- Configuration ---------------------------------------------------------
@export var session_root: String = "user://diagnostic_logs"
@export var auto_screenshot_interval: float = 10.0
@export var npc_scan_interval: float = 2.0
@export var npc_scan_radius: float = 50.0
@export var snapshot_action: StringName = &"diag_snapshot"
@export var use_jpg_for_auto: bool = true
@export var snapshot_jpg_quality: float = 0.85
@export var ring_interval: float = 1.0
@export var ring_capacity: int = 60
@export var dedup_window: float = 5.0
@export var flush_bytes: int = 32768
@export var flush_interval: float = 2.0
@export var frame_hitch_ms: float = 50.0
@export var event_snapshot_cooldown: float = 5.0
@export var enable_watchdog: bool = true
@export var freeze_threshold_ms: int = 3000
@export var watchdog_poll_ms: int = 500
@export var enable_engine_logger: bool = true
@export var collect_npcs_in_state: bool = true

# Diagnostics mode gating. Garden Engine builds set default_enabled = false so the launcher
# decides: it passes the GARDEN_DIAGNOSTICS=1 environment variable (or --garden-diagnostics)
# when the user turns Diagnostics mode on. This standalone project defaults to enabled.
@export var default_enabled: bool = true

# FPS performance logging.
@export var perf_sample_interval: float = 5.0

# Internet latency probe (TCP connect time). No data is uploaded; hosts are configurable.
@export var enable_latency_probe: bool = true
@export var latency_interval: float = 15.0
@export var latency_timeout_ms: int = 1500
@export var latency_warn_ms: float = 200.0
@export var latency_alert_cooldown: float = 60.0
@export var latency_targets: Array = [
	{"label": "cloudflare", "host": "1.1.1.1", "port": 53},
	{"label": "google", "host": "8.8.8.8", "port": 53},
]

# --- Runtime ---------------------------------------------------------------
var session_dir: String = ""
var writer = null
var engine_logger = null
var ring = null
var dedup = null
var watchdog = null
var perf = null
var latency = null

var _disabled: bool = false
var _perf_timer: float = 0.0
var _last_ping_ms: float = -1.0
var _last_ping_target: String = ""
var _ping_samples: int = 0
var _ping_failures: int = 0
var _ping_ok_ms_sum: float = 0.0
var _last_latency_alert_msec: int = -1000000
var _session_start_msec: int = 0
var _shutting_down: bool = false
var _headless: bool = false
var _shot_counter: int = 0
var _dump_counter: int = 0
var _freeze_dump_counter: int = 0
var _ring_timer: float = 0.0
var _auto_timer: float = 0.0
var _npc_timer: float = 0.0
var _frames_processed: int = 0
var _frame_ms: float = 0.0
var _last_event_snapshot_msec: int = -1000000
var _player: Node3D = null
var _nearby_npc_count: int = 0
var _nearby_npc_error_count: int = 0


func _ready() -> void:
	if not _diagnostics_enabled():
		_disabled = true
		set_process(false)
		set_process_unhandled_input(false)
		return

	var env_root := OS.get_environment("GARDEN_DIAG_SESSION_ROOT")
	if env_root != "":
		session_root = env_root
	_headless = DisplayServer.get_name() == "headless"

	_session_start_msec = Time.get_ticks_msec()
	_init_session_dir()

	writer = WriterScript.new(session_dir)
	writer.start()
	ring = RingScript.new(ring_capacity)
	dedup = DedupScript.new()
	perf = PerfTrackerScript.new()
	perf.hitch_ms = frame_hitch_ms
	_setup_default_keybind()

	var system_info: Dictionary = SystemProbeScript.collect()
	writer.post_text(session_dir.path_join("system_info.json"), JSON.stringify(system_info, "	"))

	if enable_engine_logger:
		engine_logger = LoggerScript.new()
		OS.add_logger(engine_logger)

	if enable_watchdog:
		watchdog = WatchdogScript.new()
		watchdog.freeze_threshold_ms = freeze_threshold_ms
		watchdog.poll_interval_ms = watchdog_poll_ms
		watchdog.on_freeze = _on_main_thread_freeze
		watchdog.start()

	latency = LatencyProbeScript.new()
	if enable_latency_probe:
		latency.start(latency_targets, latency_interval, latency_timeout_ms)

	log_event("SYSTEM", "SESSION_START", {
		"engine_version": Engine.get_version_info(),
		"os": OS.get_name(),
		"video_adapter": RenderingServer.get_video_adapter_name(),
		"project": ProjectSettings.get_setting("application/config/name", ""),
		"headless": _headless,
		"session_dir": session_dir,
		"system_info_file": session_dir.path_join("system_info.json"),
		"system": system_info,
		"config": {
			"auto_screenshot_interval": auto_screenshot_interval,
			"npc_scan_interval": npc_scan_interval,
			"npc_scan_radius": npc_scan_radius,
			"ring_interval": ring_interval,
			"ring_capacity": ring_capacity,
			"dedup_window": dedup_window,
			"flush_bytes": flush_bytes,
			"flush_interval": flush_interval,
			"frame_hitch_ms": frame_hitch_ms,
			"freeze_threshold_ms": freeze_threshold_ms,
			"use_jpg_for_auto": use_jpg_for_auto,
			"perf_sample_interval": perf_sample_interval,
			"latency_probe": enable_latency_probe,
			"latency_interval": latency_interval,
			"latency_targets": latency_targets,
		},
	})


## Diagnostics mode gate: GARDEN_DIAGNOSTICS env var (launcher), then CLI flags, then the
## build default. Accepts "0"/"false"/"off" to disable, anything else to enable.
func _diagnostics_enabled() -> bool:
	var env := OS.get_environment("GARDEN_DIAGNOSTICS")
	if env != "":
		var value := env.to_lower()
		return value != "0" and value != "false" and value != "off"
	for args in [OS.get_cmdline_args(), OS.get_cmdline_user_args()]:
		for arg in args:
			if arg == "--garden-diagnostics":
				return true
			if arg == "--no-garden-diagnostics":
				return false
	return default_enabled


func is_enabled() -> bool:
	return not _disabled


func _process(delta: float) -> void:
	if _disabled or _shutting_down or writer == null:
		return
	if watchdog != null:
		watchdog.beat()

	_frame_ms = delta * 1000.0
	_frames_processed += 1
	var now_ms := Time.get_ticks_msec()

	if perf != null:
		perf.hitch_ms = frame_hitch_ms
		perf.track(_frame_ms)

	_drain_latency(now_ms)

	_perf_timer += delta
	if _perf_timer >= maxf(0.05, perf_sample_interval):
		_perf_timer = 0.0
		_flush_perf_sample()

	# Frame hitch detection (skip the first few startup frames).
	if _frames_processed > 5 and _frame_ms > frame_hitch_ms:
		var hitch_event := _make_event("PERF", "FRAME_HITCH", {
			"frame_time_ms": snappedf(_frame_ms, 0.01),
			"fps": Engine.get_frames_per_second(),
			"suppressed_count": 0,
		}, "WARN")
		_emit_many(dedup.submit("FRAME_HITCH", hitch_event, now_ms, _dedup_window_ms()))
		_maybe_event_snapshot("frame_hitch")

	_drain_engine_errors(now_ms)
	_emit_many(dedup.flush_expired(now_ms, _dedup_window_ms()))

	_ring_timer += delta
	if _ring_timer >= maxf(0.01, ring_interval):
		_ring_timer = 0.0
		_push_telemetry()

	_auto_timer += delta
	if _auto_timer >= maxf(0.05, auto_screenshot_interval):
		_auto_timer = 0.0
		trigger_snapshot("auto", not use_jpg_for_auto)

	_npc_timer += delta
	if _npc_timer >= maxf(0.05, npc_scan_interval):
		_npc_timer = 0.0
		_audit_nearby_npcs(now_ms)

	writer.flush(false, now_ms, flush_bytes, int(flush_interval * 1000.0))


func _unhandled_input(event: InputEvent) -> void:
	if _disabled:
		return
	if event.is_action_pressed(snapshot_action):
		trigger_snapshot("manual", true)


func _exit_tree() -> void:
	shutdown()


# ---------------------------------------------------------------------------
# Events
# ---------------------------------------------------------------------------

func _make_event(category: String, code: String, payload: Dictionary = {}, level: String = "INFO") -> Dictionary:
	return {
		"ts": Time.get_datetime_string_from_system(),
		"frame": Engine.get_process_frames(),
		"level": level,
		"cat": category,
		"code": code,
		"data": payload,
	}


## Log a structured event to events.jsonl and session.log. ERROR/CRITICAL force a flush.
func log_event(category: String, code: String, payload: Dictionary = {}, level: String = "INFO") -> Dictionary:
	var entry := _make_event(category, code, payload, level)
	_emit_entry(entry)
	return entry


func _emit_entry(entry: Dictionary) -> void:
	if writer == null:
		return
	writer.append("events.jsonl", JSON.stringify(entry))
	writer.append("session.log", _format_text_line(entry))
	var level: String = entry.get("level", "INFO")
	if level == "ERROR" or level == "CRITICAL":
		writer.flush(true, Time.get_ticks_msec(), 0, 0)
	else:
		writer.flush(false, Time.get_ticks_msec(), flush_bytes, int(flush_interval * 1000.0))


func _emit_many(entries: Array) -> void:
	for entry in entries:
		_emit_entry(entry)


func _format_text_line(entry: Dictionary) -> String:
	var data: Dictionary = entry.get("data", {})
	var detail := ""
	if not data.is_empty():
		detail = " | " + JSON.stringify(data)
	return "[%s] [F:%s] [%s] [%s] %s%s" % [
		str(entry.get("ts", "")),
		str(entry.get("frame", 0)),
		str(entry.get("level", "INFO")),
		str(entry.get("cat", "")),
		str(entry.get("code", "")),
		detail,
	]


func _dedup_window_ms() -> int:
	return maxi(0, int(dedup_window * 1000.0))


# ---------------------------------------------------------------------------
# Engine logger drain and deduplication
# ---------------------------------------------------------------------------

func _drain_engine_errors(now_ms: int) -> void:
	if engine_logger == null:
		return
	var entries: Array = engine_logger.drain()
	if entries.is_empty():
		return
	var window_ms := _dedup_window_ms()

	for e in entries:
		var level: String = e.get("level", "ERROR")
		var cat: String = "ENGINE_ERR" if level == "ERROR" else "ENGINE_WARN"
		var event := _make_event(cat, str(e.get("code_label", "ERROR")), {
			"loc": e.get("loc", ""),
			"msg": e.get("msg", ""),
			"stack": e.get("stack", []),
			"suppressed_count": 0,
		}, level)
		var key := "%s:%d|%s" % [str(e.get("file", "")), int(e.get("line", 0)), str(e.get("msg", ""))]
		var emitted: Array = dedup.submit(key, event, now_ms, window_ms)
		_emit_many(emitted)
		if level == "ERROR" and not emitted.is_empty():
			_maybe_event_snapshot("engine_error")


# ---------------------------------------------------------------------------
# Snapshots (periodic, event, manual)
# ---------------------------------------------------------------------------

func _maybe_event_snapshot(reason: String) -> void:
	if _shutting_down:
		return
	var now_ms := Time.get_ticks_msec()
	if now_ms - _last_event_snapshot_msec < int(maxf(0.0, event_snapshot_cooldown) * 1000.0):
		return
	_last_event_snapshot_msec = now_ms
	trigger_snapshot("event", not use_jpg_for_auto, reason)


## Capture a snapshot. Runs on the main thread; the image is grabbed after the current frame
## is drawn and encoded plus written on the writer thread.
##   tag "auto"    -> JPG (unless use_jpg_for_auto is false), state JSON only
##   tag "event"   -> JPG + 60-second ring dump + state JSON (cooldown handled by caller)
##   tag "manual"  -> lossless PNG + 60-second ring dump + state JSON
func trigger_snapshot(tag: String, lossless: bool = false, reason: String = "") -> void:
	if _shutting_down or writer == null:
		return

	_shot_counter += 1
	var stamp := Time.get_time_string_from_system().replace(":", "")
	var base_name := "%s_%04d_%s" % [tag, _shot_counter, stamp]
	var ext := "png" if lossless else "jpg"
	var image_path := session_dir.path_join("snapshots/%s.%s" % [base_name, ext])
	var state_path := session_dir.path_join("snapshots/%s.json" % base_name)

	var state := _collect_full_state_dump(tag, image_path, reason)

	var image_error := ""
	if _headless:
		image_error = "headless display: no viewport image"
	else:
		await RenderingServer.frame_post_draw
		if _shutting_down or not is_inside_tree():
			return
		var img: Image = null
		var vp := get_viewport()
		if vp != null and vp.get_texture() != null:
			img = vp.get_texture().get_image()
		if img == null or img.is_empty():
			image_error = "viewport image unavailable"
		else:
			writer.post_image(image_path, img, lossless, snapshot_jpg_quality)

	if image_error != "":
		state["image_error"] = image_error
	writer.post_text(state_path, JSON.stringify(state, "\t"))

	var ring_dump := ""
	if tag == "event" or tag == "manual":
		ring_dump = _write_ring_dump(tag)

	log_event("SNAPSHOT", tag.to_upper(), {
		"image": image_path if image_error == "" else "",
		"image_error": image_error,
		"state_file": state_path,
		"ring_dump": ring_dump,
		"reason": reason,
		"npc_count": state["nearby_npcs"].size(),
	})


func _write_ring_dump(trigger: String) -> String:
	if writer == null or ring == null:
		return ""
	_dump_counter += 1
	var stamp := Time.get_time_string_from_system().replace(":", "")
	var rel := "ring_dumps/dump_%04d_%s.json" % [_dump_counter, stamp]
	var dump := {
		"timestamp": Time.get_datetime_string_from_system(),
		"trigger": trigger,
		"entries": ring.snapshot(),
	}
	writer.post_text(session_dir.path_join(rel), JSON.stringify(dump, "\t"))
	return rel


func _collect_full_state_dump(trigger: String, image_path: String, reason: String) -> Dictionary:
	var player := _get_player()
	var npcs: Array = _scan_nearby_npcs() if collect_npcs_in_state else []
	var dump := {
		"timestamp": Time.get_datetime_string_from_system(),
		"trigger": trigger,
		"screenshot": image_path,
		"performance": _performance_dict(),
		"player": {
			"position": _vec3_array(player.global_position) if player != null else [],
			"cell": _current_cell(),
		},
		"nearby_npcs": npcs,
	}
	if reason != "":
		dump["reason"] = reason
	return dump


func _performance_dict() -> Dictionary:
	return {
		"fps": Engine.get_frames_per_second(),
		"frame_time_ms": snappedf(Performance.get_monitor(Performance.TIME_PROCESS) * 1000.0, 0.01),
		"memory_static_mb": snappedf(Performance.get_monitor(Performance.MEMORY_STATIC) / 1048576.0, 0.1),
		"vram_mb": snappedf(Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED) / 1048576.0, 0.1),
		"draw_calls": int(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)),
		"active_objects": int(Performance.get_monitor(Performance.OBJECT_COUNT)),
		"ping_ms": snappedf(_last_ping_ms, 0.01),
	}


# ---------------------------------------------------------------------------
# FPS performance logging
# ---------------------------------------------------------------------------

func _flush_perf_sample() -> void:
	if perf == null or writer == null:
		return
	var sample: Dictionary = perf.take_interval({
		"vram_mb": snappedf(Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED) / 1048576.0, 0.1),
		"ram_mb": snappedf(Performance.get_monitor(Performance.MEMORY_STATIC) / 1048576.0, 0.1),
		"draw_calls": int(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)),
		"active_objects": int(Performance.get_monitor(Performance.OBJECT_COUNT)),
		"cell": _current_cell(),
		"npc_count": _nearby_npc_count,
		"ping_ms": snappedf(_last_ping_ms, 0.01),
	})
	if not sample.is_empty():
		writer.append("performance.jsonl", JSON.stringify(sample))


# ---------------------------------------------------------------------------
# Internet latency probe
# ---------------------------------------------------------------------------

## (Re)start the latency probe with explicit targets. Used by tests and by hosts that want
## to point the probe at a game server instead of the defaults.
func start_latency_probe(p_targets: Array = [], p_interval_s: float = -1.0, p_timeout_ms: int = -1) -> void:
	if p_interval_s > 0.0:
		latency_interval = p_interval_s
	if p_timeout_ms > 0:
		latency_timeout_ms = p_timeout_ms
	var use_targets: Array = p_targets if not p_targets.is_empty() else latency_targets
	if latency == null:
		latency = LatencyProbeScript.new()
	latency.start(use_targets, latency_interval, latency_timeout_ms)


func _drain_latency(now_ms: int) -> void:
	if latency == null or writer == null:
		return
	var results: Array = latency.poll_results()
	for r in results:
		_handle_latency_result(r, now_ms)


func _handle_latency_result(r: Dictionary, now_ms: int) -> void:
	var ok: bool = bool(r.get("ok", false))
	var ms: float = float(r.get("ms", -1.0))
	var target: String = str(r.get("target", ""))
	_ping_samples += 1
	if ok:
		_ping_ok_ms_sum += ms
		_last_ping_ms = ms
		_last_ping_target = target
	else:
		_ping_failures += 1

	writer.append("network.jsonl", JSON.stringify(r))

	var bad: bool = (not ok) or ms > latency_warn_ms
	if bad and now_ms - _last_latency_alert_msec >= int(maxf(0.0, latency_alert_cooldown) * 1000.0):
		_last_latency_alert_msec = now_ms
		var payload := {
			"target": target,
			"host": r.get("host", ""),
			"port": r.get("port", 0),
			"ms": ms,
			"warn_ms": latency_warn_ms,
			"suppressed_count": 0,
		}
		if not ok:
			payload["reason"] = r.get("reason", "connect_failed")
		var code: String = "LATENCY_HIGH" if ok else "LATENCY_FAILED"
		var event := _make_event("NET", code, payload, "WARN")
		var key := "NET|%s|%s" % [code, target]
		_emit_many(dedup.submit(key, event, now_ms, _dedup_window_ms()))


# ---------------------------------------------------------------------------
# Telemetry ring
# ---------------------------------------------------------------------------

func _push_telemetry() -> void:
	if ring == null:
		return
	ring.capacity = maxi(1, ring_capacity)
	var player := _get_player()
	ring.push({
		"ts": Time.get_datetime_string_from_system(),
		"frame": Engine.get_process_frames(),
		"fps": Engine.get_frames_per_second(),
		"frame_time_ms": snappedf(_frame_ms, 0.01),
		"ram_mb": snappedf(Performance.get_monitor(Performance.MEMORY_STATIC) / 1048576.0, 0.1),
		"vram_mb": snappedf(Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED) / 1048576.0, 0.1),
		"pos": _vec3_array(player.global_position) if player != null else [],
		"cell": _current_cell(),
		"npc_count": _nearby_npc_count,
		"npc_errors": _nearby_npc_error_count,
		"ping_ms": snappedf(_last_ping_ms, 0.01),
		"ping_target": _last_ping_target,
	})


# ---------------------------------------------------------------------------
# Nearby NPC scanning and auditing
# ---------------------------------------------------------------------------

func _audit_nearby_npcs(now_ms: int) -> void:
	var npcs: Array = _scan_nearby_npcs()
	_nearby_npc_count = npcs.size()
	_nearby_npc_error_count = 0
	if npcs.is_empty():
		return

	var window_ms := _dedup_window_ms()
	for info in npcs:
		var errors: Array = info.get("errors", [])
		if errors.is_empty():
			continue
		_nearby_npc_error_count += 1
		writer.append("npc_errors.jsonl", JSON.stringify({
			"ts": Time.get_datetime_string_from_system(),
			"frame": Engine.get_process_frames(),
			"npc": info,
		}))
		var event := _make_event("NPC_ERROR", str(info.get("editor_id", "")), {
			"form_id": info.get("form_id", ""),
			"errors": errors,
			"pos": info.get("position", []),
			"distance_m": info.get("distance_m", 0.0),
			"ai_package": info.get("ai_package", ""),
			"nav_state": info.get("nav_state", ""),
		}, "ERROR")
		var key := "NPC|%s|%s" % [str(info.get("editor_id", "")), "|".join(errors)]
		_emit_many(dedup.submit(key, event, now_ms, window_ms))
		_maybe_event_snapshot("npc_error")


func _scan_nearby_npcs() -> Array:
	var player := _get_player()
	if player == null or not is_inside_tree():
		return []
	return NpcAuditorScript.scan(get_tree(), player.global_position, npc_scan_radius)


# ---------------------------------------------------------------------------
# Main-thread freeze watchdog callback (runs on the watchdog thread)
# ---------------------------------------------------------------------------

func _on_main_thread_freeze(elapsed_ms: int) -> void:
	if _shutting_down or writer == null:
		return

	_freeze_dump_counter += 1
	var stamp := Time.get_time_string_from_system().replace(":", "")
	var entries: Array = ring.snapshot() if ring != null else []
	var dump_rel := "ring_dumps/freeze_%04d_%s.json" % [_freeze_dump_counter, stamp]
	var dump := {
		"timestamp": Time.get_datetime_string_from_system(),
		"trigger": "freeze",
		"freeze_ms": elapsed_ms,
		"entries": entries,
	}
	writer.write_text_now(session_dir.path_join(dump_rel), JSON.stringify(dump, "\t"))

	var frame := 0
	var last_entry: Dictionary = {}
	if not entries.is_empty():
		last_entry = entries[entries.size() - 1]
		frame = int(last_entry.get("frame", 0))

	var event := {
		"ts": Time.get_datetime_string_from_system(),
		"frame": frame,
		"level": "CRITICAL",
		"cat": "SYSTEM",
		"code": "MAIN_THREAD_FREEZE",
		"data": {
			"freeze_ms": elapsed_ms,
			"threshold_ms": freeze_threshold_ms,
			"ring_dump": dump_rel,
			"ring_entries": entries.size(),
			"last_entry": last_entry,
			"watchdog": true,
		},
	}
	writer.append_now("events.jsonl", PackedStringArray([JSON.stringify(event)]))
	writer.append_now("session.log", PackedStringArray([_format_text_line(event)]))


# ---------------------------------------------------------------------------
# Scene access helpers
# ---------------------------------------------------------------------------

func _get_player() -> Node3D:
	if _player == null or not is_instance_valid(_player) or not _player.is_inside_tree():
		_player = null
		if is_inside_tree():
			var tree := get_tree()
			if tree != null:
				_player = tree.get_first_node_in_group("player") as Node3D
	return _player


func _current_cell() -> String:
	if not is_inside_tree():
		return "UNKNOWN"
	var root := get_tree().root
	if root != null:
		return str(root.get_meta("current_cell", "UNKNOWN"))
	return "UNKNOWN"


func _vec3_array(v: Vector3) -> Array:
	if not v.is_finite():
		return []
	return [snappedf(v.x, 0.01), snappedf(v.y, 0.01), snappedf(v.z, 0.01)]


# ---------------------------------------------------------------------------
# Setup and shutdown
# ---------------------------------------------------------------------------

func _init_session_dir() -> void:
	var ts := Time.get_datetime_string_from_system().replace(":", "-")
	var base := session_root.path_join("session_%s" % ts)
	var candidate := base
	var suffix := 2
	while DirAccess.dir_exists_absolute(candidate):
		candidate = "%s_%d" % [base, suffix]
		suffix += 1
	session_dir = candidate
	DirAccess.make_dir_recursive_absolute(session_dir.path_join("snapshots"))
	DirAccess.make_dir_recursive_absolute(session_dir.path_join("ring_dumps"))


func _setup_default_keybind() -> void:
	if InputMap.has_action(snapshot_action):
		return
	InputMap.add_action(snapshot_action)
	var ev := InputEventKey.new()
	ev.keycode = KEY_F10
	InputMap.action_add_event(snapshot_action, ev)


## Flush everything and join the threads. Called automatically on tree exit; safe to call twice.
func shutdown() -> void:
	if _shutting_down:
		return
	_shutting_down = true

	if watchdog != null:
		watchdog.stop()
		watchdog = null

	if latency != null:
		latency.stop()
		_drain_latency(Time.get_ticks_msec())
		latency = null

	if engine_logger != null:
		OS.remove_logger(engine_logger)
		_drain_engine_errors(Time.get_ticks_msec())
		engine_logger = null

	if writer != null:
		var duration_s: float = (Time.get_ticks_msec() - _session_start_msec) / 1000.0
		if perf != null:
			var extra := {}
			if _ping_samples > 0:
				var ok_count: int = maxi(1, _ping_samples - _ping_failures)
				extra["ping"] = {
					"samples": _ping_samples,
					"failures": _ping_failures,
					"avg_ok_ms": snappedf(_ping_ok_ms_sum / ok_count, 0.1),
					"last_ms": snappedf(_last_ping_ms, 0.01),
					"last_target": _last_ping_target,
				}
			var summary: Dictionary = perf.summary(duration_s, extra)
			summary["timestamp"] = Time.get_datetime_string_from_system()
			writer.post_text(session_dir.path_join("performance_summary.json"), JSON.stringify(summary, "	"))
			log_event("PERF", "SESSION_SUMMARY", summary)

		log_event("SYSTEM", "SESSION_END", {
			"duration_s": snappedf(duration_s, 0.1),
			"frames": Engine.get_process_frames(),
			"freeze_dumps": _freeze_dump_counter,
		})
		writer.flush(true, Time.get_ticks_msec(), 0, 0)
		writer.shutdown()
