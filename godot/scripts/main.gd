extends Node2D

enum SceneReplacement { IDLE, PENDING }
enum PauseState { RUNNING, PAUSED }
enum PlayerAdmission { ABSENT, HIDDEN, PAUSED, ACTIVE }
enum ClockOrigin { AWAITING_ORIGIN, STARTED }
enum SchedulerClock { AUTOMATIC, MANUAL }
enum FixedDebt { PAUSED, WAITING, DUE }
enum TriggerOccupancy { OUTSIDE, INSIDE }
enum TriggerAdmission { DISARMED, ARMED }
enum TriggerSample { EMPTY, COMPLETED }
enum AnimatorLifecycle { REGISTERED, COMPLETION_QUEUED, RETIRED }
enum FirstAnimation { READY, EXPLOSION_PENDING, STARTED }
enum BackgroundState { IDLE, CHANGING, CONVERGED }

const UNIT := Vector2(1, -1)
# Unity's source intervals are binary32; keep their accumulated clock in double.
# Exact binary32(0.02); a binary rational avoids decimal-parser drift.
const PHYSICS_DELTA := 5368709.0 / 268435456.0
var physics_render_delta := 0.0
var physics_step := 0
var _physics_clock: Object
var _physics_accumulator := 0.0
var _physics_origin := ClockOrigin.AWAITING_ORIGIN
var _clock_float32 := PackedFloat32Array([0.0])
var manifest: Dictionary
var data := GameData.new()
var world: WorldData
var bridge: SceneBridge
var audio := GameAudio.new()
var ui: GameUI
var player: PortPlayer
var boss: PortBoss
var body: RigidBody2D
var _player_trigger_query: PhysicsShapeQueryParameters2D
var _player_trigger_transform := Transform2D.IDENTITY
var _sensor_triggers: Dictionary = {}
var _shop_queries: Dictionary = {}
var _trigger_sample := TriggerSample.EMPTY
var _last_trigger_step := 0
var terrain: TerrainView
var camera: Camera2D
var _camera_orthographic_size := 5.0
var world_root: Node2D
var ui_root: Control
var player_position := Vector2.ZERO
var player_alive := false:
	set(value):
		player_alive = value
		_sync_touch_controls()
var pause_state := PauseState.RUNNING
var paused: bool:
	get:
		return pause_state == PauseState.PAUSED
	set(value):
		set_paused(value)
var scene_name := ""
var player_go := ""
var animators: Array = []
var scene_triggers: Array = []
var background_goal: Dictionary = {}
var _background_float32 := PackedFloat32Array([0.0])
var seed_value := 1
var _seed_is_explicit := false
var unity_random := UnityRandom.new()
var replay: Dictionary = {}
var frame_number := 0
var capture_directory := ""
var _scene_replacement := SceneReplacement.IDLE
var _pending_scene_name := ""
var pending_scene: String:
	get:
		return _pending_scene_name if _scene_replacement == SceneReplacement.PENDING else ""
	set(value):
		_request_scene(value)
var _ui_clock_origin := ClockOrigin.AWAITING_ORIGIN
var _last_ui_usec := 0
var replay_runner: ReplayRunner
var agent_axes: Variant = null
var touch_controls: TouchControls
var coop: CoopSession
var fuel_pricing: FuelPricing
var gameplay_capture: GameplayCapture
var is_coop: bool:
	get:
		return coop != null and coop.active

func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
	# The worker's engine-owned 50 Hz barrier is a separate, existing protocol.
	if agent_axes == null:
		if not Engine.has_singleton("Box2DClock"):
			push_error("The native Box2D clock is unavailable; rebuild the physics extension")
			get_tree().quit(1)
			return
		_physics_clock = Engine.get_singleton("Box2DClock")
		if not _physics_clock.set_manual_clock(true):
			push_error("The native Box2D clock requires main-thread physics")
			get_tree().quit(1)
			return
		physics_step = _physics_clock.get_completed_steps()
	var catalog := load("res://data/game_assets.res") as GameAssetCatalog
	if catalog == null or catalog.schema_version != 1:
		push_error("Native game assets unavailable; run verification/bake_game_assets.gd")
		get_tree().quit(1)
		return
	manifest = catalog.data
	for argument in OS.get_cmdline_user_args():
		if argument.begins_with("--seed="):
			seed_value = int(argument.trim_prefix("--seed="))
			_seed_is_explicit = true
		elif argument.begins_with("--replay="):
			replay = JSON.parse_string(FileAccess.get_file_as_string(argument.trim_prefix("--replay=")))
		elif argument.begins_with("--capture="):
			capture_directory = argument.trim_prefix("--capture=")
	if not replay.is_empty():
		seed_value = int(replay.get("seed", seed_value))
		_seed_is_explicit = true
		if capture_directory.is_empty():
			push_error("--capture directory required with --replay")
			get_tree().quit(1)
			return
		replay_runner = ReplayRunner.new()
		replay_runner.configure(self, replay, capture_directory)
	unity_random.reseed(seed_value if _seed_is_explicit else Time.get_ticks_usec())
	data.setVolumeLevels()
	world = WorldData.new(data)
	add_child(audio)
	audio.configure(manifest.get("audio", {}), data, unity_random)
	add_child(GameInput.new())
	var touch_layer := CanvasLayer.new()
	touch_layer.name = "TouchControlsLayer"
	touch_layer.layer = 100
	add_child(touch_layer)
	touch_controls = preload("res://scenes/touch_controls.tscn").instantiate()
	touch_layer.add_child(touch_controls)
	touch_controls.configure(self)
	if agent_axes == null:
		coop = CoopSession.new()
		add_child(coop)
		coop.configure(self)
		fuel_pricing = FuelPricing.new()
		add_child(fuel_pricing)
		fuel_pricing.configure(self)
		gameplay_capture = GameplayCapture.new()
		add_child(gameplay_capture)
		gameplay_capture.configure(self)
	change_scene("MainMenu")
	print("MOTHERLOAD_READY scene=MainMenu godot=" + Engine.get_version_info().string)

