class_name TelemetryRingBuffer
extends RefCounted

## Fixed-capacity in-memory ring of compact telemetry snapshots (one per second by default).
## Thread-safe: the main thread pushes, the watchdog thread reads a copy on a main-thread freeze.

var capacity: int = 60
var _entries: Array = []
var _mutex: Mutex = Mutex.new()


func _init(cap: int = 60) -> void:
	capacity = maxi(1, cap)


func push(entry: Dictionary) -> void:
	_mutex.lock()
	_entries.append(entry)
	while _entries.size() > maxi(1, capacity):
		_entries.pop_front()
	_mutex.unlock()


func snapshot() -> Array:
	_mutex.lock()
	var copy: Array = _entries.duplicate(true)
	_mutex.unlock()
	return copy


func size() -> int:
	_mutex.lock()
	var n: int = _entries.size()
	_mutex.unlock()
	return n


func clear() -> void:
	_mutex.lock()
	_entries.clear()
	_mutex.unlock()
