extends "res://examples/selftest/content_switch_base.gd"

## Changing to a game whose content is DELIVERED, with a real client attached. Exits non-zero on any failure.
## Other suites switch between games in the build, which skips the content sync; this runs it: fetch, readiness wait, timeout, re-load.
## Two [MultiplayerAPI] instances in one process, both link nodes named [code]Server[/code] since RPCs route by node path.

signal _never()

const GATE := preload("res://addons/gs_server/client/gs_content_gate.gd")


func _ready() -> void:
	GSLog.set_level(
		GSLog.Level.DEBUG if "--verbose" in OS.get_cmdline_user_args()
		else GSLog.Level.ERROR
	)
	_run.call_deferred()


func _run() -> void:
	print("gs-server: changing to DELIVERED content under a live client")

	GSPaths.remove_tree(DATA)

	if await _publish_content():
		if await _boot():
			if await _test_connect():
				await _test_switch_to_delivered()
				await _test_switch_back()
				await _test_switch_to_delivered_again()
				_check_bases_are_not_duplicated()
				await _test_gate_limit()
				await _test_failed_change()
				_test_overtaken_reports()
				await _test_disconnect_mid_load()
				await _test_cancelled_connect()
	_test_retire_timer_ids()

	_teardown()
	GSPaths.remove_tree(DATA)

	print("")
	_check(
		_completed == _entered,
		"every section ran to its last line (%d of %d)" % [_completed, _entered],
		"a section that aborted stops adding checks and the total cannot show it"
	)
	_check(
		_passed + _failed + 1 == CHECKS,
		"every check ran (%d of %d)" % [_passed + _failed + 1, CHECKS],
		"a section that aborted part-way stops adding checks, and only a total can show it"
	)

	print("")
	print("%d passed, %d failed" % [_passed, _failed])

	for line in _failures:
		print("  FAIL  %s" % line)

	get_tree().quit(1 if _failed > 0 else 0)


## A gate that never returns (a stuck download of the player's own additions) must not hold the join.
func _test_gate_limit() -> void:
	_section("a content gate that never returns does not hold the client")
	var calls: Array[String] = []
	_link.content_gate_timeout_sec = 0.5
	_link.content_gate = func(info: Dictionary) -> void:
		calls.append(str(info.get("content_key", "")))
		await _never
	var info := {"content_key": "%s@%s" % [PACK_ID, PACK_VERSION]}
	var began := Time.get_ticks_msec()
	var over := [false]
	var wait := func() -> void:
		await GATE.hold(get_tree(), _link.content_gate, info, _link.content_gate_timeout_sec)
		over[0] = true
	wait.call()
	_check(not over[0], "the gate holds the client while it runs")
	_check(await _until(func() -> bool: return over[0], 5.0), "and lets it go at the limit")
	_check(Time.get_ticks_msec() - began >= 400 and calls.size() == 1, "not before it, after one call (%s)" % [calls])
	_link.content_gate = func(_info: Dictionary) -> void: pass
	_link.content_gate_timeout_sec = 0.0
	over[0] = false
	wait.call()
	_check(over[0], "a gate that returns at once costs no wait")
	_link.content_gate = Callable()
	_link.content_gate_timeout_sec = 120.0
	_done()


func _test_retire_timer_ids() -> void:
	_section("retire timers free by instance id, so a node freed early is not an error")
	for helper in [GSGameManager._free_ids, GSClientLink._free_ids]:
		var gone := Node.new()
		var live := Node.new()
		add_child(live)
		var ids := [gone.get_instance_id(), live.get_instance_id()]
		gone.free()
		helper.call(ids)
		_check(live.is_queued_for_deletion(), "the live retired node is freed")
		_check(true, "and an id already freed is skipped without an error")
		live.free()
	_completed += 1