func _notification(what: int) -> void:
	if what != NOTIFICATION_WM_GO_BACK_REQUEST:
		return
	if coop != null and coop.lobby.modal:
		coop.lobby._back()
	elif ui != null:
		var event := InputEventAction.new()
		event.action = &"pause"
		event.pressed = true
		ui._input(event)

func _exit_tree() -> void:
	if is_instance_valid(gameplay_capture):
		gameplay_capture.finish("shutdown")
	if _physics_clock != null:
		_physics_clock.set_manual_clock(false)

func change_scene(which: String) -> void:
	_request_scene(which)
	_sync_touch_controls()

func _request_scene(which: String) -> void:
	_pending_scene_name = which
	_scene_replacement = SceneReplacement.IDLE if which.is_empty() else SceneReplacement.PENDING

func _take_pending_scene() -> String:
	var which := _pending_scene_name
	_scene_replacement = SceneReplacement.IDLE
	_pending_scene_name = ""
	return which

func set_paused(value: bool) -> void:
	pause_state = PauseState.PAUSED if value else PauseState.RUNNING
	if is_inside_tree():
		get_tree().paused = pause_state == PauseState.PAUSED
	_sync_touch_controls()

func _player_admission() -> PlayerAdmission:
	if player == null:
		return PlayerAdmission.ABSENT
	if not player_alive:
		return PlayerAdmission.HIDDEN
	return PlayerAdmission.PAUSED if pause_state == PauseState.PAUSED else PlayerAdmission.ACTIVE

func _scheduler_clock() -> SchedulerClock:
	return SchedulerClock.MANUAL if _physics_clock != null else SchedulerClock.AUTOMATIC

func _fixed_debt() -> FixedDebt:
	if pause_state == PauseState.PAUSED:
		return FixedDebt.PAUSED
	return FixedDebt.DUE if _physics_accumulator >= PHYSICS_DELTA else FixedDebt.WAITING

func _advance_ui_clock(now_usec: int, fallback_delta: float) -> float:
	var delta := fallback_delta
	if _ui_clock_origin == ClockOrigin.STARTED:
		delta = float(now_usec - _last_ui_usec) / 1000000.0
	_last_ui_usec = now_usec
	_ui_clock_origin = ClockOrigin.STARTED if now_usec > 0 else ClockOrigin.AWAITING_ORIGIN
	return delta

func _has_present_player() -> bool:
	var admission := _player_admission()
	return admission == PlayerAdmission.ACTIVE or admission == PlayerAdmission.PAUSED

func _body_admission() -> PlayerAdmission:
	if body == null:
		return PlayerAdmission.ABSENT
	if not player_alive:
		return PlayerAdmission.HIDDEN
	return PlayerAdmission.PAUSED if pause_state == PauseState.PAUSED else PlayerAdmission.ACTIVE

func _sync_touch_controls() -> void:
	if is_instance_valid(touch_controls):
		touch_controls.sync_state()

