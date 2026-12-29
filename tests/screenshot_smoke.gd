extends Control

## Windowed smoke test: needs a real display. Verifies periodic JPG snapshots, the manual
## lossless PNG (F10 path) and their paired state JSON with real viewport images.

var _failures: int = 0


func _ready() -> void:
	var bg := ColorRect.new()
	bg.color = Color(0.16, 0.11, 0.08)
	bg.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(bg)
	var label := Label.new()
	label.text = "GARDEN Flight Recorder screenshot smoke test"
	label.add_theme_font_size_override("font_size", 20)
	label.set_anchors_preset(Control.PRESET_CENTER)
	add_child(label)

	await get_tree().process_frame
	var dir: String = GardenDiagnostics.session_dir
	print("smoke session dir: %s" % dir)
	if DisplayServer.get_name() == "headless":
		print("[FAIL] screenshot smoke needs a display, not headless")
		get_tree().quit(2)
		return

	GardenDiagnostics.flush_interval = 0.1
	GardenDiagnostics.flush_bytes = 1
	GardenDiagnostics.auto_screenshot_interval = 100000.0
	GardenDiagnostics.perf_sample_interval = 0.4
	await get_tree().create_timer(0.4).timeout

	var main_size: Vector2i = get_viewport().get_texture().get_size()

	# 1) Full-resolution manual snapshot (direct readback path).
	GardenDiagnostics.snapshot_max_edge = 0
	GardenDiagnostics.trigger_snapshot("manual", true, "smoke_full")
	await get_tree().create_timer(0.7).timeout

	# 2) Capped snapshot: snapshot_max_edge = 128 forces the SubViewport downscale path.
	GardenDiagnostics.snapshot_max_edge = 128
	GardenDiagnostics.trigger_snapshot("manual", true, "smoke_cap")
	await get_tree().create_timer(0.8).timeout

	# 3) Periodic auto JPGs at the capped edge.
	GardenDiagnostics.auto_screenshot_interval = 0.4
	await get_tree().create_timer(0.9).timeout
	GardenDiagnostics.auto_screenshot_interval = 100000.0
	await get_tree().create_timer(0.6).timeout

	var files := _list_files(dir.path_join("snapshots"))
	var jpgs: Array = []
	var pngs: Array = []
	var jsons: Array = []
	for f in files:
		if f.ends_with(".jpg"):
			jpgs.append(f)
		elif f.ends_with(".png"):
			pngs.append(f)
		elif f.ends_with(".json"):
			jsons.append(f)

	_check("periodic JPG snapshot written", not jpgs.is_empty(), str(files))
	_check("manual lossless PNG written", not pngs.is_empty(), str(files))
	_check("state JSON written for both", jsons.size() >= 2, "n=%d" % jsons.size())

	var sys_info := _parse_json(_read_text(dir.path_join("system_info.json")))
	var gpu: Dictionary = sys_info.get("gpu", {})
	_check("system_info.json records the real GPU adapter in windowed mode",
		str(gpu.get("adapter_name", "")) != "" and not str(gpu.get("adapter_name", "")).begins_with("headless"),
		str(gpu))
	_check("performance.jsonl written", _read_text(dir.path_join("performance.jsonl")) != "")

	for f in jpgs:
		var p: String = dir.path_join("snapshots").path_join(str(f))
		_check("JPG %s is a real JPEG" % f, _size(p) > 500 and _starts_with(p, [0xFF, 0xD8]))
	for f in pngs:
		var p: String = dir.path_join("snapshots").path_join(str(f))
		_check("PNG %s is a real PNG" % f, _size(p) > 500 and _starts_with(p, [0x89, 0x50, 0x4E, 0x47]))

	for f in jsons:
		var p: String = dir.path_join("snapshots").path_join(str(f))
		var state: Dictionary = _parse_json(_read_text(p))
		var img_file: String = str(state.get("screenshot", "")).get_file()
		if state.get("trigger", "") == "manual":
			_check("manual PNG paired in state JSON", img_file.ends_with(".png") and FileAccess.file_exists(p.get_base_dir().path_join(img_file)))
		elif state.get("trigger", "") == "auto":
			_check("auto JPG paired in state JSON", img_file.ends_with(".jpg") and FileAccess.file_exists(p.get_base_dir().path_join(img_file)))
		_check("no image_error for %s" % f, str(state.get("image_error", "")) == "")

	# Image dimension checks across the full-res and downscaled capture paths.
	var snap_dir: String = dir.path_join("snapshots")
	var full_state: Dictionary = {}
	var cap_state: Dictionary = {}
	for f in jsons:
		var st: Dictionary = _parse_json(_read_text(snap_dir.path_join(str(f))))
		if st.get("trigger", "") != "manual":
			continue
		var r: String = str(st.get("reason", ""))
		if r == "smoke_full":
			full_state = st
		elif r == "smoke_cap":
			cap_state = st
	_check("full-resolution manual snapshot state present", not full_state.is_empty())
	_check("capped manual snapshot state present", not cap_state.is_empty())
	if not full_state.is_empty():
		var full_loaded := _load_png(snap_dir.path_join(str(full_state.get("screenshot", "")).get_file()))
		_check("full-res PNG matches viewport size",
			full_loaded != null and full_loaded.get_width() == main_size.x and full_loaded.get_height() == main_size.y,
			"%s vs %s" % [("%dx%d" % [full_loaded.get_width(), full_loaded.get_height()]) if full_loaded != null else "no image", str(main_size)])
		var full_sz: Array = full_state.get("image_size", [])
		_check("full-res state records image_size",
			full_sz.size() == 2 and int(full_sz[0]) == main_size.x and int(full_sz[1]) == main_size.y, str(full_sz))
	if not cap_state.is_empty():
		var cap_loaded := _load_png(snap_dir.path_join(str(cap_state.get("screenshot", "")).get_file()))
		var longest: int = maxi(main_size.x, main_size.y)
		var factor: float = 128.0 / float(longest)
		var exp_w: int = maxi(1, int(round(main_size.x * factor)))
		var exp_h: int = maxi(1, int(round(main_size.y * factor)))
		_check("capped PNG captured at max edge 128 (downscaled readback)",
			cap_loaded != null and cap_loaded.get_width() == exp_w and cap_loaded.get_height() == exp_h,
			"expected %dx%d got %s" % [exp_w, exp_h, ("%dx%d" % [cap_loaded.get_width(), cap_loaded.get_height()]) if cap_loaded != null else "no image"])
		var cap_sz: Array = cap_state.get("image_size", [])
		_check("capped state records image_size",
			cap_sz.size() == 2 and int(cap_sz[0]) == exp_w and int(cap_sz[1]) == exp_h, str(cap_sz))
	for f in jpgs:
		# Only the periodic auto snapshots are guaranteed to be taken after the cap is set;
		# event snapshots can fire earlier in the run at full resolution.
		if not str(f).begins_with("auto_"):
			continue
		var jpg_state: Dictionary = _parse_json(_read_text(snap_dir.path_join(str(f).replace(".jpg", ".json"))))
		var size_arr: Array = jpg_state.get("image_size", [])
		var w: int = int(size_arr[0]) if size_arr.size() == 2 else 0
		var h: int = int(size_arr[1]) if size_arr.size() == 2 else 0
		_check("auto JPG %s captured at max edge 128 (%dx%d)" % [f, w, h], w > 0 and maxi(w, h) <= 128)

	print("SMOKE RESULT: %s" % ("ALL SMOKE CHECKS PASSED" if _failures == 0 else "%d CHECK(S) FAILED" % _failures))
	get_tree().quit(0 if _failures == 0 else 1)


