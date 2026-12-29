class_name NpcAuditor
extends RefCounted

## Nearby NPC scanner and anomaly auditor. Pure inspection: no scene changes.
## Actors are expected in the "npcs" group, the player in the "player" group, and spawned
## Fallout 4 actors to carry metadata: form_id, editor_id, current_ai_package, papyrus_errors.

const FELL_THROUGH_WORLD_Y: float = -500.0


static func inspect(npc: Node3D, distance: float) -> Dictionary:
	var errors: Array[String] = []
	var pos: Vector3 = npc.global_position

	# 1. Transform / physics sanity.
	if not pos.is_finite():
		errors.append("INVALID_TRANSFORM_NAN_OR_INF")
	elif pos.y < FELL_THROUGH_WORLD_Y:
		errors.append("FELL_THROUGH_WORLD")

	# 2. Navigation / pathfinding.
	var nav_state: String = "NONE"
	var nav := npc.get_node_or_null("NavigationAgent3D") as NavigationAgent3D
	if nav != null:
		var map: RID = nav.get_navigation_map()
		if map.is_valid() and not nav.is_target_reachable():
			errors.append("NAV_TARGET_UNREACHABLE")
		nav_state = "FINISHED" if nav.is_navigation_finished() else "MOVING"

	# 3. Mesh / material integrity.
	var mesh_count: int = 0
	for child in npc.find_children("*", "MeshInstance3D", true, false):
		mesh_count += 1
		var mi := child as MeshInstance3D
		if mi.mesh == null:
			errors.append("NULL_MESH_ON_%s" % mi.name)
		elif mi.get_active_material(0) == null:
			errors.append("MISSING_MATERIAL_ON_%s" % mi.name)
	if mesh_count == 0:
		errors.append("NO_RENDERABLE_MESHES")

	# 4. Engine / Fallout 4 actor metadata.
	var papyrus_errors: Variant = npc.get_meta("papyrus_errors", [])
	if papyrus_errors is Array:
		for err in papyrus_errors:
			errors.append("PAPYRUS: %s" % str(err))

	var safe_pos := [0.0, 0.0, 0.0]
	if pos.is_finite():
		safe_pos = [snappedf(pos.x, 0.01), snappedf(pos.y, 0.01), snappedf(pos.z, 0.01)]

	return {
		"editor_id": str(npc.get_meta("editor_id", npc.name)),
		"form_id": str(npc.get_meta("form_id", "0x00000000")),
		"distance_m": snappedf(distance, 0.01),
		"position": safe_pos,
		"ai_package": str(npc.get_meta("current_ai_package", "UNKNOWN")),
		"nav_state": nav_state,
		"errors": errors,
	}


## Scan the "npcs" group within radius of player_pos and return one info dictionary per actor.
static func scan(tree: SceneTree, player_pos: Vector3, radius: float) -> Array:
	var results: Array = []
	if tree == null:
		return results
	for node in tree.get_nodes_in_group("npcs"):
		if not (node is Node3D):
			continue
		var npc := node as Node3D
		# Horizontal (XZ) distance: an actor that fell far below the world must still be
		# inside the radius so FELL_THROUGH_WORLD can be reported.
		var pos: Vector3 = npc.global_position
		var dx: float = pos.x - player_pos.x
		var dz: float = pos.z - player_pos.z
		var dist: float = sqrt(dx * dx + dz * dz)
		if dist > radius:
			continue
		results.append(inspect(npc, dist))
	return results
