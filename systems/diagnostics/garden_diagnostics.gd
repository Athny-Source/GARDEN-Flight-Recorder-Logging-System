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
const MAX_ASSET_ISSUES: int = 50
## Bumped whenever a field is added/renamed/removed in any emitted JSON/JSONL file.
const SCHEMA_VERSION: int = 1

# --- Configuration ---------------------------------------------------------
@export var session_root: String = "user://diagnostic_logs"
@export var auto_screenshot_interval: float = 20.0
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
# Event snapshots back off exponentially (cooldown x1, x2, x4 ... up to this multiplier)
# while triggers keep firing, so a hitch storm cannot turn into a snapshot storm.
@export var event_snapshot_max_backoff: float = 8.0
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

# Internet latency probe (TCP connect time). Off by default and opt-in: it opens outbound
# connections, so point latency_targets at the game server (or whatever you actually want
# to measure). The example targets below are public resolvers and only used when enabled.
@export var enable_latency_probe: bool = false
@export var latency_interval: float = 15.0
@export var latency_timeout_ms: int = 1500
@export var latency_warn_ms: float = 200.0
@export var latency_alert_cooldown: float = 60.0
@export var latency_targets: Array = [
	{"label": "cloudflare", "host": "1.1.1.1", "port": 53},
	{"label": "google", "host": "8.8.8.8", "port": 53},
]

# Retention and privacy.
@export var max_sessions: int = 5
@export var max_total_session_mb: float = 256.0
# User CLI arguments can contain account names or local paths; excluded unless enabled.
@export var collect_cmdline_user_args: bool = false

# Load/transition timing, mods list, last-breath marker, memory alerts, breadcrumbs.
@export var plugins_txt_path: String = ""
@export var slow_load_ms: float = 2000.0
@export var slow_script_ms: float = 50.0
@export var lastbreath_interval: float = 2.0
@export var memory_warn_ram_mb: float = 8192.0
@export var memory_warn_vram_mb: float = 0.0  # 0 disables the VRAM alert
@export var memory_alert_cooldown: float = 60.0
@export var input_history_size: int = 32
@export var asset_audit_on_snapshot: bool = true
@export var asset_audit_nodes_per_frame: int = 300
@export var audio_scan_nodes_per_frame: int = 400
@export var collect_audio_in_state: bool = true
# Snapshots are captured at up to this longest edge. When the window is larger, the frame
# is drawn into a small SubViewport and only that image is read back, so 4K/high-DPI
# windows do not pay a full-resolution GPU-to-CPU copy. 0 = full window resolution
# (direct readback).
@export var snapshot_max_edge: int = 2560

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
var _lastbreath_timer: float = 0.0
var _first_frame_timing_logged: bool = false
var _last_event_cat: String = ""
var _last_event_code: String = ""
var _last_event_ts: String = ""
var _input_history: Array = []
var _last_cell: String = ""
var _last_seen_meta_cell: String = ""
var _cell_entered_msec: int = 0
var _latency_poll_timer: float = 0.0
var _last_npc_infos: Array = []
var _last_npc_scan_msec: int = -1000000
var _audio_state_cache: Dictionary = {}
var _audio_state_msec: int = -1000000
var _snapshot_viewport: SubViewport = null
var _snapshot_rect: TextureRect = null
var _peak_ram_mb: float = 0.0
var _peak_vram_mb: float = 0.0
var _last_memory_alert_msec: int = -1000000
var _network_stats: Dictionary = {}
var _total_hitch_events: int = 0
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
var _event_snapshot_next_allowed_msec: int = 0
var _event_snapshot_backoff: float = 1.0
var _last_process_usec: int = 0
var _input_priority_set: bool = false
var _player: Node3D = null
var _nearby_npc_count: int = 0
var _nearby_npc_error_count: int = 0
var _snapshot_busy: bool = false
var _audit_running: bool = false
var _audit_last_result: Dictionary = {}
var _npc_error_recent: Dictionary = {}
var _audio_scan_running: bool = false
var _last_scene_cache: String = ""
var _last_scene_change_msec: int = 0
var _freeze_context: String = "runtime"
var _snapshot_capture_hitches: int = 0
var _last_cell_cache: String = ""
var _cell_cache_msec: int = 0
var _cap_wait_ms: float = 0.0
var _cap_read_ms: float = 0.0
var _maint_timer: float = 0.0
var _house_timer: float = 0.0
# Diagnostics' own main-thread cost, measured around the autoload's _process body.
var _diag_iv_frames: int = 0
var _diag_iv_sum_usec: int = 0
var _diag_iv_max_usec: int = 0
var _diag_frames: int = 0
var _diag_sum_usec: int = 0
var _diag_max_usec: int = 0


func _ready() -> void:
	if not _diagnostics_enabled():
		_disabled = true
		set_process(false)
		set_process_unhandled_input(false)
		return

	var env_root := OS.get_environment("GARDEN_DIAG_SESSION_ROOT")
	if env_root.strip_edges() != "":
		session_root = env_root
	session_root = SystemProbeScript.normalize_dir_path(session_root)
	_headless = DisplayServer.get_name() == "headless"

	_session_start_msec = Time.get_ticks_msec()
	_last_process_usec = _session_start_msec * 1000
	_last_scene_change_msec = _session_start_msec
	_init_session_dir()

	writer = WriterScript.new(session_dir)
	writer.start()
	ring = RingScript.new(ring_capacity)
	dedup = DedupScript.new()
	perf = PerfTrackerScript.new()
	perf.hitch_ms = frame_hitch_ms
	_setup_default_keybind()

	var system_info: Dictionary = SystemProbeScript.collect(plugins_txt_path, collect_cmdline_user_args, SCHEMA_VERSION)
	writer.post_text(session_dir.path_join("system_info.json"), JSON.stringify(system_info, "	"))
	if int(system_info.get("mods", {}).get("count", 0)) > 0:
		_record_plugins(system_info.get("mods", {}))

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