func _load_scene(which: String) -> void:
	if gameplay_capture != null:
		gameplay_capture.finish("scene_change")
	paused = false
	player_alive = false
	animators.clear()
	scene_triggers.clear()
	_sensor_triggers.clear()
	_shop_queries.clear()
	_trigger_sample = TriggerSample.EMPTY
	background_goal.clear()
	for instance in [ui, player, boss, bridge, world_root, ui_root, camera, body]:
		if is_instance_valid(instance):
			instance.free()
	ui = null
	player = null
	boss = null
	body = null
	_player_trigger_query = null
	terrain = null
	player_go = ""
	scene_name = which
	world_root = Node2D.new()
	world_root.name = "World"
	world_root.process_mode = Node.PROCESS_MODE_PAUSABLE
	add_child(world_root)
	var layer := CanvasLayer.new()
	ui_root = Control.new()
	ui_root.name = "UI"
	ui_root.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	ui_root.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(layer)
	layer.add_child(ui_root)
	bridge = SceneBridge.new(manifest)
	add_child(bridge)
	bridge.build(which, world_root, ui_root)
	camera = Camera2D.new()
	add_child(camera)
	_camera_orthographic_size = 5.0
	camera.position = Vector2(8.886563, 0) * UNIT
	for id in bridge.scene.game_objects:
		for component in bridge.components(id):
			if component.get("type", "") == "Camera":
				var p: Dictionary = component.properties
				var color: Dictionary = p.get("m_BackGroundColor", {})
				RenderingServer.set_default_clear_color(Color(float(color.get("r", 0)), float(color.get("g", 0)), float(color.get("b", 0))))
				var camera_visual: Node2D = bridge.nodes[id]
				camera.global_position = camera_visual.global_position
				_camera_orthographic_size = float(p.get("orthographic size", 5))
	if not get_viewport().size_changed.is_connected(_resize_camera):
		get_viewport().size_changed.connect(_resize_camera)
	_resize_camera()
	_setup_background()
	var player_controller_path := ""
	if which == "Game":
		# Overlap the player graph and its sprite dependencies with map construction.
		player_controller_path = _player_controller_path()
		if player_controller_path.is_empty() or ResourceLoader.load_threaded_request(player_controller_path) != OK:
			push_error("Cannot load player animation controller: " + player_controller_path)
			get_tree().quit(1)
			return
		if data.world_admission == GameData.WorldAdmission.GENERATE_ON_ENTRY:
			world.generate(seed_value if _seed_is_explicit else null)
		data.initPlayer()
	ui = GameUI.new()
	add_child(ui)
	ui.configure(self, bridge, data, audio)
	if which == "Game":
		terrain = TerrainView.new()
		world_root.add_child(terrain)
		terrain.configure(world, data, bridge)
		var controller := ResourceLoader.load_threaded_get(player_controller_path) as NativeAnimationSet
		if controller == null:
			push_error("Failed to load player animation controller: " + player_controller_path)
			get_tree().quit(1)
			return
		_setup_player(controller)
		_setup_static_collisions()
		if not data.pvp_mode:
			boss = PortBoss.new()
			add_child(boss)
			boss.configure(self)
		_install_fuel_station()
		audio.PlayMusic("MainLevelMusic")
	for id in bridge.scene.game_objects:
		var visual := bridge.nodes.get(id) as CanvasItem
		if visual == null or id == player_go:
			continue
		if data.pvp_mode and (not bridge.properties(id, "MotherShipManager").is_empty() or not bridge.properties(id, "P1BossMethods").is_empty() or not bridge.properties(id, "P2BossMethods").is_empty() or not bridge.properties(id, "P1LaserAttackBehavior").is_empty()):
			visual.hide()
			continue
		if boss != null and (boss.owned_root_ids.has(str(id)) or not bridge.properties(id, "P1LaserAttackBehavior").is_empty()):
			continue
		for component in bridge.components(id):
			if component.get("type", "") == "Animator":
				var controller: String = component.properties.get("m_Controller", {}).get("guid", "")
				if not controller.is_empty():
					var animator := make_animator(visual, controller)
					_register_animator(visual, animator)
					animator.animation_event.connect(_scene_event.bind(id))
	ui.updateAllUI()
	if coop != null:
		coop.scene_loaded()
	if gameplay_capture != null and which == "Game":
		gameplay_capture.begin_episode()
	# Retire the previous scene's viewport camera before selecting its replacement.
	camera.make_current.call_deferred()

func _install_fuel_station() -> void:
	var building := Sprite2D.new()
	building.name = "SinclairStation"
	building.texture = load("res://assets/sinclair_station.png")
	building.centered = false
	building.position = Vector2(3, 1)
	building.scale = Vector2.ONE / 50.0
	building.texture_filter = CanvasItem.TEXTURE_FILTER_NEAREST
	building.z_index = 5
	world_root.add_child(building)
	if fuel_pricing != null:
		fuel_pricing.install_sign(world_root, Vector2(3.66, 1.16))
		fuel_pricing.install_shop_panel(ui_root)

func _player_controller_path() -> String:
	for id in bridge.scene.game_objects:
		var movement := bridge.properties(id, "PlayerMovement")
		if movement.is_empty():
			continue
		player_go = id
		var animator_id := bridge.reference_id(movement.get("animator", {}))
		var properties: Dictionary = bridge.object(animator_id).get("properties", {})
		var controller: Dictionary = properties.get("m_Controller", {})
		if controller.is_empty():
			controller = bridge.properties(id, "Animator").get("m_Controller", {})
		return NativeAnimator.CONTROLLER_PATH % controller.guid
	return ""

