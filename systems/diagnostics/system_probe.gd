class_name SystemProbe
extends RefCounted

## Collects a snapshot of the machine the session ran on: OS, CPU, memory, GPU and display.
## Written once per session to system_info.json and embedded in SESSION_START.
## Deliberately excludes user-identifying data: no username, hostname, MAC or public IP.


static func collect(plugins_path: String = "", include_user_args: bool = false, schema_version: int = 1) -> Dictionary:
	return {
		"schema_version": schema_version,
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
		# User CLI args are excluded by default (they can contain account names/paths).
		"cmdline_user_args": OS.get_cmdline_user_args() if include_user_args else [],
	}


## Normalise a directory path for cross-platform use: forward slashes, no quotes, no
## trailing separator (except roots like "user://" or "C:/"), fallback when empty.
static func normalize_dir_path(path: String) -> String:
	var out := path.strip_edges().replace("\\", "/")
	if out.length() >= 2 and out.begins_with("\"") and out.ends_with("\""):
		out = out.substr(1, out.length() - 2).strip_edges()
	while out.length() > 1 and out.ends_with("/") and not out.ends_with("://") and not out.ends_with(":/"):
		out = out.substr(0, out.length() - 1)
	if out == "":
		out = "user://diagnostic_logs"
	return out


## Candidate plugins.txt locations in priority order, per platform. Windows and Linux
## desktop paths are included, then a project-local override, then the env/path argument.
static func plugin_candidates() -> Array:
	var out: Array = []
	var os_name := OS.get_name()
	if os_name == "Windows":
		var local_app_data: String = OS.get_environment("LOCALAPPDATA").replace("\\", "/")
		if local_app_data != "":
			out.append(local_app_data.path_join("Fallout4/plugins.txt"))
		var profile: String = OS.get_environment("USERPROFILE").replace("\\", "/")
		if profile != "":
			out.append(profile.path_join("Documents/My Games/Fallout4/plugins.txt"))
	elif os_name == "Linux":
		var home: String = OS.get_environment("HOME")
		if home != "":
			# Garden Engine's Linux FO4 data root (GameLoader looks here first).
			out.append(home.path_join(".local/share/Fallout4/plugins.txt"))
			out.append(home.path_join(".local/share/Steam/steamapps/compatdata/377160/pfx/drive_c/users/steamuser/AppData/Local/Fallout4/plugins.txt"))
		var compat: String = OS.get_environment("STEAM_COMPAT_DATA_PATH").replace("\\", "/")
		if compat != "":
			out.append(compat.path_join("pfx/drive_c/users/steamuser/AppData/Local/Fallout4/plugins.txt"))
	out.append("user://plugins.txt")
	return out


## Reads a Fallout-style plugins.txt: one plugin per line, BOM/CRLF tolerated, "*" prefix
## and "#" comments stripped. Search order: explicit path, GARDEN_PLUGINS_TXT, platform
## candidates, user://plugins.txt. Returns {"source", "count", "plugins", "sha256"} or an
## empty list when nothing exists. Never fails.
static func probe_plugins(plugins_path: String = "") -> Dictionary:
	var out := {"source": "", "count": 0, "plugins": [], "sha256": ""}
	var path: String = plugins_path.strip_edges()
	if path == "":
		path = OS.get_environment("GARDEN_PLUGINS_TXT").strip_edges()
	if path != "" and path.begins_with("\"") and path.ends_with("\""):
		path = path.substr(1, path.length() - 2)
	if path == "":
		for candidate in plugin_candidates():
			if FileAccess.file_exists(candidate):
				path = candidate
				break
	if path == "" or not FileAccess.file_exists(path):
		return out
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return out
	var text := f.get_as_text()
	f.close()
	if text.begins_with("\uFEFF"):
		text = text.substr(1)
	var plugins: Array = []
	for raw_line in text.split("\n"):
		var line := raw_line.strip_edges()
		if line == "" or line.begins_with("#"):
			continue
		if line.begins_with("*"):
			line = line.substr(1).strip_edges()
		if line != "":
			plugins.append(line)
	out["source"] = path.replace("\\", "/")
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
	var current_screen: int = DisplayServer.window_get_current_screen()
	if current_screen < 0:
		current_screen = 0
	var screen_size: Vector2i = DisplayServer.screen_get_size(current_screen)
	var window_size: Vector2i = DisplayServer.window_get_size()
	var refresh_rate: float = DisplayServer.screen_get_refresh_rate(current_screen)
	if refresh_rate < 0.0:
		refresh_rate = 0.0
	var info := {
		"server": DisplayServer.get_name(),
		"screen_count": DisplayServer.get_screen_count(),
		"current_screen": current_screen,
		"screen_width": screen_size.x,
		"screen_height": screen_size.y,
		"window_width": window_size.x,
		"window_height": window_size.y,
		"dpi": DisplayServer.screen_get_dpi(current_screen),
		"refresh_rate": snappedf(refresh_rate, 0.1),
		"scale": 1.0,
	}
	if DisplayServer.has_method("screen_get_scale"):
		info["scale"] = snappedf(float(DisplayServer.call("screen_get_scale", current_screen)), 0.01)
	return info