func _check(name: String, ok: bool, detail: String = "") -> void:
	if ok:
		print("[PASS] %s" % name)
	else:
		_failures += 1
		print("[FAIL] %s%s" % [name, ("  (" + detail + ")") if detail != "" else ""])


func _read_text(path: String) -> String:
	if not FileAccess.file_exists(path):
		return ""
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return ""
	var text := f.get_as_text()
	f.close()
	return text


func _parse_json(text: String) -> Dictionary:
	var parsed: Variant = JSON.parse_string(text)
	if parsed is Dictionary:
		return parsed
	return {}


func _list_files(dir_path: String) -> Array:
	var out: Array = []
	var d := DirAccess.open(dir_path)
	if d == null:
		return out
	d.list_dir_begin()
	var f := d.get_next()
	while f != "":
		if not d.current_is_dir():
			out.append(f)
		f = d.get_next()
	d.list_dir_end()
	return out


func _size(path: String) -> int:
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return 0
	var n := f.get_length()
	f.close()
	return n


func _load_png(path: String) -> Image:
	if not FileAccess.file_exists(path):
		return null
	var img := Image.new()
	if img.load_png_from_buffer(FileAccess.get_file_as_bytes(path)) != OK:
		return null
	return img


func _starts_with(path: String, expected: Array) -> bool:
	var f := FileAccess.open(path, FileAccess.READ)
	if f == null:
		return false
	var data := f.get_buffer(expected.size())
	f.close()
	if data.size() != expected.size():
		return false
	for i in expected.size():
		if data[i] != expected[i]:
			return false
	return true