func _process(_delta: float) -> void:
	if _disabled or _shutting_down or writer == null:
		return
	var diag_start_usec := Time.get_ticks_usec()
	if not _input_priority_set:
		_input_priority_set = true
		var root := get_parent()
		if root != null and root == get_tree().root:
			# Process input first so the F10 snapshot key is seen even when game scripts
			# consume input later in the tree (Godot delivers input in reverse child order).
			root.move_child(self, root.get_child_count() - 1)

	# Wall-clock frame time: some engine builds clamp `delta` under heavy stalls (observed in
	# Garden Engine: delta caps around 66.7 ms during multi-second hitches), which would make
	# FPS, frame time and timers report game time instead of real time. Use ticks instead.
	var now_usec := Time.get_ticks_usec()
	var wall_delta: float = 0.0
	if _last_process_usec > 0:
		wall_delta = float(now_usec - _last_process_usec) / 1000000.0
	_last_process_usec = now_usec
	_frame_ms = wall_delta * 1000.0
	_frames_processed += 1
	var now_ms: int = int(now_usec / 1000.0)

	# Freeze classification: a main-thread stall within 10 s of session start or a scene
	# change is reported as scene_load (expected during streaming), otherwise runtime.
	_freeze_context = "scene_load" if (now_ms - _last_scene_change_msec < 10000 or _frames_processed < 30) else "runtime"
	if watchdog != null:
		watchdog.beat(now_ms)

	if not _first_frame_timing_logged:
		_first_frame_timing_logged = true
		log_timing("startup_to_first_frame", float(now_ms - _session_start_msec), {"headless": _headless})

	if perf != null:
		perf.hitch_ms = frame_hitch_ms
		perf.track(_frame_ms)

	_latency_poll_timer += wall_delta
	if _latency_poll_timer >= 0.25:
		_latency_poll_timer = 0.0
		_drain_latency(now_ms)

	_lastbreath_timer += wall_delta
	if _lastbreath_timer >= maxf(0.1, lastbreath_interval):
		_lastbreath_timer = 0.0
		_publish_last_known_state(false)

	_perf_timer += wall_delta
	if _perf_timer >= maxf(0.05, perf_sample_interval):
		_perf_timer = 0.0
		_flush_perf_sample()

	# Frame hitch detection (skip the first few startup frames). Frames where the
	# diagnostics is capturing a snapshot are STILL recorded, tagged diag_snapshot=true, so
	# the diagnostics' own cost stays visible; they just do not trigger another event
	# snapshot (no self-amplifying spiral). Counters are exposed in the summary.
	if _frames_processed > 5 and _frame_ms > frame_hitch_ms:
		_total_hitch_events += 1
		var on_snapshot_frame: bool = _snapshot_busy
		if on_snapshot_frame:
			_snapshot_capture_hitches += 1
		var hitch_event := _make_event("PERF", "FRAME_HITCH", {
			"frame_time_ms": snappedf(_frame_ms, 0.01),
			"fps": Engine.get_frames_per_second(),
			"suppressed_count": 0,
			"diag_snapshot": on_snapshot_frame,
		}, "WARN")
		var dedup_key := "FRAME_HITCH_SNAPSHOT" if on_snapshot_frame else "FRAME_HITCH"
		_emit_many(dedup.submit(dedup_key, hitch_event, now_ms, _dedup_window_ms()))
		if not on_snapshot_frame:
			_maybe_event_snapshot("frame_hitch")

	# Maintenance work is throttled instead of run every frame: engine warning/error drain
	# at 10 Hz, dedup expiry and buffered flush trigger at 4 Hz.
	_maint_timer += wall_delta
	if _maint_timer >= 0.1:
		_maint_timer = 0.0
		_drain_engine_errors(now_ms)
	_house_timer += wall_delta
	if _house_timer >= 0.25:
		_house_timer = 0.0
		_emit_many(dedup.flush_expired(now_ms, _dedup_window_ms()))
		writer.flush(false, now_ms, flush_bytes, int(flush_interval * 1000.0))

	_ring_timer += wall_delta
	if _ring_timer >= maxf(0.01, ring_interval):
		_ring_timer = 0.0
		_push_telemetry()

	_auto_timer += wall_delta
	var auto_interval: float = maxf(0.05, auto_screenshot_interval)
	if _auto_timer >= auto_interval and not _snapshot_busy:
		# Defer auto snapshots on very slow frames unless several intervals are overdue, so
		# the capture does not pile onto an already stalling game.
		if _frame_ms <= 250.0 or _auto_timer >= auto_interval * 4.0:
			_auto_timer = 0.0
			trigger_snapshot("auto", not use_jpg_for_auto)

	_npc_timer += wall_delta
	if _npc_timer >= maxf(0.05, npc_scan_interval):
		_npc_timer = 0.0
		_audit_nearby_npcs(now_ms)

	var diag_usec: int = Time.get_ticks_usec() - diag_start_usec
	_diag_iv_frames += 1
	_diag_iv_sum_usec += diag_usec
	if diag_usec > _diag_iv_max_usec:
		_diag_iv_max_usec = diag_usec
	_diag_frames += 1
	_diag_sum_usec += diag_usec
	if diag_usec > _diag_max_usec:
		_diag_max_usec = diag_usec


## Input handling: manual snapshot action plus the input breadcrumb ring. This node is moved
## to the end of the root's children on the first frame so its _input runs before game
## scripts (Godot delivers input in reverse child order); an unhandled_input hook is not
## enough when the game consumes keys before unhandled input is dispatched.
func _input(event: InputEvent) -> void:
	if _disabled or _shutting_down:
		return
	if event.is_action_pressed(snapshot_action):
		trigger_snapshot("manual", true)
	var label := ""
	if event is InputEventKey:
		var key := event as InputEventKey
		if key.pressed and not key.echo:
			var code: int = key.physical_keycode if key.physical_keycode != 0 else key.keycode
			label = "Key:%s" % OS.get_keycode_string(code)
	elif event is InputEventMouseButton:
		var mb := event as InputEventMouseButton
		if mb.pressed:
			label = "Mouse:%d" % int(mb.button_index)
	elif event is InputEventJoypadButton:
		var jb := event as InputEventJoypadButton
		if jb.pressed:
			label = "Pad:%d" % jb.button_index
	if label == "":
		return
	_input_history.append({"ts": Time.get_datetime_string_from_system(), "input": label})
	while _input_history.size() > maxi(1, input_history_size):
		_input_history.pop_front()


func _exit_tree() -> void:
	shutdown()


# ---------------------------------------------------------------------------
# Events
# ---------------------------------------------------------------------------

