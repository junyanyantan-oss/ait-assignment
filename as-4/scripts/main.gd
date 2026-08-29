extends Node2D

# Notebook connection only: the existing player, apple, snail, scenes and controls
# remain unchanged. Actions are sent through Godot's normal Input actions.
const HOST := "127.0.0.1"
const PORT := 4242
const ACTION_REPEAT_FRAMES := 6
const MAX_EPISODE_STEPS := 800
const FALL_Y := 850.0

@onready var player = $LevelRoot/Player
@onready var apples = $LevelRoot/Apple
@onready var enemies = $LevelRoot/Enemies

var server := TCPServer.new()
var peer: StreamPeerTCP
var receive_buffer := ""
var player_start := Vector2.ZERO
var episode_steps := 0
var pending_frames := 0
var previous_target_distance := 0.0
var step_reward := 0.0
var terminal_reason := ""
var collected_apple_ids: Dictionary = {}
var enemy_start_states: Array[Dictionary] = []


func _ready() -> void:
	player_start = player.position
	_setup_level()
	var error := server.listen(PORT, HOST)
	if error != OK:
		push_error("Notebook connection failed on %s:%d (error %d)" % [HOST, PORT, error])
	else:
		print("Notebook connection listening on %s:%d" % [HOST, PORT])


# Original enemy connection behavior.
func _setup_level() -> void:
	var scene_enemies = $LevelRoot.get_node_or_null("Enemies")
	if scene_enemies:
		for enemy in scene_enemies.get_children():
			enemy_start_states.append({
				"position": enemy.position,
				"direction": enemy.direction,
				"flip_h": enemy.animated_sprite_2d.flip_h
			})
			enemy.player_died.connect(_on_player_died)


func _physics_process(_delta: float) -> void:
	_poll_network()
	if pending_frames > 0:
		_detect_apple_contact()
		pending_frames -= 1
		if pending_frames == 0:
			_release_inputs()
			_finish_step()


func _poll_network() -> void:
	if peer == null and server.is_connection_available():
		peer = server.take_connection()
		peer.set_no_delay(true)
		print("DQN notebook connected")
	if peer == null:
		return
	peer.poll()
	if peer.get_status() != StreamPeerTCP.STATUS_CONNECTED:
		peer = null
		_release_inputs()
		return
	var available := peer.get_available_bytes()
	if available <= 0:
		return
	receive_buffer += peer.get_utf8_string(available)
	while receive_buffer.contains("\n"):
		var split_at := receive_buffer.find("\n")
		var line := receive_buffer.left(split_at).strip_edges()
		receive_buffer = receive_buffer.substr(split_at + 1)
		if not line.is_empty():
			_handle_command(JSON.parse_string(line))


func _handle_command(message) -> void:
	if typeof(message) != TYPE_DICTIONARY:
		_send({"error": "Expected a JSON object"})
		return
	match message.get("command", ""):
		"reset":
			_reset_episode()
			_send_transition(0.0, false, "reset")
		"step":
			if pending_frames > 0:
				_send({"error": "Previous action is still running"})
				return
			step_reward = -0.01
			terminal_reason = ""
			previous_target_distance = _nearest_apple_distance()
			_apply_action(int(message.get("action", 0)))
			pending_frames = ACTION_REPEAT_FRAMES
		_:
			_send({"error": "Unknown command"})


func _apply_action(action: int) -> void:
	_release_inputs()
	match clampi(action, 0, 5):
		1: Input.action_press("right")
		2: Input.action_press("left")
		3: Input.action_press("jump")
		4:
			Input.action_press("right")
			Input.action_press("jump")
		5:
			Input.action_press("left")
			Input.action_press("jump")


func _release_inputs() -> void:
	Input.action_release("left")
	Input.action_release("right")
	Input.action_release("jump")


func _detect_apple_contact() -> void:
	for apple in apples.get_children():
		var apple_id := apple.get_instance_id()
		if not collected_apple_ids.has(apple_id) and player in apple.get_overlapping_bodies():
			collected_apple_ids[apple_id] = true
			step_reward += 5.0


