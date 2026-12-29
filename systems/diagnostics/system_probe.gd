class_name SystemProbe
extends RefCounted

## Collects a snapshot of the machine the session ran on: OS, CPU, memory, GPU and display.
## Written once per session to system_info.json and embedded in SESSION_START.
## Deliberately excludes user-identifying data: no username, hostname, MAC or public IP.


static func collect() -> Dictionary:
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
	return {
		"adapter_name": adapter_name,
		"adapter_vendor": RenderingServer.get_video_adapter_vendor(),
		"adapter_api_version": RenderingServer.get_video_adapter_api_version(),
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
	}