func _setup_player(controller: NativeAnimationSet) -> void:
	var visual: Node2D = bridge.nodes[player_go]
	var rigid := bridge.properties(player_go, "Rigidbody2D")
	body = RigidBody2D.new()
	body.name = "PlayerPhysics"
	body.collision_layer = 2
	body.collision_mask = 3 if data.pvp_mode else 1
	body.lock_rotation = true
	body.contact_monitor = true
	body.max_contacts_reported = 16
	body.continuous_cd = RigidBody2D.CCD_MODE_DISABLED if int(rigid.get("m_CollisionDetection", 0)) == 0 else RigidBody2D.CCD_MODE_CAST_SHAPE
	body.gravity_scale = float(rigid.get("m_GravityScale", 1.0))
	body.linear_damp_mode = RigidBody2D.DAMP_MODE_REPLACE
	body.linear_damp = 0.0
	body.angular_damp = 0.0
	add_child(body)
	body.global_position = visual.global_position
	body.mass = float(rigid.get("m_Mass", 1))
	var material := PhysicsMaterial.new()
	var original_material: Dictionary = rigid.get("published_physics_material", {})
	material.friction = float(original_material.get("friction", 0))
	material.bounce = float(original_material.get("bounciness", 0))
	body.physics_material_override = material
	for component in bridge.components(player_go):
		if component.get("type", "").ends_with("Collider2D") and not bool(component.properties.get("m_IsTrigger", false)):
			_add_shape(body, component, visual.global_scale)
	body.set_meta("unity_tag", "Player")
	body.add_to_group("Player")
	# Query the authored child sensor at the completed rigid-body pose.
	# A child Area2D is a separate native body and follows the Node cache,
	# not the current physics step of its RigidBody2D parent.
	for id in bridge.scene.game_objects:
		if bridge.scene.game_objects[id].get("tag", "") != "PlayerTrigger":
			continue
		var sensor_visual := bridge.nodes[id] as Node2D
		for component in bridge.components(id):
			var p: Dictionary = component.properties
			if component.get("type", "") != "BoxCollider2D" or not bool(p.get("m_IsTrigger", false)) or not bool(p.get("m_Enabled", true)):
				continue
			var shape := RectangleShape2D.new()
			shape.size = _vec(p.get("m_Size", {}), Vector2.ONE) * sensor_visual.global_scale.abs()
			var sensor_pose := Transform2D(sensor_visual.global_rotation, sensor_visual.global_position)
			sensor_pose.origin = sensor_pose * (_vec(p.get("m_Offset", {})) * UNIT * sensor_visual.global_scale)
			_player_trigger_transform = body.global_transform.affine_inverse() * sensor_pose
			_player_trigger_query = PhysicsShapeQueryParameters2D.new()
			_player_trigger_query.shape = shape
			_player_trigger_query.collision_mask = 1
			_player_trigger_query.collide_with_bodies = false
			_player_trigger_query.collide_with_areas = true
	player_position = body.global_position / UNIT
	player_alive = visual.visible
	body.freeze = not player_alive
	player = PortPlayer.new()
	add_child(player)
	player.configure(self, body, visual, bridge.properties(player_go, "PlayerMovement"), controller)
	ui.mouse_control_changed.connect(func(enabled: bool): player.can_use_mouse_control = enabled)
	terrain.follow(player_position)

func _add_shape(owner_body: CollisionObject2D, component: Dictionary, scaling: Vector2 = Vector2.ONE) -> void:
	var p: Dictionary = component.properties
	if not bool(p.get("m_Enabled", true)):
		return
	var shape: Shape2D
	match str(component.get("type", "")):
		"CircleCollider2D":
			var circle := CircleShape2D.new()
			circle.radius = float(p.get("m_Radius", 0.5)) * maxf(absf(scaling.x), absf(scaling.y))
			shape = circle
		"BoxCollider2D":
			var rectangle := RectangleShape2D.new()
			rectangle.size = _vec(p.get("m_Size", {}), Vector2.ONE) * scaling.abs()
			shape = rectangle
		"CapsuleCollider2D":
			var capsule := CapsuleShape2D.new()
			var size := _vec(p.get("m_Size", {}), Vector2.ONE) * scaling.abs()
			capsule.radius = minf(size.x, size.y) / 2.0
			capsule.height = maxf(size.x, size.y)
			shape = capsule
		"EdgeCollider2D":
			var vertices: Array = p.get("m_Points", [])
			for index in range(vertices.size() - 1):
				var start := _vec(vertices[index]) * UNIT * scaling
				var end := _vec(vertices[index + 1]) * UNIT * scaling
				var segment := SegmentShape2D.new()
				segment.a = start
				segment.b = end
				var edge := CollisionShape2D.new()
				edge.shape = segment
				edge.position = _vec(p.get("m_Offset", {})) * UNIT * scaling
				owner_body.add_child(edge)
			return
		"PolygonCollider2D":
			var paths: Array = p.get("m_Points", {}).get("m_Paths", [])
			for path in paths:
				var polygon := ConvexPolygonShape2D.new()
				var points := PackedVector2Array()
				for point in path:
					points.append(_vec(point) * UNIT * scaling)
				polygon.points = points
				var polygon_node := CollisionShape2D.new()
				polygon_node.shape = polygon
				owner_body.add_child(polygon_node)
			return
		_:
			push_error("Unsupported original collider: " + str(component.get("type", "")))
			return
	var collision := CollisionShape2D.new()
	collision.shape = shape
	collision.set_meta("source_collider_id", str(component.file_id))
	collision.position = _vec(p.get("m_Offset", {})) * UNIT * scaling
	owner_body.add_child(collision)

