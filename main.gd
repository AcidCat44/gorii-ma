extends Node3D
# Claude Tag, stripped down: the player, their movement, and the map.
# Push off the ground with your hands to move.

const Cats := preload("res://cats.gd")
const GRAVITY := 9.8
const ARM_LENGTH := 1.4
const HAND_RADIUS := 0.08
const MAX_SPEED := 7.5
const LAUNCH := 1.15
const MAP_PATH := "res://map.glb"
# where you spawn, in map.glb coordinates (the stump). Placeholder until the stump is located.
const SPAWN := Vector3(0, 0.75, 0)
const FALL_LIMIT := -50.0
const MY_COLOUR := Color(0.85, 0.47, 0.34)
const TURNS := ["SNAP", "SMOOTH", "OFF"]
const HAND_TRACKERS: Array[StringName] = [&"/user/hand_tracker/left", &"/user/hand_tracker/right"]

var player: CharacterBody3D
var body_shape: CollisionShape3D
var origin: XROrigin3D
var camera: XRCamera3D
var controllers: Array[XRController3D] = []
var hands: Array[Node3D] = []
var skin: StandardMaterial3D
var model: Node3D
var planted: Array = [null, null]
var normals: Array = [Vector3.UP, Vector3.UP]
var recent: Array[Vector3] = []
var last_rel: Array = [null, null]
var settle := [0, 0]
var hand_mode := [false, false]
var grips := [0.0, 0.0]
var turn_mode := 0
var stick_used := false
var use_hands := true


func _ready() -> void:
	var xr := XRServer.find_interface("OpenXR")
	if xr and xr.is_initialized():
		get_viewport().use_xr = true
		DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
		Engine.physics_ticks_per_second = 72
	skin = Cats.fur_material(MY_COLOUR)
	_build_light()
	_build_map()
	_build_player()


func _build_light() -> void:
	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50, 30, 0)
	add_child(sun)
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.6, 0.8, 1.0)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color(0.8, 0.8, 0.8)
	var world := WorldEnvironment.new()
	world.environment = env
	add_child(world)


func _build_map() -> void:
	var doc := GLTFDocument.new()
	var state := GLTFState.new()
	var err := doc.append_from_file(MAP_PATH, state)
	if err != OK:
		push_error("Could not load %s (error %d)" % [MAP_PATH, err])
		return
	var scene := doc.generate_scene(state) as Node3D
	if scene == null:
		push_error("%s has no scene" % MAP_PATH)
		return
	add_child(scene)
	# every piece of the map is solid, so hands can plant on any of it
	for node in scene.find_children("*", "MeshInstance3D", true, false):
		(node as MeshInstance3D).create_trimesh_body()


func _build_player() -> void:
	player = CharacterBody3D.new()
	player.position = SPAWN
	player.collision_layer = 2
	player.collision_mask = 1
	player.floor_snap_length = 0.0
	add_child(player)
	body_shape = CollisionShape3D.new()
	var sphere := SphereShape3D.new()
	sphere.radius = 0.25
	body_shape.shape = sphere
	player.add_child(body_shape)
	origin = XROrigin3D.new()
	player.add_child(origin)
	camera = XRCamera3D.new()
	origin.add_child(camera)
	model = Cats.body(skin)
	add_child(model)
	for tracker in ["left_hand", "right_hand"]:
		var c := XRController3D.new()
		c.tracker = tracker
		c.pose = "grip"
		origin.add_child(c)
		controllers.append(c)
		var hand := Cats.paw(skin, tracker == "left_hand")
		add_child(hand)
		hand.visible = false
		hands.append(hand)


func _physics_process(delta: float) -> void:
	var head := camera.global_position
	body_shape.global_position = head + Vector3.DOWN * 0.45
	# the model faces the way the player is facing, with its head at the camera
	var yaw := Basis(Vector3.UP, camera.global_rotation.y)
	model.global_transform = Transform3D(yaw, head - yaw * Cats.HEAD_AT)
	_turning(delta)
	_move_player(delta)
	if player.position.y < FALL_LIMIT:
		_teleport(SPAWN)


func _teleport(to: Vector3) -> void:
	var offset := camera.global_position - player.global_position
	player.global_position = to - Vector3(offset.x, 0, offset.z)
	player.velocity = Vector3.ZERO
	planted = [null, null]
	recent.clear()


func _turn(angle: float) -> void:
	var turn := Basis(Vector3.UP, angle)
	var pivot := camera.global_position
	var now := player.global_transform
	player.global_transform = Transform3D(turn * now.basis, pivot + turn * (now.origin - pivot))
	player.velocity = turn * player.velocity
	planted = [null, null]
	recent.clear()


func _turning(delta: float) -> void:
	var x := controllers[1].get_vector2("primary").x
	if TURNS[turn_mode] == "SNAP":
		if absf(x) > 0.7 and not stick_used:
			_turn(-signf(x) * PI / 4.0)
			stick_used = true
		elif absf(x) < 0.3:
			stick_used = false
	elif TURNS[turn_mode] == "SMOOTH" and absf(x) > 0.2:
		_turn(-x * 2.2 * delta)


