class_name GardenEngineLogger
extends Logger

## Native Logger hook. Receives every push_error, push_warning, GDScript runtime error,
## shader warning and C++ ERR_PRINT through OS.add_logger(). Entries are queued here and
## drained on the main thread by GardenDiagnostics, so this callback stays allocation-light.
##
## Always pair OS.add_logger() with OS.remove_logger() on shutdown.

const TYPE_LABELS: Array[String] = ["ERROR", "WARNING", "SCRIPT_ERROR", "SHADER_ERROR"]

var _queue: Array[Dictionary] = []
var _mutex: Mutex = Mutex.new()
var _max_queue: int = 2048
var dropped: int = 0
## Script backtraces are only formatted for errors by default. Warning storms (engine
## FrameStall warnings, C# fallback warnings) skip backtrace formatting, which is the
## expensive part of the callback; set true if warning stacks are needed.
var capture_warning_traces: bool = false


func _log_error(function: String, file: String, line: int, code: String,
		rationale: String, _editor_notify: bool, error_type: int,
		script_backtraces: Array[ScriptBacktrace]) -> void:
	var traces: Array[String] = []
	var want_traces: bool = error_type == 0 or error_type == 2 or capture_warning_traces
	if want_traces:
		for bt in script_backtraces:
			if bt == null:
				continue
			if bt.has_method("format"):
				traces.append(bt.format())
			else:
				traces.append(str(bt))

	var label: String = TYPE_LABELS[error_type] if error_type >= 0 and error_type < TYPE_LABELS.size() else "ERROR"
	var msg: String = rationale if rationale != "" else code
	var level: String = "ERROR" if error_type == 0 or error_type == 2 else "WARN"

	var entry := {
		"ts": Time.get_datetime_string_from_system(),
		"type": error_type,
		"level": level,
		"code_label": label,
		"loc": "%s:%d (%s)" % [file, line, function],
		"file": file,
		"line": line,
		"msg": msg,
		"stack": traces,
	}

	_mutex.lock()
	if _queue.size() >= _max_queue:
		_queue.pop_front()
		dropped += 1
	_queue.append(entry)
	_mutex.unlock()


## Called on the main thread once per frame. Returns everything queued since the last drain.
func drain() -> Array[Dictionary]:
	_mutex.lock()
	var batch: Array[Dictionary] = []
	batch.assign(_queue)
	_queue.clear()
	_mutex.unlock()
	return batch


func pending() -> int:
	_mutex.lock()
	var n: int = _queue.size()
	_mutex.unlock()
	return n
