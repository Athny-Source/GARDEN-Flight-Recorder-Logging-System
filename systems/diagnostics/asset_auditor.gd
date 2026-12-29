class_name AssetAuditor
extends RefCounted

## On-demand integrity audit over the loaded scene tree: meshes without a resource,
## meshes without a material, audio players with problems. Intended for manual snapshots
## (F10) or an explicit call, because a full tree scan is too heavy for a per-frame path.
## Results are limited to MAX_ISSUES entries; issue_count still holds the full total.

const MAX_ISSUES: int = 50


static func audit(tree: SceneTree) -> Dictionary:
	var result := {
		"meshes_scanned": 0,
		"mesh_issues": [],
		"issue_count": 0,
		"audio_players": 0,
		"audio_playing": 0,
		"audio_missing_stream": 0,
	}
	if tree == null:
		return result

	for node in tree.root.find_children("*", "MeshInstance3D", true, false):
		var mi := node as MeshInstance3D
		result["meshes_scanned"] = int(result["meshes_scanned"]) + 1
		var issue := ""
		if mi.mesh == null:
			issue = "NULL_MESH"
		elif mi.get_active_material(0) == null:
			issue = "MISSING_MATERIAL"
		if issue != "":
			result["issue_count"] = int(result["issue_count"]) + 1
			var issues: Array = result["mesh_issues"]
			if issues.size() < MAX_ISSUES:
				issues.append({"path": str(mi.get_path()), "issue": issue})

	for type_name in ["AudioStreamPlayer", "AudioStreamPlayer2D", "AudioStreamPlayer3D"]:
		for node in tree.root.find_children("*", type_name, true, false):
			result["audio_players"] = int(result["audio_players"]) + 1
			var player := node as Node
			if player.has_method("is_playing") and player.call("is_playing"):
				result["audio_playing"] = int(result["audio_playing"]) + 1
			var stream: Variant = player.get("stream")
			if stream == null:
				result["audio_missing_stream"] = int(result["audio_missing_stream"]) + 1

	return result
