class_name DiagnosticWriter
extends RefCounted

## Background disk writer. The main thread only appends lines to in-memory buffers or
## posts whole tasks (post_text / post_image). One worker thread owns image encoding and
## all file writes, so the main thread never blocks on disk I/O.
##
## Flushing: buffered lines are written when flush() is called and either the byte
## threshold, the time interval or force is met. ERROR/CRITICAL events call flush(true)
## so the line reaches disk immediately.
##
## The watchdog thread uses append_now()/write_text_now(): these take the same file
## mutex as the worker, so a freeze dump cannot interleave with a normal flush.

var session_dir: String

var _thread: Thread = Thread.new()
var _mutex: Mutex = Mutex.new()
var _file_mutex: Mutex = Mutex.new()
var _semaphore: Semaphore = Semaphore.new()
var _queue: Array[Callable] = []
var _buffers: Dictionary = {}  # stream -> PackedStringArray
var _buffered_bytes: int = 0
var _last_flush_msec: int = 0
var _running: bool = false
var _stopping: bool = false
var write_errors: int = 0


func _init(p_session_dir: String) -> void:
	session_dir = p_session_dir


func start() -> void:
	if _running:
		return
	_stopping = false
	_running = true
	_last_flush_msec = Time.get_ticks_msec()
	_thread.start(_worker)


## Main thread: buffer one log line for a stream (file name relative to session_dir).
func append(stream: String, line: String) -> void:
	_mutex.lock()
	if not _buffers.has(stream):
		_buffers[stream] = PackedStringArray()
	var lines: PackedStringArray = _buffers[stream]
	lines.append(line)
	_buffers[stream] = lines
	_buffered_bytes += line.length() + 1
	_mutex.unlock()


func buffered_bytes() -> int:
	_mutex.lock()
	var n: int = _buffered_bytes
	_mutex.unlock()
	return n


## Main thread: hand buffered lines to the worker if thresholds are reached.
## Returns true when a flush was scheduled.
func flush(force: bool, now_ms: int, flush_bytes: int, interval_ms: int) -> bool:
	if not force and _buffered_bytes < flush_bytes and now_ms - _last_flush_msec < interval_ms:
		return false
	_last_flush_msec = now_ms

	_mutex.lock()
	if _buffered_bytes == 0 or _buffers.is_empty():
		_buffers.clear()
		_buffered_bytes = 0
		_mutex.unlock()
		return false
	var batch: Dictionary = _buffers
	_buffers = {}
	_buffered_bytes = 0
	_mutex.unlock()

	if not _running:
		_write_batch(batch)
		return true
	post(func() -> void: _write_batch(batch))
	return true


## Queue an arbitrary task on the writer thread. Runs inline if the worker is not up.
func post(task: Callable) -> void:
	if not _running:
		task.call()
		return
	_mutex.lock()
	_queue.append(task)
	_mutex.unlock()
	_semaphore.post()


func post_text(path: String, text: String) -> void:
	post(func() -> void: _write_text(path, text))


## Serialize JSON on the worker thread, then write the file. Main-thread callers hand over
## the Dictionary and return immediately; the data must not be mutated after posting.
func post_json(path: String, data: Variant, pretty: bool = true) -> void:
	post(func() -> void: _write_text(path, JSON.stringify(data, "	" if pretty else "")))


## Same as post_json, written through a temp file plus rename (last_known_state.json).
func post_json_atomic(path: String, data: Variant, pretty: bool = true) -> void:
	post(func() -> void: _write_atomic(path, JSON.stringify(data, "	" if pretty else "")))


## Buffer a single JSON line on a jsonl stream; serialization runs on the worker thread.
func append_json(stream: String, data: Variant) -> void:
	post(func() -> void: append(stream, JSON.stringify(data)))


## Write a file through a temp file plus rename, so a crash mid-write cannot leave a
## truncated file (used for last_known_state.json).
func post_atomic_text(path: String, text: String) -> void:
	post(func() -> void: _write_atomic(path, text))


## max_edge > 0 downsizes the image (keeping aspect) on the worker thread before saving,
## so 4K/high-DPI windows do not produce huge files or long encode times.
func post_image(path: String, image: Image, lossless: bool, jpg_quality: float = 0.85, max_edge: int = 0) -> void:
	post(func() -> void: _save_image(path, image, lossless, jpg_quality, max_edge))


## Watchdog thread: append directly, bypassing the buffers, under the file mutex.
func append_now(stream: String, lines: PackedStringArray) -> void:
	_file_mutex.lock()
	_append_path(session_dir.path_join(stream), lines)
	_file_mutex.unlock()


## Watchdog thread: write a whole file directly, under the file mutex.
func write_text_now(path: String, text: String) -> void:
	_file_mutex.lock()
	_write_text_unlocked(path, text)
	_file_mutex.unlock()


