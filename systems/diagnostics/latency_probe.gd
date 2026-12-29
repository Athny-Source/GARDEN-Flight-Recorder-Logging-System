class_name LatencyProbe
extends RefCounted

## Background internet latency probe.
## Every interval_s, on its own thread, opens a TCP connection to each configured target
## and measures the time from connect_to_host() to STATUS_CONNECTED (ms). DNS resolution
## is included for hostname targets. Results are queued and drained on the main thread
## via poll_results(), so all logging stays on the main thread.
##
## Targets: Array of {"label": String, "host": String, "port": int}.
## The probe never uploads anything; it only measures connect time to the configured hosts.

var targets: Array = []
var interval_s: float = 15.0
var timeout_ms: int = 1500

var _thread: Thread = Thread.new()
var _mutex: Mutex = Mutex.new()
var _stop: bool = false
var _running: bool = false
var _results: Array = []


func start(p_targets: Array, p_interval_s: float, p_timeout_ms: int) -> void:
	if _running:
		stop()
	targets = p_targets.duplicate(true)
	interval_s = maxf(0.1, p_interval_s)
	timeout_ms = maxi(50, p_timeout_ms)
	_mutex.lock()
	_results.clear()
	_stop = false
	_mutex.unlock()
	_running = true
	_thread.start(_loop)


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


## Main thread: take all results collected since the last poll.
func poll_results() -> Array:
	_mutex.lock()
	var out: Array = _results.duplicate(true)
	_results.clear()
	_mutex.unlock()
	return out


func _should_stop() -> bool:
	_mutex.lock()
	var stop: bool = _stop
	_mutex.unlock()
	return stop


func _loop() -> void:
	while not _should_stop():
		for target in targets:
			if _should_stop():
				break
			var result: Dictionary = _probe_one(target)
			_mutex.lock()
			_results.append(result)
			_mutex.unlock()

		# Sleep the interval in short slices so stop() is quick.
		var slept_ms: int = 0
		var total_ms: int = int(interval_s * 1000.0)
		while slept_ms < total_ms:
			if _should_stop():
				break
			var slice: int = mini(100, total_ms - slept_ms)
			OS.delay_msec(slice)
			slept_ms += slice
	_running = false


func _probe_one(target: Dictionary) -> Dictionary:
	var host: String = str(target.get("host", ""))
	var label: String = str(target.get("label", host))
	var port: int = int(target.get("port", 80))

	var started_usec: int = Time.get_ticks_usec()
	var peer := StreamPeerTCP.new()
	var err: Error = peer.connect_to_host(host, port)
	var ok: bool = false
	var reason: String = ""
	var elapsed_ms: float = -1.0

	if err != OK:
		reason = "init_failed"
	else:
		while true:
			if _should_stop():
				reason = "stopped"
				break
			peer.poll()
			var status: int = peer.get_status()
			if status == StreamPeerTCP.STATUS_CONNECTED:
				ok = true
				elapsed_ms = (Time.get_ticks_usec() - started_usec) / 1000.0
				break
			if status == StreamPeerTCP.STATUS_ERROR or status == StreamPeerTCP.STATUS_NONE:
				reason = "connect_failed"
				break
			if (Time.get_ticks_usec() - started_usec) / 1000.0 >= float(timeout_ms):
				reason = "timeout"
				break
			OS.delay_msec(1)
		peer.disconnect_from_host()

	return {
		"ts": Time.get_datetime_string_from_system(),
		"target": label,
		"host": host,
		"port": port,
		"ok": ok,
		"ms": snappedf(elapsed_ms, 0.01),
		"reason": reason,
	}