func _make_event(category: String, code: String, payload: Dictionary = {}, level: String = "INFO") -> Dictionary:
	return {
		"schema_version": SCHEMA_VERSION,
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
	_last_event_cat = str(entry.get("cat", ""))
	_last_event_code = str(entry.get("code", ""))
	_last_event_ts = str(entry.get("ts", ""))
	# JSON serialization of the event line runs on the writer thread.
	writer.append_json("events.jsonl", entry)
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
		var key := "%s:%d|%s" % [str(e.get("file", "")), int(e.get("line", 0)), _normalize_message(str(e.get("msg", "")))]
		var emitted: Array = dedup.submit(key, event, now_ms, window_ms)
		_emit_many(emitted)
		if level == "ERROR" and not emitted.is_empty():
			_maybe_event_snapshot("engine_error")


# ---------------------------------------------------------------------------
# Snapshots (periodic, event, manual)
# ---------------------------------------------------------------------------

func _maybe_event_snapshot(reason: String) -> void:
	if _shutting_down or _snapshot_busy:
		return
	var now_ms := Time.get_ticks_msec()
	if now_ms < _event_snapshot_next_allowed_msec:
		return
	if now_ms - _last_event_snapshot_msec > 60000:
		_event_snapshot_backoff = 1.0
	_last_event_snapshot_msec = now_ms
	var base_ms: float = maxf(event_snapshot_cooldown, 0.0) * 1000.0
	var max_backoff: float = maxf(1.0, event_snapshot_max_backoff)
	_event_snapshot_next_allowed_msec = now_ms + int(base_ms * _event_snapshot_backoff)
	_event_snapshot_backoff = minf(_event_snapshot_backoff * 2.0, max_backoff)
	trigger_snapshot("event", not use_jpg_for_auto, reason)


## Capture a snapshot. Runs on the main thread; the image is grabbed after the current frame
## is drawn and encoded plus written on the writer thread.
##   tag "auto"    -> JPG (unless use_jpg_for_auto is false), state JSON only
##   tag "event"   -> JPG + 60-second ring dump + state JSON (cooldown handled by caller)
##   tag "manual"  -> lossless PNG + 60-second ring dump + state JSON
func trigger_snapshot(tag: String, lossless: bool = false, reason: String = "") -> void:
	if _shutting_down or writer == null:
		return
	_snapshot_busy = true

	_shot_counter += 1
	var stamp := Time.get_time_string_from_system().replace(":", "")
	var base_name := "%s_%04d_%s" % [tag, _shot_counter, stamp]
	var ext := "png" if lossless else "jpg"
	var image_path := session_dir.path_join("snapshots/%s.%s" % [base_name, ext])
	var state_path := session_dir.path_join("snapshots/%s.json" % base_name)

	var collect_start := Time.get_ticks_usec()
	var state := _collect_full_state_dump(tag, image_path, reason)
	var collect_ms: float = (Time.get_ticks_usec() - collect_start) / 1000.0

	var image_error := ""
	var capture_ms: float = 0.0
	_cap_wait_ms = 0.0
	_cap_read_ms = 0.0
	if _headless:
		image_error = "headless display: no viewport image"
	else:
		await RenderingServer.frame_post_draw
		if _shutting_down or not is_inside_tree():
			_snapshot_busy = false
			return
		var cap_start := Time.get_ticks_usec()
		var img: Image = null
		var vp := get_viewport()
		if vp != null and vp.get_texture() != null:
			var tex_size: Vector2i = vp.get_texture().get_size()
			var longest: int = maxi(tex_size.x, tex_size.y)
			if snapshot_max_edge > 0 and longest > snapshot_max_edge:
				img = await _capture_downscaled(vp, snapshot_max_edge)
				if _shutting_down or not is_inside_tree():
					_snapshot_busy = false
					return
			if img == null or img.is_empty():
				# Fallback to the direct full-resolution readback.
				var direct_start := Time.get_ticks_usec()
				img = vp.get_texture().get_image()
				_cap_read_ms += (Time.get_ticks_usec() - direct_start) / 1000.0
		if img == null or img.is_empty():
			image_error = "viewport image unavailable"
		else:
			state["image_size"] = [img.get_width(), img.get_height()]
			writer.post_image(image_path, img, lossless, snapshot_jpg_quality, snapshot_max_edge)
		capture_ms = (Time.get_ticks_usec() - cap_start) / 1000.0

	if image_error != "":
		state["image_error"] = image_error
	# Serialization runs on the writer thread; the main thread only hands over the dict.
	var post_start := Time.get_ticks_usec()
	writer.post_json(state_path, state)

	var ring_dump := ""
	if tag == "event" or tag == "manual":
		ring_dump = _write_ring_dump(tag)
	var post_ms: float = (Time.get_ticks_usec() - post_start) / 1000.0

	if tag == "manual" and asset_audit_on_snapshot:
		run_asset_audit()

	log_event("SNAPSHOT", tag.to_upper(), {
		"image": image_path if image_error == "" else "",
		"image_error": image_error,
		"state_file": state_path,
		"ring_dump": ring_dump,
		"reason": reason,
		"npc_count": state["nearby_npcs"].size(),
		"state_collect_ms": snappedf(collect_ms, 0.01),
		"image_capture_ms": snappedf(capture_ms, 0.01),
		"image_wait_ms": snappedf(_cap_wait_ms, 0.01),
		"image_read_ms": snappedf(_cap_read_ms, 0.01),
		"post_ms": snappedf(post_ms, 0.01),
	})
	_snapshot_busy = false


## Downscaled capture without a full-resolution readback: the main viewport texture is
## drawn into a small SubViewport sized to the capped edge and only that image is read
## back. The SubViewport is created lazily, disabled between captures and removed with
## the autoload. Falls back to null if anything is unavailable.
func _capture_downscaled(main_vp: Viewport, max_edge: int) -> Image:
	var tex_size: Vector2i = main_vp.get_texture().get_size()
	if tex_size.x <= 0 or tex_size.y <= 0:
		return null
	var longest: int = maxi(tex_size.x, tex_size.y)
	if longest <= max_edge:
		return null
	var factor: float = float(max_edge) / float(longest)
	var nw: int = maxi(1, int(round(tex_size.x * factor)))
	var nh: int = maxi(1, int(round(tex_size.y * factor)))

	var sub := _get_snapshot_viewport()
	if sub == null or _snapshot_rect == null:
		return null
	sub.size = Vector2i(nw, nh)
	_snapshot_rect.position = Vector2.ZERO
	_snapshot_rect.size = Vector2(nw, nh)
	_snapshot_rect.texture = main_vp.get_texture()
	sub.render_target_update_mode = SubViewport.UPDATE_ONCE

	# UPDATE_ONCE draws on the next rendered frame; wait two post-draw signals so the
	# SubViewport texture is guaranteed to hold the fresh frame.
	var wait_start := Time.get_ticks_usec()
	await RenderingServer.frame_post_draw
	await RenderingServer.frame_post_draw
	_cap_wait_ms += (Time.get_ticks_usec() - wait_start) / 1000.0
	if not is_instance_valid(sub):
		return null
	var img: Image = null
	if sub.get_texture() != null:
		var read_start := Time.get_ticks_usec()
		img = sub.get_texture().get_image()
		_cap_read_ms += (Time.get_ticks_usec() - read_start) / 1000.0
	sub.render_target_update_mode = SubViewport.UPDATE_DISABLED
	return img


func _get_snapshot_viewport() -> SubViewport:
	if _snapshot_viewport != null and is_instance_valid(_snapshot_viewport):
		return _snapshot_viewport
	var sub := SubViewport.new()
	sub.name = "DiagSnapshotViewport"
	sub.disable_3d = true
	sub.transparent_bg = false
	sub.gui_disable_input = true
	sub.handle_input_locally = false
	sub.render_target_clear_mode = SubViewport.CLEAR_MODE_ALWAYS
	sub.render_target_update_mode = SubViewport.UPDATE_DISABLED
	_snapshot_rect = TextureRect.new()
	_snapshot_rect.name = "Capture"
	_snapshot_rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	_snapshot_rect.stretch_mode = TextureRect.STRETCH_SCALE
	_snapshot_rect.texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR
	_snapshot_rect.position = Vector2.ZERO
	sub.add_child(_snapshot_rect)
	add_child(sub)
	_snapshot_viewport = sub
	return sub


func _write_ring_dump(trigger: String) -> String:
	if writer == null or ring == null:
		return ""
	_dump_counter += 1
	var stamp := Time.get_time_string_from_system().replace(":", "")
	var rel := "ring_dumps/dump_%04d_%s.json" % [_dump_counter, stamp]
	var dump := {
		"schema_version": SCHEMA_VERSION,
		"timestamp": Time.get_datetime_string_from_system(),
		"trigger": trigger,
		"entries": ring.snapshot(),
	}
	# ring.snapshot() returns a deep copy; JSON.stringify runs on the writer thread.
	writer.post_json(session_dir.path_join(rel), dump)
	return rel


func _collect_full_state_dump(trigger: String, image_path: String, reason: String) -> Dictionary:
	var player := _get_player()
	var npcs: Array = []
	if collect_npcs_in_state:
		var now_ms := Time.get_ticks_msec()
		var cache_limit_ms: int = maxi(1000, int(npc_scan_interval * 1500.0))
		# Auto and event snapshots reuse the last audit scan when it is fresh; manual
		# snapshots always scan fresh so the state matches the frame exactly.
		if trigger != "manual" and now_ms - _last_npc_scan_msec <= cache_limit_ms:
			npcs = _last_npc_infos.duplicate(true)
		else:
			npcs = _scan_nearby_npcs()
	var dump := {
		"schema_version": SCHEMA_VERSION,
		"timestamp": Time.get_datetime_string_from_system(),
		"trigger": trigger,
		"screenshot": image_path,
		"performance": _performance_dict(),
		"player": {
			"position": _vec3_array(player.global_position) if player != null else [],
			"cell": _current_cell(),
		},
		"scene": _scene_path(),
		"nearby_npcs": npcs,
		"recent_input": _input_history.duplicate(true),
		"network": _network_stats.duplicate(true),
	}
	if collect_audio_in_state:
		# Cached audio counts; refreshed incrementally across frames (never scans the tree
		# synchronously inside _process). Manual snapshots accept any cached sample.
		dump["audio"] = _get_audio_state(0 if trigger == "manual" else 10000)
	if reason != "":
		dump["reason"] = reason
	return dump


## Returns the cached audio counts and schedules an incremental refresh if the cache is
## missing or older than max_age_ms. The tree walk itself is chunked across frames
## (`audio_scan_nodes_per_frame`) so snapshot state collection never scans the whole tree
## on the main thread (17k nodes in Garden Engine cost 10-30 ms per synchronous scan).
func _get_audio_state(max_age_ms: int) -> Dictionary:
	var now_ms := Time.get_ticks_msec()
	var age_ms: int = now_ms - _audio_state_msec if _audio_state_msec > 0 else 2147483647
	var stale: bool = _audio_state_cache.is_empty() or age_ms > maxi(0, max_age_ms)
	if stale and not _audio_scan_running:
		_audio_scan_running = true
		_refresh_audio_state_chunked()
	if _audio_state_cache.is_empty():
		return {"players": 0, "playing": 0, "missing_stream": 0, "sample_age_ms": -1}
	var out: Dictionary = _audio_state_cache.duplicate(true)
	out["sample_age_ms"] = now_ms - _audio_state_msec
	return out


func _refresh_audio_state_chunked() -> void:
	var out := {"players": 0, "playing": 0, "missing_stream": 0}
	var tree := get_tree() if is_inside_tree() else null
	if tree == null:
		_audio_scan_running = false
		return
	var budget: int = maxi(1, audio_scan_nodes_per_frame)
	var stack: Array = []
	for child in tree.root.get_children():
		stack.append(child)
	var processed: int = 0
	while not stack.is_empty():
		if _shutting_down:
			_audio_scan_running = false
			return
		var node: Node = stack.pop_back()
		if node == _snapshot_viewport:
			continue
		if node is AudioStreamPlayer or node is AudioStreamPlayer2D or node is AudioStreamPlayer3D:
			out["players"] = int(out["players"]) + 1
			if node.has_method("is_playing") and node.call("is_playing"):
				out["playing"] = int(out["playing"]) + 1
			if node.get("stream") == null:
				out["missing_stream"] = int(out["missing_stream"]) + 1
		for child in node.get_children():
			stack.append(child)
		processed += 1
		if processed >= budget:
			processed = 0
			await get_tree().process_frame
	_audio_state_cache = out
	_audio_state_msec = Time.get_ticks_msec()
	_audio_scan_running = false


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
	var ram_mb: float = snappedf(Performance.get_monitor(Performance.MEMORY_STATIC) / 1048576.0, 0.1)
	var vram_mb: float = snappedf(Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED) / 1048576.0, 0.1)
	if ram_mb > _peak_ram_mb:
		_peak_ram_mb = ram_mb
	if vram_mb > _peak_vram_mb:
		_peak_vram_mb = vram_mb
	var sample: Dictionary = perf.take_interval({
		"vram_mb": vram_mb,
		"ram_mb": ram_mb,
		"memory_static_mb": ram_mb,
		"peak_ram_mb": _peak_ram_mb,
		"peak_vram_mb": _peak_vram_mb,
		"draw_calls": int(Performance.get_monitor(Performance.RENDER_TOTAL_DRAW_CALLS_IN_FRAME)),
		"active_objects": int(Performance.get_monitor(Performance.OBJECT_COUNT)),
		"cell": _current_cell(),
		"scene": _scene_path(),
		"npc_count": _nearby_npc_count,
		"ping_ms": snappedf(_last_ping_ms, 0.01),
		"diag_frame_avg_us": snappedf(float(_diag_iv_sum_usec) / maxf(1.0, float(_diag_iv_frames)), 0.1),
		"diag_frame_max_us": _diag_iv_max_usec,
	})
	_diag_iv_frames = 0
	_diag_iv_sum_usec = 0
	_diag_iv_max_usec = 0
	if not sample.is_empty():
		writer.append("performance.jsonl", JSON.stringify(sample))
		_check_memory_alerts(ram_mb, vram_mb)