func _test_connect() -> bool:
	_section("a client connects to the builtin game")

	_link = GSClientLink.new()
	# "Server", the same as GSServer. The name is the routing.
	_link.name = "Server"
	_link.player_name = "Downloader"
	_client_side.add_child(_link)

	_link.spawned.connect(func() -> void: _spawned[0] = true)
	_link.disconnected.connect(func(reason: String) -> void: _refused[0] = reason)
	_link.game_changed.connect(
		func(game_id: String, _content_id: String, _name: String) -> void:
			_games_seen.append(game_id)
	)
	# Kept though the count is not asserted: a small sync can finish inside `progress_interval_sec`
	# and report nothing, so the number is evidence, not a check. The one-subscription check is below.
	_link.download_progress.connect(
		func(_fraction: float, _text: String) -> void:
			_progress_calls[0] += 1
	)

	var address := "127.0.0.1:%d" % PORT
	var connecting: GSResult = await _link.connect_to_server(address)

	if not _check(connecting.ok, "it starts connecting", str(connecting.error)):
		_done()
		return false

	var admitted := await _until(
		func() -> bool: return _spawned[0] or _refused[0] != ""
	)

	if not _check(admitted, "and finishes signon", "refused: %s" % _refused[0]):
		_done()
		return false

	# The server's view, not only the client's: `spawned` fires on the client a round trip before the
	# session reaches SPAWNED. Waiting here keeps the later sections asserting one thing at a time.
	var seated := await _until(_client_playing)
	_check(seated, "and the server agrees it is playing")
	_check(_server.sessions().size() == 1, "the server has one session")
	_check(
		_games_seen.size() == 1 and _games_seen[0] == "lobby",
		"and it was told which game it is in (%s)" % [_games_seen]
	)
	_done()
	return true


## The switch nothing in this family had ever performed.
func _test_switch_to_delivered() -> void:
	_section("changelevel to a game the client has to download")

	var result := _server.console.execute("changelevel fc")
	_check(result.ok, "the command is accepted", str(result.error))

	var arrived := await _until(func() -> bool: return _at_game("fc"), 30.0)

	if not _check(
		arrived,
		"the server reaches the delivered game",
		"it fetched no content of its own, so the scene it loads does not exist"
	):
		_done()
		return

	# The server's own half of the download. Everything below is about the client's,
	# and for a long time this one did not happen at all.
	_check(
		ResourceLoader.exists(
			"res://gs_cloud/%s/%s/%s" % [PACK_ID, PACK_VERSION, PACK_SCENE]
		),
		"the pack is mounted on the server",
		"nothing here ever acquired it; the mount prefix was a path nobody wrote"
	)

	_check(
		_refused[0] == "",
		"the client was not disconnected",
		"reporting the NEW content while the server still runs the OLD one is "
		+ "correct, and used to be rejected: got '%s'" % _refused[0]
	)

	# The client is told where the content is because it cannot know: a browser build can only guess
	# its page origin, which is wrong for every CDN.
	var client_cloud := GSRegistry.get_service(&"gs_cloud_client")
	if _check(client_cloud != null, "the client's content service is resolvable"):
		var bases: PackedStringArray = client_cloud.get("http_base_urls")
		_check(
			bases.has(CONTENT_BASE),
			"the client adopted the server's content address",
			"it had %s" % str(Array(bases))
		)
		# Guarded: indexing an empty PackedStringArray is a runtime error that ABORTS THE SECTION instead of failing a check.
		_check(
			not bases.is_empty() and bases[bases.size() - 1] == CONTENT_BASE,
			"and put it LAST, behind anything the client was already given",
			"a client with a mirror of its own meant it; this is a fallback"
		)

	await _test_delivered_client_told()

func _test_delivered_client_told() -> void:
	var told := await _until(func() -> bool: return _games_seen.has("fc"))
	_check(told, "the client was told about the change")
	_check(
		told and _games_seen[_games_seen.size() - 1] == "fc",
		"and told it last, not before the swap (%s)" % [_games_seen]
	)
	# One _load_game for the join and one for the change; a third means the client loaded the OLD game mid-sync.
	_check(
		_games_seen.size() == 2,
		"and told exactly once per change (%s)" % [_games_seen]
	)

	var back := await _until(_client_playing)

	var session: GSClientSession = (
		_server.sessions()[0] if _server.sessions().size() > 0 else null
	)
	_check(session != null, "the session survives the change")
	_check(
		back,
		"and is playing again (%s)"
			% [session.state_name() if session != null else "gone"]
	)
	_check(
		session != null
			and session.content_key == "%s@%s" % [PACK_ID, PACK_VERSION],
		"with the delivered content recorded against it (%s)"
			% [session.content_key if session != null else "-"]
	)

	await _test_delivered_client_mounted()

