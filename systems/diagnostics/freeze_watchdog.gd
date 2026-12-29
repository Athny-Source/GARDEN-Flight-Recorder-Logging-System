class_name FreezeWatchdog
extends RefCounted

## Watches a main-thread heartbeat. When the main thread stops ticking for longer than
## freeze_threshold_ms (an infinite loop in Papyrus/AI/script that never reaches _exit_tree),
## on_freeze is invoked once from this watchdog thread. It fires again only after the
## main thread has recovered and frozen again.
##
## on_freeze runs on the watchdog thread: it must only touch thread-safe state and files,
## never the scene tree.

var freeze_threshold_ms: int = 3000
var poll_interval_ms: int = 500
var on_freeze: Callable = Callable()
var freeze_count: int = 0

var _thread: Thread = Thread.new()
var _mutex: Mutex = Mutex.new()
var _heartbeat_msec: int = 0
var _stop: bool = false
var _running: bool = false
var _frozen: bool = false
var _healthy_since_msec: int = 0


func start() -> void:
	if _running:
		return
	_heartbeat_msec = Time.get_ticks_msec()
	_stop = false
	_frozen = false
	_running = true
	_thread.start(_loop)


## Call every main-thread frame. Pass the frame's already-read ms timestamp to avoid a
## second clock read.
func beat(now_ms: int = -1) -> void:
	if now_ms < 0:
		now_ms = Time.get_ticks_msec()
	_mutex.lock()
	_heartbeat_msec = now_ms
	_mutex.unlock()


func stop() -> void:
	if not _running:
		return
	_mutex.lock()
	_stop = true
	_mutex.unlock()
	_thread.wait_to_finish()
	_running = false


func is_running() -> bool:
	return _running


func _loop() -> void:
	while true:
		OS.delay_msec(maxi(10, poll_interval_ms))
		_mutex.lock()
		var stop: bool = _stop
		var heartbeat: int = _heartbeat_msec
		_mutex.unlock()
		if stop:
			break

		var now_ms: int = Time.get_ticks_msec()
		var stalled_ms: int = now_ms - heartbeat
		if stalled_ms >= freeze_threshold_ms:
			_healthy_since_msec = 0
			if not _frozen:
				_frozen = true
				freeze_count += 1
				if on_freeze.is_valid():
					on_freeze.call(stalled_ms)
		else:
			# Re-arm only after the main thread has stayed healthy for a full threshold
			# window. Without this, a stuttering load that briefly ticks between 3 s stalls
			# fires a freeze dump every few seconds for the same episode.
			if _healthy_since_msec == 0:
				_healthy_since_msec = now_ms
			elif now_ms - _healthy_since_msec >= freeze_threshold_ms:
				_frozen = false
	_running = false