func _setup_static_collisions() -> void:
	for id in bridge.scene.game_objects:
		if id == player_go:
			continue
		var visual := bridge.nodes[id] as Node2D
		if visual == null:
			continue
		var area: Area2D
		for component in bridge.components(id):
			var script: String = component.get("script", "")
			if data.pvp_mode and script == "StartBossfightTrigger":
				continue
			if script in ["ShopDoorCollision", "ExitShopDoorCollision", "TransmissionTrigger", "StartBossfightTrigger", "BackgroundChangeColorTrigger"]:
				if area == null:
					area = Area2D.new()
					area.collision_layer = 1
					area.collision_mask = 2
					area.monitorable = false
					world_root.add_child(area)
					area.global_transform = Transform2D(visual.global_rotation, visual.global_position)
					for shape_component in bridge.components(id):
						if shape_component.get("type", "").ends_with("Collider2D") and bool(shape_component.properties.get("m_IsTrigger", false)):
							_add_shape(area, shape_component, visual.global_scale)
				var sensor := script in ["TransmissionTrigger", "StartBossfightTrigger", "BackgroundChangeColorTrigger"]
				var trigger := {"id": id, "script": script, "properties": component.properties, "area": area,
					"occupancy": TriggerOccupancy.OUTSIDE, "contact": false}
				scene_triggers.append(trigger)
				area.monitoring = false
				if sensor:
					_sensor_triggers[area] = trigger
				else:
					var collider_id := bridge.reference_id(component.properties.player_collision)
					if not _shop_queries.has(collider_id):
						for child in body.get_children():
							if child is CollisionShape2D and str(child.get_meta("source_collider_id", "")) == collider_id:
								var query := PhysicsShapeQueryParameters2D.new()
								query.shape = child.shape
								query.collision_mask = 1
								query.collide_with_bodies = false
								query.collide_with_areas = true
								_shop_queries[collider_id] = {"shape": child, "query": query, "triggers": {}}
								break
					if not _shop_queries.has(collider_id):
						push_error("Shop is missing its authored player collider: " + collider_id)
						continue
					_shop_queries[collider_id].triggers[area] = trigger
		if not bridge.properties(id, "Rigidbody2D").is_empty() or not bridge.properties(id, "StartBossfightTrigger").is_empty():
			continue
		if not bridge.properties(id, "P1BossMethods").is_empty() or not bridge.properties(id, "P2BossMethods").is_empty():
			continue
		if str(bridge.scene.game_objects[id].get("name", "")).to_lower().contains("ceiling"):
			continue
		var collidable := false
		for component in bridge.components(id):
			if component.get("type", "").ends_with("Collider2D") and not bool(component.properties.get("m_IsTrigger", false)):
				collidable = true
		if not collidable or not visual.is_visible_in_tree():
			continue
		var solid := StaticBody2D.new()
		solid.collision_layer = 1
		solid.collision_mask = 2
		world_root.add_child(solid)
		solid.global_transform = Transform2D(visual.global_rotation, visual.global_position)
		var tag: String = bridge.scene.game_objects[id].get("tag", "Untagged")
		solid.set_meta("unity_tag", tag)
		if tag == "Ground":
			solid.add_to_group("Ground")
		for component in bridge.components(id):
			if component.get("type", "").ends_with("Collider2D") and not bool(component.properties.get("m_IsTrigger", false)):
				_add_shape(solid, component, visual.global_scale)
		if data.coop_mode and not data.pvp_mode:
			_extend_surface_boundary(solid, str(bridge.scene.game_objects[id].get("name", "")))

func _extend_surface_boundary(solid: StaticBody2D, boundary_name: String) -> void:
	if boundary_name != "BoundaryLeft" and boundary_name != "BoundaryTop":
		return
	for child in solid.get_children():
		if not child is CollisionShape2D or not child.shape is RectangleShape2D:
			continue
		var rectangle := child.shape as RectangleShape2D
		if boundary_name == "BoundaryTop":
			rectangle.size.x -= world.surface_left()
			child.position.x += world.surface_left() * 0.5
			continue
		child.position.x += world.surface_left()

func _process(delta: float) -> void:
	var ui_delta := _advance_ui_clock(Time.get_ticks_usec(), delta)
	if replay_runner != null and not replay_runner.live_input:
		ui_delta = replay_runner.render_delta
		delta = ui_delta * Engine.time_scale
	if agent_axes != null:
		ui_delta = 1.0 / float(Engine.physics_ticks_per_second)
		delta = ui_delta * Engine.time_scale
	# Pause simulation, not the clock used by always-processing modal controls.
	# ScrollContainer needs a nonzero UI delta to calculate touch inertia.
	if paused:
		delta = 0.0
	if _scheduler_clock() == SchedulerClock.MANUAL:
		# Scene changes requested during Update take effect before the next
		# fixed phase, including frames on which no fixed update is due.
		if _scene_replacement == SceneReplacement.PENDING:
			_load_scene(_take_pending_scene())
		_clock_float32[0] = delta
		delta = _clock_float32[0]
		_advance_physics_clock(delta)
	else:
		physics_step = Engine.get_physics_frames()
	if _player_admission() == PlayerAdmission.ACTIVE:
		var render_delta := physics_render_delta
		physics_render_delta = 0.0
		player.refresh_ground_after_step()
		_sample_player_triggers()
		physics_render_delta = render_delta
	if _has_present_player():
		player.begin_render_pose()
	var next_state := _scene_replacement
	var next := _take_pending_scene()
	if replay_runner != null and bridge != null:
		replay_runner.pre_tick()
	if next_state == SceneReplacement.PENDING:
		_load_scene(next)
	if _has_present_player():
		player.sync_physics_pose()
	if ui != null:
		ui.tick(ui_delta)
	if coop != null:
		coop.tick(ui_delta)
	if pause_state == PauseState.RUNNING:
		# Spawns append for the next frame; queued tree exits retire after this pass.
		var animator_count := animators.size()
		for index in animator_count:
			var record: Dictionary = animators[index]
			if is_instance_valid(record.root) and record.root.is_visible_in_tree():
				if _begin_animator_frame(record):
					record.animator.advance(delta)
		if _player_admission() == PlayerAdmission.ACTIVE:
			player.tick(delta)
		if boss != null:
			boss.tick(delta)
	# BackgroundScript.Update uses a per-render step, including timeScale == 0.
	_tick_background()
	if body != null and player_alive:
		player.sync_physics_pose()
		_update_camera(0.0 if paused else delta)
		terrain.follow(player_position)
	if gameplay_capture != null:
		gameplay_capture.sample(true)
	frame_number += 1
	if replay_runner != null:
		if replay_runner.frame < 0:
			replay_runner.pre_tick()
		replay_runner.post_tick()