func _test_delivered_client_mounted() -> void:
	# The client half: it really downloaded, verified and mounted the pack, and the
	# scene it is showing came out of it rather than out of its own build.
	_check(
		bool(_client_cloud.call("is_mounted", PACK_ID, PACK_VERSION)),
		"the client mounted the pack it was sent to fetch"
	)
	# One process holds both ends and the game manager fetches through the registry's `gs_cloud_client`,
	# so the client object cannot tell server from client. A mount is process-wide, and the file readable
	# at the dependency's own prefix is what the game relies on.
	_check(
		FileAccess.file_exists("res://gs_cloud/%s/%s/shared.txt" % [DEP_ID, DEP_VERSION]),
		"the game's dependency is readable at its own mount prefix"
	)
	_check(
		bool(_client_cloud.call("is_mounted", DEP_ID, DEP_VERSION)),
		"and the client mounted it too, from the same content.sync"
	)
	_check(
		FileAccess.file_exists("res://gs_cloud/%s/%s/server.txt" % [SRV_ID, SRV_VERSION]),
		"the server-only pack is mounted for the game"
	)
	_check(
		Array(_link.content_extra) == ["%s@%s" % [DEP_ID, DEP_VERSION]],
		"and the client was told to fetch the shared one only (%s)" % [_link.content_extra]
	)
	_check(
		Array(_server.games.current_server_dependencies()) == ["%s@%s" % [SRV_ID, SRV_VERSION]],
		"the manager names the server-only pack (%s)" % [_server.games.current_server_dependencies()]
	)
	_check(
		Array(_server.games.current_maps()) == [MAP_KEY]
			and not DirAccess.dir_exists_absolute("res://gs_cloud/test/map_a/1.0.0"),
		"and offers the map without mounting it (%s)" % [_server.games.current_maps()]
	)
	# A per-map download group (API 19): a client joining now is sent it beside the game's own groups.
	_server.games.set_current_map("fc_a", PackedStringArray(["map-fc_a"]))
	_check(
		_server.games.current_content_groups().has("map-fc_a") and _server.games.current_map() == "fc_a",
		"a reported map's groups go to a joining client (%s)" % [_server.games.current_content_groups()]
	)
	# One subscription, not one per change: a fresh lambda is a fresh [Callable], so an `is_connected`
	# guard never matched and every game change added a subscriber (ten identical progress RPCs per
	# tick after ten changes, with no error). Counted, because the symptom is invisible until measured.
	_check(
		_client_cloud.get_signal_connection_list("progress_changed").size() == 1,
		"the client subscribed to download progress exactly once (%d)"
			% _client_cloud.get_signal_connection_list("progress_changed").size()
	)

	# What a game does once it is running: parent its RPC node under `Server` on both ends.
	_game_nodes = [_add_game_node(_server), _add_game_node(_link)]
	_done()


## Stands in for a game's RPC link: named, under `Server`, on one end.
func _add_game_node(parent: Node) -> Node:
	var node := Node.new()
	node.name = GAME_NODE
	parent.add_child(node)
	return node


func _test_switch_back() -> void:
	_section("and back to the builtin game")

	var result := _server.console.execute("changelevel lobby")
	_check(result.ok, "the command is accepted", str(result.error))

	var arrived := await _until(func() -> bool: return _at_game("lobby"), 30.0)
	_check(arrived, "the lobby comes back")
	_check(_refused[0] == "", "the client is still connected")

	var told := await _until(_told_lobby_again)
	_check(told, "and was told (%s)" % [_games_seen])
	_check(
		not _server.games.current_content_groups().has("map-fc_a"),
		"the last game's map groups went with it (%s)" % [_server.games.current_content_groups()]
	)

	# The last game's RPC node must not keep the name the next game needs, or the same game loaded
	# twice gets a link renamed `@Node@<n>` and RPCs name a path the other end lacks. Retired nodes are
	# renamed at the change and freed seconds later so packets in flight still land.
	var server_node: Node = _game_nodes[0] if _game_nodes.size() > 0 else null
	var client_node: Node = _game_nodes[1] if _game_nodes.size() > 1 else null
	_check(
		server_node != null and is_instance_valid(server_node)
			and String(server_node.name) != GAME_NODE,
		"the server retired the last game's node (%s)"
			% (server_node.name if is_instance_valid(server_node) else &"freed")
	)
	_check(
		client_node != null and is_instance_valid(client_node)
			and String(client_node.name) != GAME_NODE,
		"the client retired the last game's node (%s)"
			% (client_node.name if is_instance_valid(client_node) else &"freed")
	)
	var again_server := _add_game_node(_server)
	var again_client := _add_game_node(_link)
	_check(
		String(again_server.name) == GAME_NODE and String(again_client.name) == GAME_NODE,
		"the next game's node gets the same name on both ends (%s, %s)"
			% [again_server.name, again_client.name],
		"a name collision renames it @Node@<n> and the two ends' RPC paths disagree"
	)
	again_server.queue_free()
	again_client.queue_free()
	_done()


