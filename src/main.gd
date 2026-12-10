extends Node
## Hexstead: build on a random island. The TV shows the board in 3D; each
## player's cards and choices live on their phone (the GameNight app opens the
## phone page by itself). AI seats, and players whose phone is away, are
## played by bots so the table never stalls.

## Seconds a player without a phone gets before the bot takes their turn.
const AWAY_GRACE := 15.0
## Seconds after a win before a new island rises.
const NEXT_ISLAND := 12.0
const BOT_NAMES := ["Bramble", "Cobble", "Thistle", "Juniper", "Marigold"]

var state: Rules
var roster: Array = []
var island: Island
var hud: Hud
var session := ""
var phase := "idle"
var phones := {}  # player id -> open phone screens
var bot_clock := 0.0
var away_clock := 0.0
var over_clock := 0.0
var sent_events := -1
var seed_value := 0
var bot_step := 0.9
## Screenshot mode: `-- --shot out.png [--moves N] [--seed N] [--yaw D]`.
var shot := ""
var shot_moves := 0
var shot_bolt := false
## Seconds into a dice throw to take the shot at; negative means no throw.
var shot_roll_at := -1.0
## Which of the glowing hints the phone points at in the shot.
var shot_aim := -1
var _shown_event := {}


func _ready() -> void:
	island = Island.new()
	add_child(island)
	hud = Hud.new()
	add_child(hud)
	hud.roll_landed.connect(_on_roll_landed)
	var args := OS.get_cmdline_user_args()
	var env_step := OS.get_environment("HEXSTEAD_BOT_STEP")
	if env_step != "":
		bot_step = float(env_step)
	for i in args.size():
		match args[i]:
			"--shot": shot = args[i + 1]
			"--moves": shot_moves = int(args[i + 1])
			"--seed": seed_value = int(args[i + 1])
			"--yaw": island.still = float(args[i + 1])
			"--phone": phones["p1"] = 1
			"--roll-at": shot_roll_at = float(args[i + 1])
			"--aim": shot_aim = int(args[i + 1])
			"--bolt": shot_bolt = true
	if GameNight.launched_by_daemon:
		GameNight.daemon_connected.connect(_declare_phone_page)
		GameNight.prepared.connect(_on_prepared)
		GameNight.started.connect(func(_s): phase = "running")
		GameNight.resumed.connect(func(_s): phase = "running")
		GameNight.paused.connect(func(_s): phase = "paused")
		GameNight.disposed.connect(_on_disposed)
		GameNight.players_updated.connect(_on_players_updated)
		GameNight.player_left.connect(_on_player_left)
		GameNight.companion_message.connect(_on_phone_message)
		GameNight.companion_presence.connect(_on_phone_presence)
	else:
		roster = _roster_from([], [])
		if shot != "":
			# A screenshot with a phone player shows the TV's hints.
			roster[0] = {id = "p1", name = "Joep", color = Rules.COLORS[0], bot = false}
		_new_game()
		phase = "running"
	if shot != "":
		_take_shot()


func _new_game() -> void:
	var s := seed_value if seed_value != 0 else int(Time.get_unix_time_from_system()) % 2147483646 + 1
	if seed_value != 0:
		seed_value += 1
	state = Rules.create(roster, s)
	bot_clock = 0.0
	away_clock = 0.0
	over_clock = 0.0
	island.build(state, s, shot == "")
	hud.bind(state, self)
	_broadcast()


func _roster_from(seats: Array, players: Array) -> Array:
	var out: Array = []
	for seat in seats:
		var o: Dictionary = seat.get("occupant", {})
		var kind := str(o.get("kind", "empty"))
		if kind == "empty":
			continue
		var entry := {id = str(o.get("player_id", "")), bot = kind == "ai", name = "Bot %d" % (int(seat.get("index", 0)) + 1)}
		for player in players:
			if str(player.get("id", "")) == entry.id:
				entry.name = player.get("name", entry.name)
				if player.has("color"):
					entry.color = player.color
		out.append(entry)
	# Hexstead needs company: fill up to three with bots (four when watching).
	var want := 3 if GameNight.launched_by_daemon else 4
	var k := 0
	while out.size() < want:
		out.append({bot = true, name = BOT_NAMES[k % BOT_NAMES.size()]})
		k += 1
	# Player colours must differ on the board even when profiles agree.
	var used := {}
	for p in out:
		if not p.has("color") or used.has(p.color):
			for c in Rules.COLORS:
				if not used.has(c):
					p.color = c
					break
		used[p.color] = true
	return out


