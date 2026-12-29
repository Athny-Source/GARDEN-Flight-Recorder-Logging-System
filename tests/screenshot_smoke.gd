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
	GardenDiagnostics.auto_screenshot_interval = 0.4
	GardenDiagnostics.perf_sample_interval = 0.4
	await get_tree().create_timer(1.4).timeout
	GardenDiagnostics.trigger_snapshot("manual", true, "smoke")
	await get_tree().create_timer(1.0).timeout
	# Stop periodic snapshots and let the writer finish any in-flight image before inspecting.
	GardenDiagnostics.auto_screenshot_interval = 100000.0
	await get_tree().create_timer(0.5).timeout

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