## Watchdog thread: atomic write (tmp + rename) under the file mutex.
func write_text_now_atomic(path: String, text: String) -> void:
	_file_mutex.lock()
	_write_atomic_locked(path, text)
	_file_mutex.unlock()


## Flush everything, drain the queue, join the worker thread.
func shutdown() -> void:
	if not _running:
		return
	flush(true, Time.get_ticks_msec(), 0, 0)
	_mutex.lock()
	_stopping = true
	_mutex.unlock()
	_semaphore.post()
	_thread.wait_to_finish()
	_running = false


func is_running() -> bool:
	return _running


# ---------------------------------------------------------------------------
# Worker thread
# ---------------------------------------------------------------------------

func _worker() -> void:
	while true:
		_semaphore.wait()
		_mutex.lock()
		var task: Callable = Callable()
		if not _queue.is_empty():
			task = _queue.pop_front()
		var should_stop: bool = _stopping and _queue.is_empty()
		_mutex.unlock()

		if task.is_valid():
			task.call()
		elif should_stop:
			# Tasks queued just before shutdown (e.g. append_json for SESSION_END and the
			# summary) may have added lines to the buffers after the last flush; write
			# whatever is left before leaving.
			_flush_buffers_direct()
			break


func _flush_buffers_direct() -> void:
	_mutex.lock()
	if _buffered_bytes == 0 or _buffers.is_empty():
		_buffers.clear()
		_buffered_bytes = 0
		_mutex.unlock()
		return
	var batch: Dictionary = _buffers
	_buffers = {}
	_buffered_bytes = 0
	_mutex.unlock()
	_write_batch(batch)


func _write_batch(batch: Dictionary) -> void:
	for stream in batch.keys():
		var lines: PackedStringArray = batch[stream]
		_file_mutex.lock()
		_append_path(session_dir.path_join(str(stream)), lines)
		_file_mutex.unlock()


func _write_text(path: String, text: String) -> void:
	_file_mutex.lock()
	_write_text_unlocked(path, text)
	_file_mutex.unlock()


func _write_text_unlocked(path: String, text: String) -> void:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var f: FileAccess = FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		write_errors += 1
		return
	f.store_string(text)
	f.close()


func _write_atomic(path: String, text: String) -> void:
	_file_mutex.lock()
	_write_atomic_locked(path, text)
	_file_mutex.unlock()


func _write_atomic_locked(path: String, text: String) -> void:
	var tmp := path + ".tmp"
	_write_text_unlocked(tmp, text)
	if DirAccess.rename_absolute(tmp, path) == OK:
		return
	# Windows can refuse a rename over an existing or briefly locked file. Never delete
	# the target first: move the old file aside as .prev, put the new file in place, and
	# clean up .prev only on success. A crash at any point leaves either the old or the
	# new state readable (never both gone).
	var prev := path + ".prev"
	if FileAccess.file_exists(path):
		if DirAccess.rename_absolute(path, prev) != OK:
			# Could not move the old file aside (locked): write in place as a last resort.
			_write_text_unlocked(path, text)
			DirAccess.remove_absolute(tmp)
			return
		if DirAccess.rename_absolute(tmp, path) == OK:
			DirAccess.remove_absolute(prev)
			return
		# New file could not be placed: restore the previous file.
		DirAccess.rename_absolute(prev, path)
		_write_text_unlocked(path, text)
		DirAccess.remove_absolute(tmp)
		return
	if DirAccess.rename_absolute(tmp, path) == OK:
		return
	_write_text_unlocked(path, text)
	DirAccess.remove_absolute(tmp)


func _append_path(path: String, lines: PackedStringArray) -> void:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var f: FileAccess = null
	if FileAccess.file_exists(path):
		f = FileAccess.open(path, FileAccess.READ_WRITE)
		if f != null:
			f.seek_end()
	else:
		f = FileAccess.open(path, FileAccess.WRITE)
	if f == null:
		write_errors += 1
		return
	for line in lines:
		f.store_line(line)
	f.close()


func _save_image(path: String, image: Image, lossless: bool, jpg_quality: float, max_edge: int = 0) -> void:
	DirAccess.make_dir_recursive_absolute(path.get_base_dir())
	var to_save: Image = image
	if max_edge > 0 and image != null and not image.is_empty():
		var w: int = image.get_width()
		var h: int = image.get_height()
		var longest: int = maxi(w, h)
		if longest > max_edge:
			var factor: float = float(max_edge) / float(longest)
			var nw: int = maxi(1, int(round(w * factor)))
			var nh: int = maxi(1, int(round(h * factor)))
			var scaled: Image = image.duplicate()
			scaled.resize(nw, nh, Image.INTERPOLATE_BILINEAR)
			to_save = scaled
	var err: Error
	if lossless:
		err = to_save.save_png(path)
	else:
		err = to_save.save_jpg(path, jpg_quality)
	if err != OK:
		write_errors += 1