# --- Phones ---------------------------------------------------------------

## GameNight serves the phone page from a real folder; the SDK copies it out.
func _declare_phone_page() -> void:
	GameNight.declare_companion_folder("res://phone", "index.html")


func has_phone(p: Dictionary) -> bool:
	return p.id != "" and phones.get(p.id, 0) > 0


func _send_view(p: Dictionary, i: int) -> void:
	if has_phone(p) and GameNight.launched_by_daemon:
		GameNight.send_companion_message(state.view(i), p.id)


func _broadcast() -> void:
	if not state:
		return
	for p in state.players:
		_send_view(p, p.index)
	sent_events = state.events


func _on_phone_presence(player_id: String, connected: bool) -> void:
	phones[player_id] = maxi(0, phones.get(player_id, 0) + (1 if connected else -1))
	if connected and state:
		for p in state.players:
			if p.id == player_id:
				_send_view(p, p.index)


func _on_phone_message(player_id: String, data: Variant) -> void:
	if not state or typeof(data) != TYPE_DICTIONARY:
		return
	for p in state.players:
		if p.id == player_id:
			if data.get("a", "") == "aim":
				_aim(p.index, str(data.get("kind", "")), int(data.get("id", 0)))
				return
			var why := act(p.index, data)
			if why != "":
				GameNight.send_companion_message({t = "error", text = why}, player_id)


# --- Session --------------------------------------------------------------

func _on_prepared(session_id: String, seats: Array, players: Array) -> void:
	session = session_id
	roster = _roster_from(seats, players)
	_new_game()
	phase = "ready"
	# Leavers become bots (_on_player_left), so the host never restarts the
	# island for them; newcomers join on the next island.
	GameNight.notify_participation(session_id, false)
	GameNight.notify_ready(session_id)


## A profile picked up in the lobby: same seat, new name. Board colours stay,
## so nobody's roads change colour halfway through.
func _on_players_updated(players: Array) -> void:
	for player in players:
		var id := str(player.get("id", ""))
		var new_name := str(player.get("name", ""))
		if id == "" or new_name == "":
			continue
		for p in roster + (state.players if state != null else []):
			if str(p.get("id", "")) == id:
				p.name = new_name
	if state != null:
		hud.bind(state, self) # rebuilds the name rows only
		_broadcast()


## Someone left the party mid-game: a bot plays their colour from here on,
## with their name, roads and points. The island keeps going.
func _on_player_left(_seat_index: int, player_id: String) -> void:
	for p in roster + (state.players if state != null else []):
		if str(p.get("id", "")) == player_id:
			p.bot = true
	if state != null:
		hud.bind(state, self)
		_broadcast()


func _on_disposed(_s: String) -> void:
	session = ""
	phase = "idle"


func act(i: int, action: Dictionary) -> String:
	var before := state.phase
	var why := state.act(i, action)
	if why == "":
		away_clock = 0.0
		_show(state.last_event)
		_broadcast()
		if state.phase == "over" and before != "over" and session != "":
			_save_stats()
			GameNight.notify_finished(session)
	return why


## Each player's own record, kept with their profile between nights (the
## shape is in save-schema.json): games finished, games won, best score.
func _save_stats() -> void:
	for p in state.players:
		var id := str(p.get("id", ""))
		if p.bot or id == "":
			continue
		var stats: Variant = GameNight.player_data(id, {})
		if not stats is Dictionary:
			stats = {}
		stats.played = int(stats.get("played", 0)) + 1
		if state.winner == p.index:
			stats.wins = int(stats.get("wins", 0)) + 1
		stats.bestPoints = maxi(int(stats.get("bestPoints", 0)), Rules.vp(p))
		GameNight.save_player_data(id, stats)


## How many games this player has won, over all nights.
func wins(p: Dictionary) -> int:
	var stats: Variant = GameNight.player_data(str(p.get("id", "")), {})
	return int(stats.get("wins", 0)) if stats is Dictionary else 0


## Animate what just happened on the TV.
func _show(event: Dictionary) -> void:
	if event.is_empty() or event == _shown_event:
		return
	_shown_event = event
	island.sync(state, shot == "")
	hud.on_event(event)
	_update_targets()


