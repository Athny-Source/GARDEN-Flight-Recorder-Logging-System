class_name ErrorDeduplicator
extends RefCounted

## Suppresses identical events inside a time window so a broken _process() loop cannot
## fire 60 errors per second into the logs.
##
## First occurrence is emitted immediately. Repeats inside the window are counted and
## dropped. When the window expires, one summary event carrying suppressed_count is
## emitted (either on the next occurrence or from flush_expired()).

var max_keys: int = 1024

# key -> {"start": int msec, "suppressed": int, "event": Dictionary}
var _windows: Dictionary = {}


func submit(key: String, event: Dictionary, now_ms: int, window_ms: int) -> Array:
	var out: Array = []
	if not _windows.has(key):
		if _windows.size() >= max_keys:
			_windows.erase(_windows.keys()[0])
		_open(key, event, now_ms)
		out.append(event)
		return out

	var state: Dictionary = _windows[key]
	if now_ms - int(state["start"]) >= window_ms:
		if int(state["suppressed"]) > 0:
			out.append(_make_summary(state))
		_open(key, event, now_ms)
		out.append(event)
	else:
		state["suppressed"] = int(state["suppressed"]) + 1
	return out


## Emits summaries for windows that expired since the last call. Call once per tick.
func flush_expired(now_ms: int, window_ms: int) -> Array:
	var out: Array = []
	for key in _windows.keys():
		var state: Dictionary = _windows[key]
		if now_ms - int(state["start"]) >= window_ms:
			if int(state["suppressed"]) > 0:
				out.append(_make_summary(state))
			_windows.erase(key)
	return out


func active_keys() -> int:
	return _windows.size()


func clear() -> void:
	_windows.clear()


func _open(key: String, event: Dictionary, now_ms: int) -> void:
	_windows[key] = {"start": now_ms, "suppressed": 0, "event": event}


func _make_summary(state: Dictionary) -> Dictionary:
	var source: Dictionary = state["event"]
	var source_data: Dictionary = source.get("data", {})
	var data: Dictionary = {}
	for k in source_data.keys():
		if k == "stack":
			continue
		data[k] = source_data[k]
	data["suppressed_count"] = int(state["suppressed"])
	data["summary"] = true
	return {
		"ts": Time.get_datetime_string_from_system(),
		"frame": Engine.get_process_frames(),
		"level": source.get("level", "INFO"),
		"cat": source.get("cat", "SYSTEM"),
		"code": source.get("code", ""),
		"data": data,
	}