func _finish_step() -> void:
	episode_steps += 1
	var new_distance := _nearest_apple_distance()
	if previous_target_distance < 9999.0 and new_distance < 9999.0:
		step_reward += clampf((previous_target_distance - new_distance) / 250.0, -0.2, 0.2)
	var done: bool = (not bool(player.alive)) or (float(player.position.y) > FALL_Y)
	if player.position.y > FALL_Y:
		step_reward -= 10.0
		terminal_reason = "fall"
	elif not player.alive:
		terminal_reason = "enemy"
	if episode_steps >= MAX_EPISODE_STEPS:
		done = true
		terminal_reason = "time_limit"
	if collected_apple_ids.size() == apples.get_child_count():
		done = true
		step_reward += 20.0
		terminal_reason = "complete"
	_send_transition(step_reward, done, terminal_reason)


# Original player-death behavior, with reward bookkeeping for the notebook.
func _on_player_died(body):
	body.die()
	step_reward -= 10.0
	terminal_reason = "enemy"


func _reset_episode() -> void:
	_release_inputs()
	pending_frames = 0
	episode_steps = 0
	step_reward = 0.0
	terminal_reason = ""
	collected_apple_ids.clear()
	player.position = player_start
	player.velocity = Vector2.ZERO
	player.alive = true
	player.animated_sprite_2d.animation = "idle"
	for apple in apples.get_children():
		apple.animated_sprite_2d.animation = "default"
	# Connection reset: every episode starts with identical snail positions,
	# directions, sprite orientation and timer phase.
	for index in enemies.get_child_count():
		var enemy = enemies.get_child(index)
		var start_state := enemy_start_states[index]
		enemy.position = start_state["position"]
		enemy.direction = start_state["direction"]
		enemy.animated_sprite_2d.flip_h = start_state["flip_h"]
		var movement_timer := enemy.get_node_or_null("Timer") as Timer
		if movement_timer != null:
			movement_timer.start()


func _nearest_node(from_position: Vector2, nodes: Array, skip_collected := false) -> Node2D:
	var nearest: Node2D = null
	var best := INF
	for node in nodes:
		if skip_collected and collected_apple_ids.has(node.get_instance_id()):
			continue
		var distance := from_position.distance_to(node.global_position)
		if distance < best:
			best = distance
			nearest = node
	return nearest


func _nearest_apple_distance() -> float:
	var target := _nearest_node(player.global_position, apples.get_children(), true)
	return 9999.0 if target == null else player.global_position.distance_to(target.global_position)


func _state() -> Array:
	var apple := _nearest_node(player.global_position, apples.get_children(), true)
	var enemy := _nearest_node(player.global_position, enemies.get_children())
	var apple_delta: Vector2 = Vector2.ZERO
	var enemy_delta: Vector2 = Vector2.ZERO
	if apple != null:
		apple_delta = apple.global_position - player.global_position
	if enemy != null:
		enemy_delta = enemy.global_position - player.global_position
	return [
		player.position.x / 1280.0, player.position.y / 720.0,
		player.velocity.x / 300.0, player.velocity.y / 850.0,
		1.0 if player.is_on_floor() else 0.0,
		apple_delta.x / 1280.0, apple_delta.y / 720.0,
		enemy_delta.x / 1280.0, enemy_delta.y / 720.0,
		float(collected_apple_ids.size()) / maxf(1.0, float(apples.get_child_count()))
	]


func _send_transition(reward: float, done: bool, reason: String) -> void:
	_send({"state": _state(), "reward": reward, "done": done, "info": {
		"score": collected_apple_ids.size() * 5,
		"apples_collected": collected_apple_ids.size(),
		"distance_travelled": absf(player.position.x - player_start.x),
		"episode_steps": episode_steps, "reason": reason}})


func _send(message: Dictionary) -> void:
	if peer != null:
		peer.put_data((JSON.stringify(message) + "\n").to_utf8_buffer())