# Where a paw should be. Empty means "no paw": never guess, a wrong guess flings you.
func _hand_input(i: int) -> Dictionary:
	var controller := controllers[i]
	var tracker := XRServer.get_tracker(HAND_TRACKERS[i]) as XRHandTracker
	var bare := false
	if tracker != null and tracker.has_tracking_data:
		var source := tracker.hand_tracking_source
		if source == XRHandTracker.HAND_TRACKING_SOURCE_CONTROLLER:
			hand_mode[i] = false
		else:
			bare = source == XRHandTracker.HAND_TRACKING_SOURCE_UNOBSTRUCTED or not controller.get_has_tracking_data()
	if bare:
		hand_mode[i] = true
		return _bare_hand(i, tracker) if use_hands else {}
	if hand_mode[i]:
		# the hand left the headset's view; wait for it, or for a controller button
		if controller.get_float("trigger") < 0.5 and controller.get_float("grip") < 0.5:
			return {}
		hand_mode[i] = false
	if not controller.get_has_tracking_data():
		return {}
	return {"pos": controller.global_position, "basis": controller.global_basis,
		"trigger": controller.get_float("trigger"), "grip": controller.get_float("grip")}


func _bare_hand(i: int, tracker: XRHandTracker) -> Dictionary:
	var needed := XRHandTracker.HAND_JOINT_FLAG_POSITION_VALID | XRHandTracker.HAND_JOINT_FLAG_POSITION_TRACKED
	for id in [XRHandTracker.HAND_JOINT_PALM, XRHandTracker.HAND_JOINT_WRIST]:
		if (int(tracker.get_hand_joint_flags(id)) & needed) != needed:
			return {}
	var joint := func(id: int) -> Vector3:
		return origin.global_transform * tracker.get_hand_joint_transform(id).origin
	var palm: Vector3 = joint.call(XRHandTracker.HAND_JOINT_PALM)
	var forward: Vector3 = joint.call(XRHandTracker.HAND_JOINT_MIDDLE_FINGER_PHALANX_PROXIMAL) - joint.call(XRHandTracker.HAND_JOINT_WRIST)
	var across: Vector3 = joint.call(XRHandTracker.HAND_JOINT_INDEX_FINGER_PHALANX_PROXIMAL) - joint.call(XRHandTracker.HAND_JOINT_PINKY_FINGER_PHALANX_PROXIMAL)
	var up := across.cross(forward) if i == 0 else forward.cross(across)
	var facing := Basis.IDENTITY
	if forward.length() > 0.01 and up.length() > 0.001:
		facing = Basis.looking_at(forward.normalized(), up.normalized())
	var tip: Vector3 = joint.call(XRHandTracker.HAND_JOINT_INDEX_FINGER_TIP)
	var middle: Vector3 = joint.call(XRHandTracker.HAND_JOINT_MIDDLE_FINGER_TIP)
	return {"pos": palm, "basis": facing,
		"trigger": clampf(inverse_lerp(0.095, 0.045, tip.distance_to(palm)), 0.0, 1.0),
		"grip": clampf(inverse_lerp(0.095, 0.045, middle.distance_to(palm)), 0.0, 1.0)}


# trigger curls the pointing toe, grip curls the other two
func _curl(hand: Node3D, trigger: float, grip: float) -> void:
	var toes: Array = hand.get_meta("toes")
	var index: int = hand.get_meta("index")
	for k in 3:
		toes[k].rotation.x = -1.4 * (trigger if k == index else grip)


func _move_player(delta: float) -> void:
	var head := camera.global_position
	var space := get_world_3d().direct_space_state
	var push := Vector3.ZERO
	var touching := 0
	for i in 2:
		var input := _hand_input(i)
		if input.is_empty():
			last_rel[i] = null
			settle[i] = 8
			planted[i] = null
			hands[i].visible = false
			continue
		var offset: Vector3 = input.pos - head
		if offset.length() >= 1.3:
			planted[i] = null
			hands[i].visible = false
			continue
		# a hand can't really jump this far in one frame: wait for tracking to settle
		var here := origin.global_basis.inverse() * offset
		if last_rel[i] != null and here.distance_to(last_rel[i]) > 0.35:
			settle[i] = 8
		last_rel[i] = here
		if settle[i] > 0:
			settle[i] -= 1
			planted[i] = null
			hands[i].visible = false
			continue
		hands[i].visible = true
		hands[i].global_basis = input.basis
		_curl(hands[i], input.trigger, input.grip)
		grips[i] = input.grip
		var target := head + offset * ARM_LENGTH
		# pulling away from the surface lets go straight away
		if planted[i] != null:
			var away: float = (target - planted[i]).dot(normals[i])
			if away > 0.012 or planted[i].distance_to(target) > 0.6:
				planted[i] = null
		var reach := target + offset.normalized() * HAND_RADIUS
		var hit := space.intersect_ray(PhysicsRayQueryParameters3D.create(head, reach, 1))
		if planted[i] == null:
			if hit.is_empty():
				hands[i].global_position = target
				continue
			planted[i] = hit.position + hit.normal * HAND_RADIUS
			normals[i] = hit.normal
		push += planted[i] - target
		touching += 1
		hands[i].global_position = planted[i]

	if touching > 0:
		var wanted := (push / touching / delta).limit_length(MAX_SPEED)
		player.velocity = wanted
		player.move_and_slide()
		recent.append(wanted)
		if recent.size() > 6:
			recent.pop_front()
	else:
		if not recent.is_empty():
			# launch with the speed of your push, averaged over the last few frames
			var total := Vector3.ZERO
			for v in recent:
				total += v
			var launch := total / recent.size()
			if launch.length() > 1.0:
				player.velocity = (launch * LAUNCH).limit_length(MAX_SPEED)
			recent.clear()
		player.velocity.y -= GRAVITY * delta
		if player.is_on_floor():
			player.velocity.x = move_toward(player.velocity.x, 0, 6 * delta)
			player.velocity.z = move_toward(player.velocity.z, 0, 6 * delta)
		player.move_and_slide()
