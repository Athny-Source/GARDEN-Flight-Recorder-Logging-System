class_name PerformanceTracker
extends RefCounted

## Accumulates frame times for FPS performance logging.
##   - every frame: track() updates the session total (frames, time, worst, hitch counts,
##     0.5 ms frame-time histogram) and the current sample interval (with its own
##     histogram for a per-interval 1% low).
##   - take_interval(): returns one performance.jsonl sample for the elapsed interval and
##     resets the interval accumulators.
##   - summary(): end-of-session numbers, including a histogram-derived 1% low FPS.
## All state stays on the main thread; no locks needed.

const BUCKET_MS: float = 0.5
const BUCKET_COUNT: int = 500  # 0 .. 250 ms
const OVERFLOW_BUCKET: int = 500

var hitch_ms: float = 50.0

var _frames: int = 0
var _total_ms: float = 0.0
var _worst_ms: float = 0.0
var _hitches_50: int = 0
var _hitches_250: int = 0
var _hitches_1000: int = 0
var _histogram: PackedInt32Array = PackedInt32Array()

var _iv_frames: int = 0
var _iv_ms: float = 0.0
var _iv_max_ms: float = 0.0
var _iv_hitches: int = 0
var _iv_histogram: PackedInt32Array = PackedInt32Array()


func _init() -> void:
	_histogram.resize(BUCKET_COUNT + 1)
	_histogram.fill(0)
	_iv_histogram.resize(BUCKET_COUNT + 1)
	_iv_histogram.fill(0)


func track(frame_ms: float) -> void:
	frame_ms = maxf(0.0, frame_ms)
	var bucket: int = clampi(int(frame_ms / BUCKET_MS), 0, OVERFLOW_BUCKET)

	_frames += 1
	_total_ms += frame_ms
	if frame_ms > _worst_ms:
		_worst_ms = frame_ms
	if frame_ms > 50.0:
		_hitches_50 += 1
	if frame_ms > 250.0:
		_hitches_250 += 1
	if frame_ms > 1000.0:
		_hitches_1000 += 1
	_histogram[bucket] = _histogram[bucket] + 1

	_iv_frames += 1
	_iv_ms += frame_ms
	if frame_ms > _iv_max_ms:
		_iv_max_ms = frame_ms
	if frame_ms > hitch_ms:
		_iv_hitches += 1
	_iv_histogram[bucket] = _iv_histogram[bucket] + 1


## Returns one interval sample (or an empty dictionary when no frames were tracked), and
## resets the interval accumulators. `extra` fields are merged into the sample.
func take_interval(extra: Dictionary = {}) -> Dictionary:
	if _iv_frames == 0:
		return {}
	var interval_s: float = maxf(_iv_ms / 1000.0, 1e-6)
	var p99_ms: float = _percentile_ms(_iv_histogram, _iv_frames, _iv_max_ms, 0.99)
	var sample := {
		"ts": Time.get_datetime_string_from_system(),
		"frame": Engine.get_process_frames(),
		"interval_s": snappedf(interval_s, 0.01),
		"frames": _iv_frames,
		"fps_avg": snappedf(_iv_frames / interval_s, 0.1),
		"fps_min": snappedf(1000.0 / maxf(_iv_max_ms, 1e-3), 0.1),
		"fps_1pct_low": snappedf(1000.0 / maxf(p99_ms, 1e-3), 0.1) if p99_ms > 0.0 else 0.0,
		"frame_time_avg_ms": snappedf(_iv_ms / _iv_frames, 0.01),
		"frame_time_p99_ms": snappedf(p99_ms, 0.01),
		"frame_time_max_ms": snappedf(_iv_max_ms, 0.01),
		"hitch_count": _iv_hitches,
	}
	for key in extra.keys():
		sample[key] = extra[key]
	_iv_frames = 0
	_iv_ms = 0.0
	_iv_max_ms = 0.0
	_iv_hitches = 0
	_iv_histogram.fill(0)
	return sample


func summary(duration_s: float, extra: Dictionary = {}) -> Dictionary:
	if _frames == 0:
		return {"duration_s": snappedf(duration_s, 0.1), "frames": 0}
	var total_s: float = maxf(_total_ms / 1000.0, 1e-6)
	var p99_ms: float = _percentile_ms(_histogram, _frames, _worst_ms, 0.99)
	var out := {
		"duration_s": snappedf(duration_s, 0.1),
		"frames": _frames,
		"fps_avg": snappedf(_frames / total_s, 0.1),
		"fps_1pct_low": snappedf(1000.0 / maxf(p99_ms, 1e-3), 0.1) if p99_ms > 0.0 else 0.0,
		"fps_min": snappedf(1000.0 / maxf(_worst_ms, 1e-3), 0.1) if _worst_ms > 0.0 else 0.0,
		"frame_time_avg_ms": snappedf(_total_ms / _frames, 0.01),
		"frame_time_p99_ms": snappedf(p99_ms, 0.01),
		"frame_time_worst_ms": snappedf(_worst_ms, 0.01),
		"hitches_over_50ms": _hitches_50,
		"hitches_over_250ms": _hitches_250,
		"hitches_over_1000ms": _hitches_1000,
		"hitch_threshold_ms": hitch_ms,
	}
	for key in extra.keys():
		out[key] = extra[key]
	return out


func frames_tracked() -> int:
	return _frames


func _percentile_ms(histogram: PackedInt32Array, frames: int, worst_ms: float, p: float) -> float:
	if frames == 0:
		return 0.0
	var target: float = p * float(frames)
	var cumulative: int = 0
	for i in histogram.size():
		cumulative += histogram[i]
		if float(cumulative) >= target:
			if i >= OVERFLOW_BUCKET:
				return worst_ms
			return float(i + 1) * BUCKET_MS
	return worst_ms