func _on_roll_landed(event: Dictionary) -> void:
	island.harvest(state, event.got)
	if event.sum == 7:
		island.lightning()


## Show everyone where a phone player on turn may build.
func _update_targets() -> void:
	var p := state.player(state.turn)
	if p.bot or state.phase == "over":
		island.hide_targets()
		return
	var legal: Dictionary = state.view(state.turn).legal
	for kind in ["hamlet", "road", "storm"]:
		if legal.has(kind) and state.phase in ["setup_hamlet", "setup_road", "storm"]:
			island.show_targets(state, kind, legal[kind])
			return
	island.hide_targets()


## A phone points at a spot while its player picks; show it on the TV.
func _aim(i: int, kind: String, id: int) -> void:
	if i != state.turn:
		return
	var legal: Dictionary = state.view(i).legal
	var ids: Array = legal.get(kind, []) if typeof(legal.get(kind)) == TYPE_ARRAY else []
	if ids.is_empty():
		# Back out of building: the hints go, except the ones setup always shows.
		if state.phase == "build":
			island.hide_targets()
		else:
			island.aim(0)
		return
	island.show_targets(state, kind, ids)
	island.aim(id if ids.has(id) else 0)


func bot_turn(i: int) -> bool:
	var p := state.player(i)
	return p.bot or (not has_phone(p) and away_clock >= AWAY_GRACE)


func _process(delta: float) -> void:
	if not state or phase != "running" or shot != "":
		return
	if state.phase == "over":
		over_clock += delta
		if over_clock > NEXT_ISLAND:
			_new_game()
		return
	var p := state.player(state.turn)
	if not p.bot and not has_phone(p):
		away_clock += delta
	if bot_turn(state.turn) and not hud.busy() and not island.busy():
		bot_clock += delta
		if bot_clock >= bot_step:
			bot_clock = 0.0
			var choice := Bot.choose(state, state.turn)
			if choice.is_empty() or act(state.turn, choice) != "":
				act(state.turn, {a = "end"})
	else:
		bot_clock = 0.0
	if state.events != sent_events:
		_broadcast()


func _unhandled_input(event: InputEvent) -> void:
	if event.is_action_pressed("ui_cancel"):
		if session != "" and phase == "running":
			GameNight.request_overlay()
		elif not GameNight.launched_by_daemon:
			get_tree().quit()


# --- Screenshots ----------------------------------------------------------

func _take_shot() -> void:
	# Play some moves instantly so the board has pieces on it.
	var moves := 0
	while moves < shot_moves and state.phase != "over":
		var i := state.turn
		var choice := Bot.choose(state, i)
		if choice.is_empty() or state.act(i, choice) != "":
			state.act(i, {a = "end"})
		moves += 1
		# Stop on the phone player's turn, so the hints show.
		if moves >= shot_moves and not state.player(state.turn).bot:
			break
	if shot_roll_at >= 0.0:
		# Play on to a throw that gives somebody something.
		while state.phase != "over":
			var i := state.turn
			if state.phase == "roll":
				state.act(i, {a = "roll"})
				if not state.last_event.got.is_empty() and state.last_event.sum != 7:
					break
				continue
			var choice := Bot.choose(state, i)
			if choice.is_empty() or state.act(i, choice) != "":
				state.act(i, {a = "end"})
	island.sync(state, false)
	_update_targets()
	if shot_aim >= 0 and not island.target_ids.is_empty():
		island.aim(island.target_ids[mini(shot_aim, island.target_ids.size() - 1)])
	hud.bind(state, self)
	for _f in 60:
		await get_tree().process_frame
	hud.on_event(state.last_event)
	if shot_roll_at >= 0.0:
		# Software rendering is slow; slow the clock so the shot lands on time.
		Engine.time_scale = 0.03
		var seen := 0.0
		while seen < shot_roll_at:
			await get_tree().process_frame
			seen += get_process_delta_time()
	else:
		for _f in 30:
			await get_tree().process_frame
	if shot_bolt and island.storm:
		island.storm.get_node("Bolt").show()
		island.storm.get_node("Flash").light_energy = 4.0
		await get_tree().process_frame
		await get_tree().process_frame
	var img := get_viewport().get_texture().get_image()
	img.save_png(shot)
	print("saved ", shot)
	get_tree().quit()