func _check_memory_alerts(ram_mb: float, vram_mb: float) -> void:
	var now_ms := Time.get_ticks_msec()
	if now_ms - _last_memory_alert_msec < int(maxf(0.0, memory_alert_cooldown) * 1000.0):
		return
	var over_ram: bool = memory_warn_ram_mb > 0.0 and ram_mb >= memory_warn_ram_mb
	var over_vram: bool = memory_warn_vram_mb > 0.0 and vram_mb >= memory_warn_vram_mb
	if not over_ram and not over_vram:
		return
	_last_memory_alert_msec = now_ms
	var payload := {
		"ram_mb": ram_mb,
		"vram_mb": vram_mb,
		"ram_warn_mb": memory_warn_ram_mb,
		"vram_warn_mb": memory_warn_vram_mb,
		"peak_ram_mb": _peak_ram_mb,
		"peak_vram_mb": _peak_vram_mb,
		"suppressed_count": 0,
	}
	var key: String = "MEMORY|RAM" if over_ram else "MEMORY|VRAM"
	_emit_many(dedup.submit(key, _make_event("PERF", "MEMORY_HIGH", payload, "WARN"), now_ms, _dedup_window_ms()))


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
	_sync_cell_from_meta()
	var cell := _current_cell()
	ring.push({
		"ts": Time.get_datetime_string_from_system(),
		"frame": Engine.get_process_frames(),
		"fps": Engine.get_frames_per_second(),
		"frame_time_ms": snappedf(_frame_ms, 0.01),
		"ram_mb": snappedf(Performance.get_monitor(Performance.MEMORY_STATIC) / 1048576.0, 0.1),
		"vram_mb": snappedf(Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED) / 1048576.0, 0.1),
		"pos": _vec3_array(player.global_position) if player != null else [],
		"cell": cell,
		"scene": _scene_path(),
		"npc_count": _nearby_npc_count,
		"npc_errors": _nearby_npc_error_count,
		"ping_ms": snappedf(_last_ping_ms, 0.01),
		"ping_target": _last_ping_target,
	})


