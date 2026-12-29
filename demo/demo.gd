extends Control

## Manual demo scene for the diagnostics autoload.
## Spawns a fake player and three actors (one healthy, one with no renderable mesh,
## one that fell through the world) so the NPC auditor has something to report,
## and shows a live status line. Press F10 for a manual lossless snapshot.

var _title: Label
var _status: Label
var _info: Label
var _tick: float = 0.0


func _ready() -> void:
	var bg := ColorRect.new()
	bg.color = Color(0.07, 0.06, 0.05)
	bg.set_anchors_preset(Control.PRESET_FULL_RECT)
	add_child(bg)

	var box := VBoxContainer.new()
	box.set_anchors_preset(Control.PRESET_FULL_RECT)
	box.offset_left = 24
	box.offset_top = 24
	box.offset_right = -24
	box.offset_bottom = -24
	add_child(box)

	_title = Label.new()
	_title.text = "GARDEN: Flight Recorder & Logging System"
	_title.add_theme_font_size_override("font_size", 26)
	box.add_child(_title)

	_info = Label.new()
	_info.text = "Always-on diagnostics demo. Press F10 for a manual lossless snapshot.\nPeriodic JPG snapshots run every %d seconds, NPC audit every %d seconds." % [
		int(GardenDiagnostics.auto_screenshot_interval), int(GardenDiagnostics.npc_scan_interval)]
	box.add_child(_info)

	_status = Label.new()
	box.add_child(_status)

	_spawn_actors()


func _spawn_actors() -> void:
	var player := Node3D.new()
	player.name = "Player"
	player.position = Vector3.ZERO
	player.add_to_group("player")
	add_child(player)
	get_tree().root.set_meta("current_cell", "DemoCell")

	add_child(_make_npc("GoodBot", "0x00010001", Vector3(3, 0, 0), true, true, "SandboxDemo"))
	add_child(_make_npc("BrokenBot", "0x00010002", Vector3(5, 0, 0), false, false, "PatrolDemo"))
	add_child(_make_npc("FellBot", "0x00010003", Vector3(2, -600, 0), true, true, "SandboxDemo"))

	var audio := AudioStreamPlayer.new()
	audio.name = "DemoRadio"
	add_child(audio)

	# Breadcrumb/timing API examples.
	GardenDiagnostics.log_timing("demo_world_load", 1234.5, {"cell": "DemoCell"})
	GardenDiagnostics.log_streaming({"backlog": 0, "hlod_misses": 0})
	GardenDiagnostics.log_quest_stage("DemoQuest", 10)
	GardenDiagnostics.log_script_call("demo_ai.update", 12.5)


func _make_npc(editor_id: String, form_id: String, pos: Vector3, with_mesh: bool, with_material: bool, ai_package: String) -> Node3D:
	var npc := Node3D.new()
	npc.name = editor_id
	npc.position = pos
	npc.add_to_group("npcs")
	npc.set_meta("editor_id", editor_id)
	npc.set_meta("form_id", form_id)
	npc.set_meta("current_ai_package", ai_package)
	if with_mesh:
		var mi := MeshInstance3D.new()
		mi.name = "Body"
		mi.mesh = BoxMesh.new()
		if with_material:
			mi.material_override = StandardMaterial3D.new()
		npc.add_child(mi)
	return npc


func _process(delta: float) -> void:
	_tick += delta
	if _tick < 0.25:
		return
	_tick = 0.0
	_status.text = "Session: %s\nFPS: %d   Nearby NPCs: %d   With errors: %d" % [
		GardenDiagnostics.session_dir,
		Engine.get_frames_per_second(),
		GardenDiagnostics._nearby_npc_count,
		GardenDiagnostics._nearby_npc_error_count,
	]