func _advance_physics_clock(delta: float) -> void:
	# The first rendered snapshot is the clock origin, not one elapsed frame.
	if _physics_origin == ClockOrigin.AWAITING_ORIGIN:
		_physics_origin = ClockOrigin.STARTED
		physics_render_delta = 0.0
		return
	_physics_accumulator += delta
	physics_render_delta = 0.0
	while _fixed_debt() == FixedDebt.DUE:
		_fixed_update(PHYSICS_DELTA)
		if _fixed_debt() == FixedDebt.PAUSED:
			break
		if not _physics_clock.step_manual(PHYSICS_DELTA):
			push_error("The native Box2D clock could not complete a physics step")
			get_tree().quit(1)
			return
		_physics_accumulator -= PHYSICS_DELTA
		physics_step = _physics_clock.get_completed_steps()
		if player != null and player_alive:
			player.refresh_ground_after_step()
			_sample_player_triggers()
		if gameplay_capture != null:
			gameplay_capture.sample()
	physics_render_delta = _physics_accumulator

func _physics_process(delta: float) -> void:
	if _scheduler_clock() == SchedulerClock.MANUAL:
		return
	physics_render_delta = 0.0
	_fixed_update(delta)

func _fixed_update(delta: float) -> void:
	if _scene_replacement == SceneReplacement.PENDING:
		_load_scene(_take_pending_scene())
	if _body_admission() != PlayerAdmission.ACTIVE:
		return
	player.physics_tick(delta)
	if boss != null:
		boss.physics_tick(delta)

func enterShop(capture_category: int = -1) -> void:
	if player != null:
		player.enterShop(capture_category)

func exitShop() -> void:
	if player != null:
		player.exitShop()

func damage_player(amount: int) -> void:
	if player != null:
		player.loseHP(amount)

func begin_boss() -> void:
	if boss != null:
		boss.begin()

func refresh_tiles(cells: Array) -> void:
	if terrain != null:
		terrain.refresh(cells)

func make_animator(visual: CanvasItem, controller_guid: String) -> NativeAnimator:
	var animator := NativeAnimator.new()
	animator.bind_controller(load(NativeAnimator.CONTROLLER_PATH % controller_guid), visual, bridge)
	return animator

func _register_animator(root: CanvasItem, animator: NativeAnimator, explosion: bool = false) -> Dictionary:
	var record := {"root": root, "animator": animator, "state": AnimatorLifecycle.REGISTERED,
		"first_animation": FirstAnimation.EXPLOSION_PENDING if explosion else FirstAnimation.READY}
	animators.append(record)
	return record

func _begin_animator_frame(record: Dictionary) -> bool:
	if record.state == AnimatorLifecycle.RETIRED:
		return false
	match record.first_animation:
		FirstAnimation.EXPLOSION_PENDING:
			record.animator.parameter("ExplosionNumber", unity_random.range_int(1, 4))
			record.first_animation = FirstAnimation.STARTED
		FirstAnimation.READY:
			record.first_animation = FirstAnimation.STARTED
	# Queued completion remains advanceable until tree exit, as in Unity.
	# Its independent first-animation initialization must still draw its RNG.
	return true

func _retire_animator(record: Dictionary) -> void:
	if record.state != AnimatorLifecycle.RETIRED:
		record.state = AnimatorLifecycle.RETIRED
		animators.erase(record)

func _queue_prefab_completion(container: Node2D) -> void:
	for record in container.get_meta("native_animators"):
		if record.state != AnimatorLifecycle.RETIRED:
			record.state = AnimatorLifecycle.COMPLETION_QUEUED
	container.queue_free()