# ---------------------------------------------------------------------------
# Nearby NPC scanning and auditing
# ---------------------------------------------------------------------------

## Cell transitions driven by the root "current_cell" meta. Only a real meta change
## triggers a transition, so an explicit log_cell_enter() is not undone by a stale meta.
func _sync_cell_from_meta() -> void:
	var meta_cell := _current_cell()
	if meta_cell == _last_seen_meta_cell:
		return
	_last_seen_meta_cell = meta_cell
	if _last_cell != "" and _last_cell != "UNKNOWN" and _last_cell != meta_cell:
		log_cell_exit(_last_cell)
	if meta_cell != "UNKNOWN":
		if meta_cell != _last_cell:
			log_cell_enter(meta_cell)
	else:
		_last_cell = meta_cell


func _audit_nearby_npcs(now_ms: int) -> void:
	var npcs: Array = _scan_nearby_npcs()
	_last_npc_infos = npcs
	_last_npc_scan_msec = now_ms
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
		# One npc_errors.jsonl row per actor+error signature per 30 s instead of every
		# scan interval (a persistent issue on many actors would otherwise flood the file
		# and the main thread with serialization and disk writes).
		var sig_key := "%s|%s" % [str(info.get("form_id", info.get("editor_id", ""))), "|".join(errors)]
		if now_ms - int(_npc_error_recent.get(sig_key, -1000000)) < 30000:
			continue
		_npc_error_recent[sig_key] = now_ms
		writer.append_json("npc_errors.jsonl", {
			"ts": Time.get_datetime_string_from_system(),
			"frame": Engine.get_process_frames(),
			"npc": info,
		})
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
		"schema_version": SCHEMA_VERSION,
		"timestamp": Time.get_datetime_string_from_system(),
		"trigger": "freeze",
		"context": _freeze_context,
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

	# Last-breath marker for post-mortems, built from thread-safe values only.
	var marker := {
		"schema_version": SCHEMA_VERSION,
		"ts": Time.get_datetime_string_from_system(),
		"session_dir": session_dir,
		"clean_exit": false,
		"frozen": true,
		"context": _freeze_context,
		"freeze_ms": elapsed_ms,
		"frame": frame,
		"freeze_dump": dump_rel,
		"last_event": {"cat": "SYSTEM", "code": "MAIN_THREAD_FREEZE", "ts": Time.get_datetime_string_from_system()},
		"last_ring_entry": last_entry,
		"headless": _headless,
	}
	writer.write_text_now_atomic(session_dir.path_join("last_known_state.json"), JSON.stringify(marker, "	"))


# ---------------------------------------------------------------------------
# Load timing, mods, streaming, script telemetry, markers, asset audit, network stats
# ---------------------------------------------------------------------------

