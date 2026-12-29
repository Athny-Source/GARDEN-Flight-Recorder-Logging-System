class_name NpcAuditor
extends RefCounted

## Nearby NPC scanner and anomaly auditor. Pure inspection: no scene changes.
## Actors are expected in the "npcs" group, the player in the "player" group, and spawned
## Fallout 4 actors to carry metadata: form_id, editor_id, current_ai_package, papyrus_errors.

const FELL_THROUGH_WORLD_Y: float = -500.0

# Garden Engine actor conventions (read-only fallbacks; meta names from the game's
# NpcPuppetMeta / CellTscnWriter). The host can also use the generic editor_id/form_id keys.
const META_FORM_ID_KEYS: Array[String] = ["form_id", "fo4_form_key", "fo4_resolved_npc_key", "fo4_marker", "fo4_base_form_key"]
const META_EDITOR_ID_KEYS: Array[String] = ["editor_id", "display_name", "fo4_base_name"]
# Groups scanned when the host's "npcs" group is empty. The player is excluded.
const FALLBACK_NPC_GROUPS: Array[String] = ["actors", "creatures"]


static func _meta_first(node: Node, keys: Array[String], fallback: String) -> String:
	for key in keys:
		if node.has_meta(key):
			var v: Variant = node.get_meta(key)
			if v != null:
				var s: String = str(v).strip_edges()
				if s != "":
					return s
	return fallback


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
	# Garden Engine decouples logic actor nodes (in the "actors" group) from rendered
	# puppets, so a Garden actor can legitimately have no MeshInstance3D under it. Only
	# flag NO_RENDERABLE_MESHES for generic hosts, but always report mesh_count.
	var garden_actor: bool = npc.has_meta("fo4_base_form_key") or npc.has_meta("fo4_marker") \
		or npc.has_meta("fo4_resolved_npc_key") or npc.has_meta("fo4_base_name")
	if mesh_count == 0 and not garden_actor:
		errors.append("NO_RENDERABLE_MESHES")

	# 4. Engine / Fallout 4 actor metadata.
	var papyrus_errors: Variant = npc.get_meta("papyrus_errors", [])
	if papyrus_errors is Array:
		for err in papyrus_errors:
			errors.append("PAPYRUS: %s" % str(err))

	var safe_pos := [0.0, 0.0, 0.0]
	if pos.is_finite():
		safe_pos = [snappedf(pos.x, 0.01), snappedf(pos.y, 0.01), snappedf(pos.z, 0.01)]

	var alive: Variant = npc.get_meta("fo4_alive", true) if npc.has_meta("fo4_alive") else true
	return {
		"editor_id": _meta_first(npc, META_EDITOR_ID_KEYS, str(npc.name)),
		"form_id": _meta_first(npc, META_FORM_ID_KEYS, "0x00000000"),
		"distance_m": snappedf(distance, 0.01),
		"position": safe_pos,
		"ai_package": str(npc.get_meta("current_ai_package", "UNKNOWN")),
		"mesh_count": mesh_count,
		"alive": bool(alive),
		"nav_state": nav_state,
		"errors": errors,
	}


## Candidate actor set: the host's "npcs" group when populated, otherwise Garden Engine's
## "actors"/"creatures" groups (excluding the player and cleared corpses).
static func candidate_nodes(tree: SceneTree) -> Array:
	var nodes: Array = []
	if tree == null:
		return nodes
	var player: Node = tree.get_first_node_in_group("player")
	var source: Array = tree.get_nodes_in_group("npcs")
	if source.is_empty():
		for group_name in FALLBACK_NPC_GROUPS:
			for node in tree.get_nodes_in_group(group_name):
				if not nodes.has(node) and node != player:
					nodes.append(node)
		return nodes
	for node in source:
		if node != player:
			nodes.append(node)
	return nodes


## Scan actors within radius of player_pos and return one info dictionary per actor.
## Horizontal (XZ) distance is used so an actor that fell far below the world is still
## inside the radius and can raise FELL_THROUGH_WORLD.
static func scan(tree: SceneTree, player_pos: Vector3, radius: float) -> Array:
	var results: Array = []
	if tree == null:
		return results
	for node in candidate_nodes(tree):
		if not (node is Node3D):
			continue
		var npc := node as Node3D
		if npc.has_meta("fo4_corpse_cleared") and bool(npc.get_meta("fo4_corpse_cleared")):
			continue
		var pos: Vector3 = npc.global_position
		var dx: float = pos.x - player_pos.x
		var dz: float = pos.z - player_pos.z
		var dist: float = sqrt(dx * dx + dz * dz)
		if dist > radius:
			continue
		results.append(inspect(npc, dist))
	return results