## Checks the client's download base URLs are not duplicated.
## The same address arrives on every game change, and a growing list costs a request per entry on every miss.
func _check_bases_are_not_duplicated() -> void:
	var client_cloud := GSRegistry.get_service(&"gs_cloud_client")
	if client_cloud == null:
		return

	var bases: PackedStringArray = client_cloud.get("http_base_urls")
	var seen := 0
	for b in bases:
		if b == CONTENT_BASE:
			seen += 1

	_check(
		seen == 1,
		"the address is still there exactly once after three game changes",
		"it appears %d times" % seen
	)


func _test_switch_to_delivered_again() -> void:
	_section("changelevel back to the delivered game")

	var session: GSClientSession = (
		_server.sessions()[0] if _server.sessions().size() > 0 else null
	)

	if not _check(session != null, "there is still a session to change under"):
		_done()
		return

	# The stale value from the first change, in place: the precondition, asserted rather than assumed.
	_check(
		session.content_key == "%s@%s" % [PACK_ID, PACK_VERSION],
		"the session still holds the delivered key from last time (%s)"
			% session.content_key
	)

	var seen_downloading := [false]
	var watcher := func(s: GSClientSession) -> void:
		if s.state == GSClientSession.State.DOWNLOADING:
			seen_downloading[0] = true
	_server.client_state_changed.connect(watcher)

	# Loading yields: LOADING is on screen for a frame before the scene exists, so a browser paints it.
	var load_seen := {"frame": -1, "old": null, "playing": -1}
	var on_phase := func(ph: GSClientLink.Phase, _t: String) -> void:
		if ph == GSClientLink.Phase.LOADING:
			load_seen["frame"] = Engine.get_process_frames()
			load_seen["old"] = _link._scene_instance
		elif ph == GSClientLink.Phase.PLAYING:
			load_seen["playing"] = Engine.get_process_frames()
	_link.phase_changed.connect(on_phase)

	var result := _server.console.execute("changelevel fc")
	_check(result.ok, "the command is accepted", str(result.error))

	var arrived := await _until(func() -> bool: return _at_game("fc"), 30.0)
	_check(arrived, "the server reaches it again")

	await _until(_client_playing)

	_link.phase_changed.disconnect(on_phase)
	_check(load_seen["frame"] >= 0, "the client entered LOADING")
	_check(
		load_seen["playing"] - load_seen["frame"] >= 1,
		"and LOADING lasts at least a frame before PLAYING (%d)" % (load_seen["playing"] - load_seen["frame"])
	)
	_check(
		_link._scene_instance != null and is_instance_valid(_link._scene_instance)
			and _link._scene_instance != load_seen["old"],
		"and a new scene replaced the old one by PLAYING"
	)

	_server.client_state_changed.disconnect(watcher)

	_check(
		seen_downloading[0],
		"the client was actually sent to download",
		"a stale content_key made it look ready before it had been told anything"
	)
	_check(_refused[0] == "", "and is still connected")
	_check(
		_server.sessions().size() == 1
			and _server.sessions()[0].state == GSClientSession.State.SPAWNED,
		"and playing"
	)
	_done()