## Log a load or transition duration in ms. Appends to timings.jsonl; a duration at or
## above slow_load_ms also emits a PERF SLOW_TIMING WARN event (deduplicated per name).
func log_timing(name: String, ms: float, extra: Dictionary = {}) -> Dictionary:
	var snapped := snappedf(ms, 0.01)
	var entry := {
		"ts": Time.get_datetime_string_from_system(),
		"frame": Engine.get_process_frames(),
		"name": name,
		"ms": snapped,
	}
	for key in extra.keys():
		entry[key] = extra[key]
	if writer != null:
		writer.append("timings.jsonl", JSON.stringify(entry))
	if ms >= slow_load_ms:
		var payload := {"name": name, "ms": snapped, "threshold_ms": slow_load_ms, "suppressed_count": 0}
		for key in extra.keys():
			payload[key] = extra[key]
		var now_ms := Time.get_ticks_msec()
		_emit_many(dedup.submit("TIMING|%s" % name, _make_event("PERF", "SLOW_TIMING", payload, "WARN"), now_ms, _dedup_window_ms()))
	return entry


## Start mark for begin/end timing around a load or transition.
func begin_timing(_name: String = "") -> int:
	return Time.get_ticks_msec()


func end_timing(name: String, start_msec: int, extra: Dictionary = {}) -> Dictionary:
	return log_timing(name, float(Time.get_ticks_msec() - start_msec), extra)


## Cell enter with optional load duration. Auto-detected from the root "current_cell"
## meta every ring tick; call this explicitly to attach load_ms or extra data.
func log_cell_enter(cell: String, load_ms: float = -1.0, extra: Dictionary = {}) -> void:
	_last_cell = cell
	_cell_entered_msec = Time.get_ticks_msec()
	var payload := {"cell": cell}
	for key in extra.keys():
		payload[key] = extra[key]
	if load_ms >= 0.0:
		payload["load_ms"] = snappedf(load_ms, 0.01)
		log_timing("cell_load", load_ms, {"cell": cell})
	log_event("CELL", "CELL_ENTER", payload)


func log_cell_exit(cell: String, extra: Dictionary = {}) -> void:
	var payload := {"cell": cell}
	if _cell_entered_msec > 0:
		payload["time_in_cell_s"] = snappedf((Time.get_ticks_msec() - _cell_entered_msec) / 1000.0, 0.1)
	for key in extra.keys():
		payload[key] = extra[key]
	log_event("CELL", "CELL_EXIT", payload)
	if _last_cell == cell:
		_last_cell = ""


## Streaming/HLOD/cache sample (backlog, hlod_misses, texture_misses, material_misses...).
func log_streaming(sample: Dictionary) -> void:
	if writer == null:
		return
	var entry := {"ts": Time.get_datetime_string_from_system(), "frame": Engine.get_process_frames()}
	for key in sample.keys():
		entry[key] = sample[key]
	writer.append("streaming.jsonl", JSON.stringify(entry))


## Script/VM telemetry: one scripts.jsonl record per call; calls at or above
## slow_script_ms emit a SCRIPT SLOW_CALL WARN event (deduplicated per name).
func log_script_call(name: String, ms: float, extra: Dictionary = {}) -> void:
	if writer == null:
		return
	var entry := {
		"ts": Time.get_datetime_string_from_system(),
		"frame": Engine.get_process_frames(),
		"name": name,
		"ms": snappedf(ms, 0.01),
	}
	for key in extra.keys():
		entry[key] = extra[key]
	writer.append("scripts.jsonl", JSON.stringify(entry))
	if ms >= slow_script_ms:
		var payload := {"name": name, "ms": snappedf(ms, 0.01), "threshold_ms": slow_script_ms, "suppressed_count": 0}
		for key in extra.keys():
			payload[key] = extra[key]
		var now_ms := Time.get_ticks_msec()
		_emit_many(dedup.submit("SCRIPT|%s" % name, _make_event("SCRIPT", "SLOW_CALL", payload, "WARN"), now_ms, _dedup_window_ms()))


## Network session sample (bytes_sent/received, packets_sent/received, loss_pct,
## jitter_ms, rtt_ms, peers, endpoint...). Stored as the latest sample for snapshots.
func log_network_stats(sample: Dictionary) -> Dictionary:
	var entry := {"ts": Time.get_datetime_string_from_system(), "frame": Engine.get_process_frames()}
	for key in sample.keys():
		entry[key] = sample[key]
	_network_stats = entry.duplicate(true)
	if writer != null:
		writer.append("network_session.jsonl", JSON.stringify(entry))
	return entry


## Game-state breadcrumb: writes markers.jsonl and a GAME event with code = kind.upper().
func mark(kind: String, data: Dictionary = {}) -> Dictionary:
	var code := kind.to_upper()
	if writer != null:
		writer.append("markers.jsonl", JSON.stringify({
			"ts": Time.get_datetime_string_from_system(),
			"frame": Engine.get_process_frames(),
			"kind": code,
			"data": data,
		}))
	return log_event("GAME", code, data, "INFO")


func log_quest_stage(quest: String, stage: int, extra: Dictionary = {}) -> void:
	var data := {"quest": quest, "stage": stage}
	for key in extra.keys():
		data[key] = extra[key]
	mark("quest_stage", data)


func log_location(location_name: String, extra: Dictionary = {}) -> void:
	var data := {"location": location_name}
	for key in extra.keys():
		data[key] = extra[key]
	mark("location", data)


func log_save(save_name: String, extra: Dictionary = {}) -> void:
	var data := {"save": save_name}
	for key in extra.keys():
		data[key] = extra[key]
	mark("save", data)


func log_load(save_name: String, extra: Dictionary = {}) -> void:
	var data := {"save": save_name}
	for key in extra.keys():
		data[key] = extra[key]
	mark("load", data)


func log_player_state(state: String, extra: Dictionary = {}) -> void:
	var data := {"state": state}
	for key in extra.keys():
		data[key] = extra[key]
	mark("player_state", data)


## Read a plugins.txt (explicit path, then GARDEN_PLUGINS_TXT, then user://plugins.txt),
## write mods.json, log SYSTEM MOD_LIST and return the parsed info.
func probe_plugins(path: String = "") -> Dictionary:
	var info: Dictionary = SystemProbeScript.probe_plugins(path)
	_record_plugins(info)
	return info


## Record an already-parsed active plugin list (for hosts that read their own load order).
func record_plugins(plugins: Array, source: String = "runtime") -> Dictionary:
	var info := {"source": source, "count": plugins.size(), "plugins": plugins, "sha256": ""}
	_record_plugins(info)
	return info


func _record_plugins(info: Dictionary) -> void:
	if writer == null:
		return
	var mod_out: Dictionary = info.duplicate(true)
	mod_out["schema_version"] = SCHEMA_VERSION
	writer.post_json(session_dir.path_join("mods.json"), mod_out)
	log_event("SYSTEM", "MOD_LIST", {
		"source": info.get("source", ""),
		"count": info.get("count", 0),
		"plugins": info.get("plugins", []),
	})


