class_name SystemProbe
extends RefCounted

## Collects a snapshot of the machine the session ran on: OS, CPU, memory, GPU and display.
## Written once per session to system_info.json and embedded in SESSION_START.
## Deliberately excludes user-identifying data: no username, hostname, MAC or public IP.


static func collect(plugins_path: String = "") -> Dictionary:
	return {
		"timestamp": Time.get_datetime_string_from_system(),
		"engine": Engine.get_version_info(),
		"project": {
			"name": str(ProjectSettings.get_setting("application/config/name", "")),
			"version": str(ProjectSettings.get_setting("application/config/version", "")),
		},
		"os": _os_info(),
		"cpu": {
			"model": OS.get_processor_name(),
			"logical_cores": OS.get_processor_count(),
		},
		"memory": _memory_info(),
		"gpu": _gpu_info(),
		"display": _display_info(),
		"settings": _settings_info(),
		"audio": _audio_info(),
		"mods": probe_plugins(plugins_path),
		"cmdline_user_args": OS.get_cmdline_user_args(),
	}


## Reads a Fallout-style plugins.txt: one plugin per line, "*" prefix and "#" comments
## stripped. Returns {"source", "count", "plugins", "sha256"} or an empty list when the
## file is missing. Never fails.
static func probe_plugins(plugins_path: String = "") -> Dictionary:
	var path: String = plugins_path
	if path == "":
		path = OS.get_environment("GARDEN_PLUGINS_TXT")
	if path == "":
		path = "user://plugins.txt"
	var out := {"source": "", "count": 0, "plugins": [], "sha256": ""}
	if path == "" or not FileAccess.file_exists(path):
		return out
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return out
	var text := f.get_as_text()
	f.close()
	var plugins: Array = []
	for raw_line in text.split("\n"):
		var line := raw_line.strip_edges()
		if line == "" or line.begins_with("#"):
			continue
		if line.begins_with("*"):
			line = line.substr(1).strip_edges()
		if line != "":
			plugins.append(line)
	out["source"] = path
	out["count"] = plugins.size()
	out["plugins"] = plugins
	out["sha256"] = text.sha256_text()
	return out


static func _settings_info() -> Dictionary:
	var project_settings := {}
	for key in [
		"rendering/renderer/rendering_method",
		"rendering/anti_aliasing/quality/msaa_3d",
		"rendering/anti_aliasing/quality/screen_space_aa",
		"rendering/scaling_3d/mode",
		"display/window/vsync/vsync_mode",
		"application/run/max_fps",
		"physics/common/physics_ticks_per_second",
		"debug/settings/gdscript/always_track_call_stacks",
		"garden/lighting_tier",
	]:
		if ProjectSettings.has_setting(key):
			var value: Variant = ProjectSettings.get_setting(key)
			if value != null:
				project_settings[key] = value
	return {
		"max_fps": Engine.max_fps,
		"physics_ticks_per_second": Engine.physics_ticks_per_second,
		"vsync_mode": DisplayServer.window_get_vsync_mode(),
		"window_mode": DisplayServer.window_get_mode(),
		"project_settings": project_settings,
	}


static func _audio_info() -> Dictionary:
	return {
		"driver": AudioServer.get_driver_name(),
		"mix_rate": AudioServer.get_mix_rate(),
		"output_latency_ms": snappedf(AudioServer.get_output_latency() * 1000.0, 0.1),
		"buses": AudioServer.get_bus_count(),
	}


static func _os_info() -> Dictionary:
	var info := {
		"name": OS.get_name(),
		"version": OS.get_version(),
		"distribution": "",
		"kernel": "",
		"architecture": Engine.get_architecture_name(),
		"locale": OS.get_locale(),
		"timezone": str(Time.get_time_zone_from_system().get("name", "")),
		"debug_build": OS.is_debug_build(),
	}
	if OS.has_method("get_distribution_name"):
		info["distribution"] = OS.call("get_distribution_name")
	if OS.has_method("get_kernel_version"):
		info["kernel"] = OS.call("get_kernel_version")
	return info


static func _memory_info() -> Dictionary:
	var mem: Dictionary = OS.get_memory_info()
	return {
		"total_mb": snappedf(float(mem.get("physical", 0)) / 1048576.0, 0.1),
		"free_mb": snappedf(float(mem.get("free", 0)) / 1048576.0, 0.1),
		"available_mb": snappedf(float(mem.get("available", 0)) / 1048576.0, 0.1),
	}


static func _gpu_info() -> Dictionary:
	var adapter_name: String = RenderingServer.get_video_adapter_name()
	if adapter_name == "":
		adapter_name = "headless (no renderer)" if DisplayServer.get_name() == "headless" else "unknown"
	var driver_info: Array = []
	if OS.has_method("get_video_adapter_driver_info"):
		var info: Variant = OS.call("get_video_adapter_driver_info")
		if info is Array or info is PackedStringArray:
			driver_info = Array(info)
	return {
		"adapter_name": adapter_name,
		"adapter_vendor": RenderingServer.get_video_adapter_vendor(),
		"adapter_api_version": RenderingServer.get_video_adapter_api_version(),
		"driver_info": driver_info,
		"rendering_method": RenderingServer.get_current_rendering_method(),
		"rendering_driver": RenderingServer.get_current_rendering_driver_name(),
		"video_mem_used_mb": snappedf(Performance.get_monitor(Performance.RENDER_VIDEO_MEM_USED) / 1048576.0, 0.1),
	}


static func _display_info() -> Dictionary:
	var screen_size: Vector2i = DisplayServer.screen_get_size()
	var window_size: Vector2i = DisplayServer.window_get_size()
	return {
		"server": DisplayServer.get_name(),
		"screen_width": screen_size.x,
		"screen_height": screen_size.y,
		"window_width": window_size.x,
		"window_height": window_size.y,
		"dpi": DisplayServer.screen_get_dpi(),
	}