func spawn_prefab(prefab_name: String, position_unity: Vector2, parent: Node2D) -> Node2D:
	if not manifest.prefabs.has(prefab_name):
		push_error("Missing original prefab: " + prefab_name)
		return null
	var prefab_bridge := SceneBridge.new(manifest)
	add_child(prefab_bridge)
	prefab_bridge.scene_name = prefab_name
	prefab_bridge.scene = manifest.prefabs[prefab_name]
	prefab_bridge.world_root = world_root
	prefab_bridge.ui_root = ui_root
	var container := Node2D.new()
	parent.add_child(container)
	var owned_animators: Array = []
	prefab_bridge.instantiate_native(container, ui_root)
	container.global_transform = Transform2D(0.0, position_unity * UNIT)
	for root_id in prefab_bridge.scene.roots:
		var root: Node2D = prefab_bridge.nodes[str(root_id)]
		root.position = Vector2.ZERO
		root.visible = true
		var random_explosion := not prefab_bridge.properties(str(root_id), "ExplosionBehavior").is_empty() or not prefab_bridge.properties(str(root_id), "ExplosionWithoutParticlesBehavior").is_empty()
		for component in prefab_bridge.components(str(root_id)):
			if component.get("type", "") == "Animator":
				var animator := NativeAnimator.new()
				var guid: String = component.properties.get("m_Controller", {}).get("guid", "")
				animator.bind_controller(load(NativeAnimator.CONTROLLER_PATH % guid), root, prefab_bridge)
				var record := _register_animator(root, animator, random_explosion)
				owned_animators.append(record)
				animator.animation_event.connect(_prefab_event.bind(container))
	container.set_meta("native_animators", owned_animators)
	container.tree_exited.connect(func():
		for record in owned_animators:
			_retire_animator(record)
	)
	container.tree_exited.connect(prefab_bridge.queue_free)
	return container

func createPopup(text: String, kind: String) -> void:
	var popup := spawn_prefab("PlayerPopup", player_position, bridge.nodes[player_go])
	if popup == null:
		return
	popup.add_to_group("PlayerPopup")
	for record in popup.get_meta("native_animators"):
		record.animator.pulse(kind)
	for descendant in popup.find_children("*", "Label", true, false):
		descendant.text = text

func _prefab_event(method: String, argument: Variant, container: Node2D) -> void:
	if method in ["destroyObject", "DestroyObject", "destroy", "finishAnimation"]:
		_queue_prefab_completion(container)
	elif method == "playSound":
		audio.PlaySoundOneShot(str(argument))
	else:
		push_error("Unhandled prefab event: " + method)

func _scene_event(method: String, argument: Variant, id: String) -> void:
	var ship := bridge.properties(id, "MotherShipManager")
	if not ship.is_empty():
		match method:
			"arrivalSound": audio.PlaySoundOneShot("MothershipArrive")
			"departSound": audio.PlaySoundOneShot("MothershipLeave")
			"dropPlayer":
				bridge.set_active(ship.player, true)
				player_alive = true
				player.startMovement()
				audio.PlaySound("IdlePlayer")
			"finishAnimation":
				bridge.set_active(id, false)
				ui.displayTransmission(0)
		return
	if method == "playSound":
		audio.PlaySoundOneShot(str(argument))
	else:
		push_error("Unhandled original scene animation event: " + method)

func _sample_player_triggers() -> void:
	if _player_trigger_query == null:
		return
	var step := physics_step
	if _trigger_sample == TriggerSample.COMPLETED and step == _last_trigger_step:
		return
	_last_trigger_step = step
	_trigger_sample = TriggerSample.COMPLETED
	var pose: Transform2D = PhysicsServer2D.body_get_state(body.get_rid(), PhysicsServer2D.BODY_STATE_TRANSFORM)
	_player_trigger_query.transform = pose * _player_trigger_transform
	for trigger in scene_triggers:
		trigger.contact = false
	for hit in body.get_world_2d().direct_space_state.intersect_shape(_player_trigger_query, scene_triggers.size()):
		var trigger: Dictionary = _sensor_triggers.get(hit.collider, {})
		if not trigger.is_empty():
			trigger.contact = true
	if body.collision_layer != 0 and body.collision_mask != 0:
		for collider_id in _shop_queries:
			var record: Dictionary = _shop_queries[collider_id]
			var shape: CollisionShape2D = record.shape
			if shape.disabled:
				continue
			var query: PhysicsShapeQueryParameters2D = record.query
			query.transform = pose * shape.transform
			for hit in body.get_world_2d().direct_space_state.intersect_shape(query, scene_triggers.size()):
				var trigger: Dictionary = record.triggers.get(hit.collider, {})
				if not trigger.is_empty():
					trigger.contact = true
	for trigger in scene_triggers:
		_sample_trigger_occupancy(trigger)


func _trigger_admission(trigger: Dictionary) -> TriggerAdmission:
	var visual := bridge.nodes.get(trigger.id) as Node2D
	if not is_instance_valid(trigger.area) or not is_instance_valid(visual) or not visual.is_visible_in_tree():
		return TriggerAdmission.DISARMED
	return TriggerAdmission.ARMED

func _sample_trigger_occupancy(trigger: Dictionary) -> void:
	var next := TriggerOccupancy.INSIDE if trigger.contact and _trigger_admission(trigger) == TriggerAdmission.ARMED else TriggerOccupancy.OUTSIDE
	if next == trigger.occupancy:
		return
	trigger.occupancy = next
	if next == TriggerOccupancy.INSIDE:
		_activate_trigger(trigger)
	elif trigger.script == "ExitShopDoorCollision":
		_rearm_linked_door(trigger)

func _disarm_trigger(trigger: Dictionary) -> void:
	bridge.nodes[trigger.id].visible = false

func _rearm_linked_door(trigger: Dictionary) -> void:
	bridge.set_active(trigger.properties.get("linked_door", {}), true)