## Scan the loaded tree for mesh/audio problems (null mesh, missing material, audio
## players without streams). Writes assets.jsonl and logs ASSET AUDIT. The scan is chunked
## across frames (`asset_audit_nodes_per_frame` nodes per frame) so it never stalls the
## main thread on a big world; the result arrives asynchronously in assets.jsonl and an
## ASSET AUDIT event. Returns the previous completed result (or {} when starting).
func run_asset_audit() -> Dictionary:
	if not is_inside_tree() or writer == null:
		return {}
	if _audit_running:
		return _audit_last_result
	_audit_running = true
	_run_asset_audit_chunked()
	return _audit_last_result


func _run_asset_audit_chunked() -> void:
	var start_usec := Time.get_ticks_usec()
	var result := {
		"meshes_scanned": 0,
		"mesh_issues": [],
		"issue_count": 0,
		"audio_players": 0,
		"audio_playing": 0,
		"audio_missing_stream": 0,
		"nodes_scanned": 0,
	}
	var budget: int = maxi(1, asset_audit_nodes_per_frame)
	var stack: Array = []
	var root_node: Node = get_tree().root if is_inside_tree() else null
	if root_node != null:
		for child in root_node.get_children():
			stack.append(child)
	var processed: int = 0
	while not stack.is_empty():
		var node: Node = stack.pop_back()
		if node == _snapshot_viewport:
			continue
		result["nodes_scanned"] = int(result["nodes_scanned"]) + 1
		if node is MeshInstance3D:
			var mi := node as MeshInstance3D
			result["meshes_scanned"] = int(result["meshes_scanned"]) + 1
			var issue := ""
			if mi.mesh == null:
				issue = "NULL_MESH"
			elif mi.get_active_material(0) == null:
				issue = "MISSING_MATERIAL"
			if issue != "":
				result["issue_count"] = int(result["issue_count"]) + 1
				var issues: Array = result["mesh_issues"]
				if issues.size() < MAX_ASSET_ISSUES:
					issues.append({"path": str(mi.get_path()), "issue": issue})
		elif node is AudioStreamPlayer or node is AudioStreamPlayer2D or node is AudioStreamPlayer3D:
			result["audio_players"] = int(result["audio_players"]) + 1
			if node.has_method("is_playing") and node.call("is_playing"):
				result["audio_playing"] = int(result["audio_playing"]) + 1
			if node.get("stream") == null:
				result["audio_missing_stream"] = int(result["audio_missing_stream"]) + 1
		for child in node.get_children():
			stack.append(child)
		processed += 1
		if processed >= budget:
			processed = 0
			await get_tree().process_frame
			if not is_inside_tree() or _shutting_down:
				_audit_running = false
				return
	result["scan_ms"] = snappedf((Time.get_ticks_usec() - start_usec) / 1000.0, 0.01)
	_audit_last_result = result
	_audit_running = false
	if writer == null:
		return
	var record := {"schema_version": SCHEMA_VERSION, "ts": Time.get_datetime_string_from_system(), "frame": Engine.get_process_frames()}
	for key in result.keys():
		record[key] = result[key]
	writer.append_json("assets.jsonl", record)
	var level := "WARN" if int(result.get("issue_count", 0)) > 0 else "INFO"
	log_event("ASSET", "AUDIT", {
		"meshes_scanned": result.get("meshes_scanned", 0),
		"nodes_scanned": result.get("nodes_scanned", 0),
		"issue_count": result.get("issue_count", 0),
		"audio_players": result.get("audio_players", 0),
		"audio_missing_stream": result.get("audio_missing_stream", 0),
		"scan_ms": result.get("scan_ms", 0.0),
	}, level)


## Snapshot of the last known state, rewritten atomically every lastbreath_interval so a
## hard crash leaves a readable marker of what was happening (last event, input, cell...).
func _publish_last_known_state(clean_exit: bool, extra: Dictionary = {}) -> void:
	if writer == null:
		return
	var player := _get_player()
	var state := {
		"schema_version": SCHEMA_VERSION,
		"ts": Time.get_datetime_string_from_system(),
		"session_dir": session_dir,
		"clean_exit": clean_exit,
		"uptime_s": snappedf((Time.get_ticks_msec() - _session_start_msec) / 1000.0, 0.1),
		"frame": Engine.get_process_frames(),
		"fps": Engine.get_frames_per_second(),
		"frame_time_ms": snappedf(_frame_ms, 0.01),
		"cell": _current_cell(),
		"scene": _scene_path(),
		"pos": _vec3_array(player.global_position) if player != null else [],
		"last_event": {"cat": _last_event_cat, "code": _last_event_code, "ts": _last_event_ts},
		"last_input": _input_history.back() if not _input_history.is_empty() else {},
		"npc_count": _nearby_npc_count,
		"npc_errors": _nearby_npc_error_count,
		"ping_ms": snappedf(_last_ping_ms, 0.01),
		"headless": _headless,
	}
	for key in extra.keys():
		state[key] = extra[key]
	writer.post_json_atomic(session_dir.path_join("last_known_state.json"), state)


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


## Collapse variable tokens (hex ids, decimal numbers) so engine warnings that embed a
## changing form id, frame number or node id still dedup as the same message.
static func _normalize_message(msg: String) -> String:
	var out := ""
	var i := 0
	var n := msg.length()
	while i < n:
		var ch := msg[i]
		if ch == "0" and i + 1 < n and (msg[i + 1] == "x" or msg[i + 1] == "X"):
			var j := i + 2
			while j < n:
				var c := msg[j]
				if (c >= "0" and c <= "9") or (c >= "a" and c <= "f") or (c >= "A" and c <= "F"):
					j += 1
				else:
					break
			if j > i + 2:
				out += "0x#"
				i = j
				continue
			out += ch
			i += 1
			continue
		if ch >= "0" and ch <= "9":
			var k := i + 1
			while k < n and msg[k] >= "0" and msg[k] <= "9":
				k += 1
			out += "#"
			i = k
			continue
		out += ch
		i += 1
	return out


## Scene fallback context for runs where the host does not set the "current_cell" meta.
func _scene_path() -> String:
	if is_inside_tree():
		var tree := get_tree()
		if tree != null:
			var scene := tree.current_scene
			if scene != null and scene.scene_file_path != "":
				if scene.scene_file_path != _last_scene_cache:
					_last_scene_cache = scene.scene_file_path
					_last_scene_change_msec = Time.get_ticks_msec()
				return _last_scene_cache
	# At shutdown current_scene is already cleared; keep the last known scene path.
	return _last_scene_cache