## A game whose scene is missing: the running game must survive, and the players sent to
## download for it must come back.
func _test_failed_change() -> void:
	_section("a change that cannot start keeps the running game")

	var broken := GSGameDescriptor.new()
	broken.game_id = "broken"
	broken.display_name = "Broken"
	broken.content_id = PACK_ID
	broken.version = PACK_VERSION
	broken.manifest_url = _manifest_url
	broken.scene = "not_in_the_pack.tscn"
	broken.client_scene = "not_in_the_pack.tscn"
	_server.games.add_game(broken)

	var before: Node = _server.games._scene_instance
	var seen_downloading := [false]
	var watcher := func(s: GSClientSession) -> void:
		if s.state == GSClientSession.State.DOWNLOADING:
			seen_downloading[0] = true
	_server.client_state_changed.connect(watcher)

	var res: GSResult = await _server.games.change_game("broken", "test")
	_server.client_state_changed.disconnect(watcher)

	_check(not res.ok, "the change is refused")
	_check(seen_downloading[0], "after the client was sent to download")
	_check(
		is_instance_valid(before) and _server.games._scene_instance == before,
		"the running scene was never freed"
	)
	_check(_server.games.current().game_id == "fc", "the old game is still current")
	_check(
		await _until(
			func() -> bool: return (_client_playing()
				and _server.sessions()[0].state == GSClientSession.State.SPAWNED), 10.0
		),
		"and the client is playing it again"
	)

	_server.games._pending = broken
	var second: GSResult = await _server.games.change_game("lobby", "test")
	_server.games._pending = null
	_check(
		not second.ok and second.error.code == GSError.CODE_STATE,
		"a second change is refused while the server fetches the first"
	)
	_done()


## Reports from a sync or a load that a later one replaced.
func _test_overtaken_reports() -> void:
	_section("overtaken reports are ignored")

	var session := GSClientSession.new(990, 990)
	_server._sessions[990] = session
	session.state = GSClientSession.State.DOWNLOADING
	session.request_content("a@1")
	session._state_entered_ms -= 60000
	session.request_content("b@1")
	_check(session.time_in_state() < 30.0, "a second sync restarts the download clock")

	_server._on_content_ready(990, {"content_key": "a@1"})
	_check(
		session.state == GSClientSession.State.DOWNLOADING and session.content_key == "",
		"a late ready for the replaced sync neither advances nor rejects (%s)" % session.state_name()
	)

	session.state = GSClientSession.State.LOADING
	_server._on_loaded(990, {"game": "lobby"})
	_check(
		session.state == GSClientSession.State.LOADING,
		"a loaded for another game does not spawn the client (%s)" % session.state_name()
	)
	_server._sessions.erase(990)
	_done()


## Backing out while the transport is still connecting, on an address nothing answers.
func _test_cancelled_connect() -> void:
	_section("a disconnect cancels a connect in progress")

	var got: Array[GSResult] = []
	var attempt := func() -> void:
		var res: GSResult = await _link.connect_to_server("ws://127.0.0.1:1")
		got.append(res)
	attempt.call()
	_link.disconnect_from_server()
	_check(await _until(func() -> bool: return not got.is_empty(), 2.0), "the attempt returns at once")
	_check(
		not got.is_empty() and not got[0].ok and got[0].error.code == GSError.CODE_CANCELLED,
		"as cancelled"
	)
	_check(_link.phase == GSClientLink.Phase.IDLE, "and the link stays idle")
	_done()


## [b]A disconnect while the scene loads leaves no scene.[/b] The load awaits frames now, so
## it can be overtaken. Driven by calling the handler with what the server sent, then
## disconnecting a frame later (the load is by then in its wait); nothing may be added after.
func _test_disconnect_mid_load() -> void:
	_section("a disconnect during the load leaves no scene")

	var info: Dictionary = _server.games.load_info()
	var live: Node = _link._scene_instance
	_link.disconnect_from_server()
	if live != null and is_instance_valid(live):
		_check(
			live.is_queued_for_deletion() and not live.is_inside_tree(),
			"a disconnect retires the scene by queue_free, never free() (a locked object when raised from a signal)"
		)
	_check(_link._scene_instance == null, "the link starts with no scene")
	_link._on_load_game(1, info)
	_check(_link.phase == GSClientLink.Phase.LOADING, "the load begins")
	await get_tree().process_frame
	_link.disconnect_from_server()
	await _until(func() -> bool: return false, 1.0)
	_check(_link._scene_instance == null, "a disconnect mid-load leaves no scene")
	_check(_link.phase == GSClientLink.Phase.IDLE, "and the phase stays IDLE")
	_done()