func _activate_trigger(trigger: Dictionary) -> void:
	if not player_alive or _trigger_admission(trigger) == TriggerAdmission.DISARMED:
		return
	var p: Dictionary = trigger.properties
	match trigger.script:
		"ShopDoorCollision":
			if ui.isUIOpen():
				return
			audio.PlayMusic("ShopMusic")
			ui.open_shop(p.linked_shop_object)
			_disarm_trigger(trigger)
		"TransmissionTrigger":
			ui.displayTransmission(int(p.get("transmission_index", 0)))
		"StartBossfightTrigger":
			begin_boss()
			_disarm_trigger(trigger)
		"BackgroundChangeColorTrigger":
			_set_background_goal(p.background_object, p.color_goal)

func _setup_background() -> void:
	for id in bridge.scene.game_objects:
		if data.coop_mode and str(bridge.scene.game_objects[id].get("name", "")) == "SkyBackground":
			# Preserve the eastern edge while covering the shared western surface.
			var sky := bridge.nodes[id] as Node2D
			sky.position.x += world.surface_left() * 0.5
			sky.scale.x -= world.surface_left()
		var props := bridge.properties(id, "BackgroundScript")
		if props.is_empty() or not bool(props.get("m_Enabled", true)) or not bridge.graphics.has(id):
			continue
		var goal: Dictionary = props.get("goal", {})
		background_goal[id] = {"goal": Color(float(goal.get("r", 0)), float(goal.get("g", 0)), float(goal.get("b", 0))), "state": BackgroundState.IDLE}
		# Start preserves the baked SpriteRenderer.m_Color, not base_color/goal.
		# The source background follows its Cinemachine virtual-camera parent.
		# Bind that visual attachment to the live native camera; the imported
		# virtual-camera Node2D itself does not run Cinemachine.
		var parent_id := str(bridge.scene.game_objects[id].get("parent_id", "0"))
		for component in bridge.components(parent_id):
			var parent_props: Dictionary = component.get("properties", {})
			if parent_props.has("m_Follow") and parent_props.has("m_Lens"):
				bridge.nodes[id].reparent(camera, false)
				break

func _set_background_goal(reference: Variant, serialized_color: Dictionary) -> void:
	var id := bridge.component_owner(reference)
	if not background_goal.has(id):
		return
	background_goal[id].goal = Color(float(serialized_color.get("r", 0)), float(serialized_color.get("g", 0)), float(serialized_color.get("b", 0)))
	background_goal[id].state = BackgroundState.CHANGING

func resetBackgroundColor() -> void:
	for id in background_goal:
		_set_background_goal(id, bridge.properties(id, "BackgroundScript").get("base_color", {}))

func _tick_background() -> void:
	for id in background_goal:
		var state: Dictionary = background_goal[id]
		if state.state != BackgroundState.CHANGING or not bridge.nodes[id].is_visible_in_tree():
			continue
		var sprite: CanvasItem = bridge.graphics[id]
		var goal: Color = state.goal
		var color := sprite.modulate
		color = Color(_background_move_towards(color.r, goal.r), _background_move_towards(color.g, goal.g), _background_move_towards(color.b, goal.b))
		sprite.modulate = color
		if color.r == goal.r and color.g == goal.g and color.b == goal.b:
			state.state = BackgroundState.CONVERGED

func _background_move_towards(current: float, target: float) -> float:
	# Mathf.MoveTowards rounds the subtraction and addition to float32.
	const STEP := 0.0005000000237487257
	_background_float32[0] = target - current
	var difference: float = _background_float32[0]
	if absf(difference) <= STEP:
		return target
	_background_float32[0] = current + signf(difference) * STEP
	return _background_float32[0]

func _resize_camera() -> void:
	if not is_instance_valid(camera):
		return
	# Unity's full-viewport orthographic size is the vertical half-span.
	# Physics/world coordinates remain original metres; UI stays in pixels.
	camera.zoom = Vector2.ONE * get_viewport_rect().size.y / (_camera_orthographic_size * 2.0)
	if scene_name == "Game":
		# Arrival keeps the player inactive, so normal camera tracking has not
		# started yet. Constrain the initial view and any arrival-time resize too.
		_confine_camera(get_viewport_rect().size.x / camera.zoom.x)

func _update_camera(delta: float) -> void:
	var viewport_units := get_viewport_rect().size / camera.zoom
	var target: Vector2 = bridge.nodes[player_go].global_position
	var dead := viewport_units * Vector2(0.2, 0.1) * 0.5
	var offset := target - camera.global_position
	var desired := camera.global_position + Vector2(signf(offset.x) * maxf(0, absf(offset.x) - dead.x), signf(offset.y) * maxf(0, absf(offset.y) - dead.y))
	camera.global_position = camera.global_position.lerp(desired, 1.0 - exp(-4.605170186 * delta))
	_confine_camera(viewport_units.x)

func _confine_camera(viewport_width: float) -> void:
	var left := float(world.surface_left())
	var half_width := minf(viewport_width * 0.5, (data.earthWidth - left) * 0.5)
	camera.global_position.x = clampf(camera.global_position.x, left + half_width, data.earthWidth - half_width)

func _vec(value: Dictionary, fallback: Vector2 = Vector2.ZERO) -> Vector2:
	return Vector2(float(value.get("x", fallback.x)), float(value.get("y", fallback.y)))


func coop_state() -> Dictionary:
	return coop.state()

func leave_coop() -> bool:
	return coop.leave() if coop != null else true