## Cell context. Prefers the host's "current_cell" root meta; otherwise reads the loaded
## cell node's form key meta (Garden Engine writes "fo4_cell_form_key" on the cell root,
## normally WorldspaceStreamer/Cell). Cached for half a second to avoid per-frame scans.
func _current_cell() -> String:
	if not is_inside_tree():
		return _last_cell_cache if _last_cell_cache != "" else "UNKNOWN"
	var tree := get_tree()
	if tree == null:
		return "UNKNOWN"
	var root := tree.root
	if root != null and root.has_meta("current_cell"):
		var meta_cell: String = str(root.get_meta("current_cell", "")).strip_edges()
		if meta_cell != "" and meta_cell != "UNKNOWN":
			return meta_cell
	var now_ms := Time.get_ticks_msec()
	if now_ms - _cell_cache_msec >= 500:
		_cell_cache_msec = now_ms
		var scene := tree.current_scene
		if scene != null:
			var found := ""
			var direct := scene.get_node_or_null("WorldspaceStreamer/Cell")
			if direct != null:
				if direct.has_meta("fo4_cell_form_key"):
					found = str(direct.get_meta("fo4_cell_form_key")).strip_edges()
				if found == "":
					found = str(direct.name)
			if found == "":
				var streamer := scene.get_node_or_null("WorldspaceStreamer")
				if streamer != null:
					for child in streamer.get_children():
						if child.has_meta("fo4_cell_form_key"):
							found = str(child.get_meta("fo4_cell_form_key")).strip_edges()
							if found != "":
								break
			if found != "":
				_last_cell_cache = found
	return _last_cell_cache if _last_cell_cache != "" else "UNKNOWN"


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
	_prune_old_sessions()


## Retention: keep at most max_sessions session folders (including the new one) and stay
## under max_total_session_mb by deleting the oldest sessions first. Never touches files
## outside session_* folders under session_root.
func _prune_old_sessions() -> void:
	if session_root == "":
		return
	var dir := DirAccess.open(session_root)
	if dir == null:
		return
	var sessions: Array = []
	for name in dir.get_directories():
		var n: String = str(name)
		if not n.begins_with("session_"):
			continue
		var p: String = session_root.path_join(n)
		if p == session_dir:
			continue
		if n < session_dir.get_file():
			sessions.append({"path": p, "name": n, "size": _dir_size_mb(p)})
	sessions.sort_custom(func(a, b): return str(a["name"]) < str(b["name"]))
	var total: float = _dir_size_mb(session_dir)
	for s in sessions:
		total += float(s["size"])
	while sessions.size() > maxi(0, max_sessions - 1):
		var old: Dictionary = sessions.pop_front()
		_remove_dir_recursive(str(old["path"]))
		total -= float(old["size"])
	if max_total_session_mb > 0.0:
		while total > max_total_session_mb and not sessions.is_empty():
			var old2: Dictionary = sessions.pop_front()
			_remove_dir_recursive(str(old2["path"]))
			total -= float(old2["size"])


func _dir_size_mb(path: String) -> float:
	var bytes: int = 0
	var d := DirAccess.open(path)
	if d == null:
		return 0.0
	d.include_hidden = true
	d.include_navigational = false
	for f in d.get_files():
		var file := FileAccess.open(path.path_join(str(f)), FileAccess.READ)
		if file != null:
			bytes += file.get_length()
			file.close()
	for sub in d.get_directories():
		var sub_bytes: int = int(_dir_size_mb(path.path_join(str(sub))) * 1048576.0)
		bytes += sub_bytes
	return float(bytes) / 1048576.0


func _remove_dir_recursive(path: String) -> void:
	var d := DirAccess.open(path)
	if d != null:
		d.include_hidden = true
		d.include_navigational = false
		for f in d.get_files():
			DirAccess.remove_absolute(path.path_join(str(f)))
		for sub in d.get_directories():
			_remove_dir_recursive(path.path_join(str(sub)))
	DirAccess.remove_absolute(path)


func _setup_default_keybind() -> void:
	if InputMap.has_action(snapshot_action):
		return
	InputMap.add_action(snapshot_action)
	# F10 by default. GARDEN_DIAG_SNAPSHOT_KEY=<key name> overrides it for QA automation,
	# where synthetic F-key injection can be unreliable on some desktop setups.
	var code: int = KEY_F10
	var key_name: String = OS.get_environment("GARDEN_DIAG_SNAPSHOT_KEY").strip_edges()
	if key_name != "":
		var found: int = OS.find_keycode_from_string(key_name)
		if found != 0:
			code = found
	var ev := InputEventKey.new()
	ev.keycode = code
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
			extra["memory"] = {"peak_ram_mb": _peak_ram_mb, "peak_vram_mb": _peak_vram_mb}
			extra["frame_hitch_events"] = _total_hitch_events
			if _ping_samples > 0:
				var ok_count: int = maxi(1, _ping_samples - _ping_failures)
				extra["ping"] = {
					"samples": _ping_samples,
					"failures": _ping_failures,
					"avg_ok_ms": snappedf(_ping_ok_ms_sum / ok_count, 0.1),
					"last_ms": snappedf(_last_ping_ms, 0.01),
					"last_target": _last_ping_target,
				}
			extra["diag_overhead"] = {
				"frames": _diag_frames,
				"avg_us": snappedf(float(_diag_sum_usec) / maxf(1.0, float(_diag_frames)), 0.1),
				"max_us": _diag_max_usec,
			}
			extra["hitch_events_on_snapshot_frames"] = _snapshot_capture_hitches
			var summary: Dictionary = perf.summary(duration_s, extra)
			summary["schema_version"] = SCHEMA_VERSION
			summary["timestamp"] = Time.get_datetime_string_from_system()
			writer.post_json(session_dir.path_join("performance_summary.json"), summary)
			log_event("PERF", "SESSION_SUMMARY", summary)

		log_event("SYSTEM", "SESSION_END", {
			"duration_s": snappedf(duration_s, 0.1),
			"frames": Engine.get_process_frames(),
			"freeze_dumps": _freeze_dump_counter,
		})
		_publish_last_known_state(true)
		writer.flush(true, Time.get_ticks_msec(), 0, 0)
		writer.shutdown()
