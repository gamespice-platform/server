@tool
extends "res://addons/gs_server/client/gs_client_link_loading.gd"

## Connecting, transport fallback and disconnecting of [GSClientLink].


## Connects to a server and runs the whole join flow.
## Returns when the client is playing, or with a failure naming the stage that went wrong.
func connect_to_server(address: String, password: String = "") -> GSResult:
	if _connected or _connecting:
		disconnect_from_server()
	_drop_adopted_content_bases()

	_connect_gen += 1
	var gen := _connect_gen
	_connecting = true
	_trying_first = false

	_password = password
	_last_address = address
	_reason_reported = false
	_set_phase(Phase.CONNECTING, "Connecting…")

	var res: GSResult = await _run_attempts(address, gen)
	if gen == _connect_gen:
		_connecting = false

	if _rejoined_from == gen:
		while is_inside_tree() and _secure_rejoin:
			await get_tree().process_frame
		if _connected:
			return GSResult.success(true)
		return GSResult.failure(
			last_error if last_error != null
			else GSError.make(GSError.CODE_NETWORK, "Could not connect.")
		)
	return res


## Tries each transport in turn. Returns early, touching nothing, once attempt [param gen] was replaced.
func _run_attempts(address: String, gen: int) -> GSResult:
	if transport != null:
		return await _connect_with(transport, address, transport.connect_timeout_sec, gen)

	var udp := _udp_target(address)
	if udp != "":
		var enet := GSTransportENet.new()  # perf-lint: allow alloc once a connect
		_trying_first = transport_preference != "udp"
		last_error = null
		var over_udp: GSResult = await _connect_with(
			enet, udp, udp_connect_timeout_sec if _trying_first else enet.connect_timeout_sec, gen
		)
		if gen != _connect_gen:
			return over_udp
		_trying_first = false
		if over_udp.ok or transport_preference == "udp":
			return over_udp
		GSLog.info(
			CHANNEL,
			"UDP did not answer; falling back to WebSocket",
			{"udp": udp, "waited_sec": udp_connect_timeout_sec}  # perf-lint: allow alloc once a connect
		)
		last_error = null
		_set_phase(Phase.CONNECTING, "Connecting…")

	var ws := GSTransportAuto.new()  # perf-lint: allow alloc once a connect
	# A client must speak whatever the server listens on; WebSocket is the only
	# choice that works from a browser and also works natively.
	ws.require_web_clients = true

	if _tls_first(address):
		_trying_first = true
		last_error = null
		var secure: GSResult = await _connect_with(
			ws, "wss://" + address.strip_edges(), minf(ws.connect_timeout_sec, tls_connect_timeout_sec), gen  # perf-lint: allow string_build once a connect
		)
		if gen != _connect_gen:
			return secure
		_trying_first = false
		if secure.ok:
			return secure
		GSLog.info(CHANNEL, "TLS did not answer; trying plain WebSocket", {"address": address})  # perf-lint: allow alloc once a connect
		last_error = null
		_set_phase(Phase.CONNECTING, "Connecting…")
		ws = GSTransportAuto.new()  # perf-lint: allow alloc once a connect
		ws.require_web_clients = true

	return await _connect_with(ws, address, ws.connect_timeout_sec, gen)


## Whether a WebSocket join to [param address] tries [code]wss://[/code] before [code]ws://[/code].
## A public server's WebSocket port is behind TLS, so plain ws:// is answered "400 plain HTTP request"; a wrong guess costs [member tls_connect_timeout_sec].
## Only a bare host:port on native, never loopback or private (a LAN server is plain ws); an explicit scheme is obeyed.
func _tls_first(address: String) -> bool:
	if GSPlatform.is_web():
		return false
	var parts := GSTransport.normalise_address(address, 0)
	if str(parts["scheme"]) != "" or int(parts["port"]) <= 0:
		return false
	return not _is_local_host(str(parts["host"]))


static func _is_local_host(host: String) -> bool:
	var h := host.to_lower().trim_prefix("[").trim_suffix("]")
	if h == "" or h == "localhost" or h.ends_with(".local") or h.ends_with(".localhost"):
		return true
	# IPv6 literals only: a hostname may begin with "fc" or "fd" too.
	if h.contains(":"):
		return h == "::1" or h.begins_with("fe80:") or h.begins_with("fc") or h.begins_with("fd")
	if not h.is_valid_ip_address():
		return false
	var o := h.split(".")
	if o.size() != 4:
		return false
	var a := int(o[0])
	var b := int(o[1])
	return a == 127 or a == 10 or (a == 192 and b == 168) or (a == 172 and b >= 16 and b <= 31) \
		or (a == 169 and b == 254) or (a == 100 and b >= 64 and b <= 127)


## The ENet address to try first, or "" to go straight to WebSocket.
func _udp_target(address: String) -> String:
	if transport_preference == "ws" or _secure_rejoin:
		return ""
	if GSPlatform.is_web() or not GSPlatform.has_udp() \
			or not ClassDB.class_exists("ENetMultiplayerPeer"):
		return ""
	if udp_address.strip_edges() != "":
		return udp_address.strip_edges()

	var parts := GSTransport.normalise_address(address, 0)
	var scheme := str(parts["scheme"])
	if scheme == "udp" or scheme == "enet":
		parts["scheme"] = ""
		return GSTransport.format_address(parts, false)
	if scheme != "" or str(parts["path"]) != "" or int(parts["port"]) <= 0:
		return ""
	return GSTransport.format_address(parts, false)


## The meter's hold of reliables for a silent peer is the server's: with a client holding too, neither hears the other again.
# hot-script: rules once per connect
func _client_meter(peer: MultiplayerPeer) -> MultiplayerPeer:
	var metered := GSMeteredPeer.wrap(peer)
	metered.set(&"hold_silent", false)  # perf-lint: allow dynamic_call native property, once per connect
	return metered


func _connect_with(t: GSTransport, address: String, timeout_sec: float, gen: int) -> GSResult:
	var created := t.create_client(address)
	if not created.ok:
		if _trying_first:
			return GSResult.failure(created.error)
		return _fail(created.error)

	# Behind a meter, so a client can draw what its connection is doing (net_stat) on
	# either transport: WebSocket keeps no counts of its own, and a browser is a
	# WebSocket client. Invisible to SceneMultiplayer; see GSMeteredPeer.
	multiplayer.multiplayer_peer = _client_meter(created.value)

	if not multiplayer.connected_to_server.is_connected(_on_connected):
		multiplayer.connected_to_server.connect(_on_connected)
		multiplayer.connection_failed.connect(_on_connection_failed)
		multiplayer.server_disconnected.connect(_on_server_disconnected)

	var used := "enet" if t.scheme() == "udp" else "websocket"
	# Set here, not once the loop below sees the connect: the server's challenge can
	# arrive in the same frame as the connect, and the credential check reads this.
	transport_used = used
	GSLog.info(CHANNEL, "connecting", {"address": address, "transport": used})

	# The transport reports success or failure through signals rather than a return
	# value, so the connect is awaited with a timeout rather than checked.
	var deadline := Time.get_ticks_msec() + int(timeout_sec * 1000.0)

	while Time.get_ticks_msec() < deadline:
		if gen != _connect_gen:
			return _replaced_result()
		if _connected:
			GSLog.info(CHANNEL, "connected", {"transport": used})
			return GSResult.success(true)
		if phase == Phase.FAILED or (_trying_first and last_error != null):
			if _trying_first:
				multiplayer.multiplayer_peer.close()
				multiplayer.multiplayer_peer = null
			return GSResult.failure(
				last_error if last_error != null
				else GSError.make(GSError.CODE_NETWORK, "Could not connect.")
			)
		await get_tree().process_frame

	if gen != _connect_gen:
		return _replaced_result()

	if _trying_first:
		multiplayer.multiplayer_peer.close()
		multiplayer.multiplayer_peer = null
		return GSResult.fail(GSError.CODE_TIMEOUT, "UDP did not answer.", address)

	multiplayer.multiplayer_peer = null
	return _fail(GSError.make(
		GSError.CODE_TIMEOUT,
		"The server did not respond.",
		address
	))


## What an attempt returns once a disconnect or another connect replaced it. The peer is no longer its own to close.
func _replaced_result() -> GSResult:
	if phase == Phase.FAILED and last_error != null:
		return GSResult.failure(last_error)
	return GSResult.fail(GSError.CODE_CANCELLED, "The connection attempt was cancelled.")


func disconnect_from_server(reason: String = "") -> void:
	_load_gen += 1
	_connect_gen += 1
	_connecting = false
	_trying_first = false
	if multiplayer.multiplayer_peer != null:
		multiplayer.multiplayer_peer.close()
		multiplayer.multiplayer_peer = null

	_connected = false
	_heartbeat.stop()
	_reset_scoreboard_state()
	_drop_adopted_content_bases()

	if _signon_watchdog != null:
		_signon_watchdog.stop()
	_unload_scene()

	# A failure survives the disconnect that reports it: every legible refusal is _fail() then a disconnect,
	# and an unconditional IDLE here wiped FAILED a frame later, so a watcher of the phase saw a blank idle screen.
	# A later connect_to_server sets CONNECTING first, so a lingering FAILED cannot pass for a new attempt.
	if phase != Phase.FAILED:
		_set_phase(Phase.IDLE, "")

	if reason != "":
		_reason_reported = true
		disconnected.emit(reason)


func _on_connected() -> void:
	_connected = true
	_set_phase(Phase.AUTHENTICATING, "Signing in…")
	GSLog.info(CHANNEL, "transport connected")

	# The socket is open, so every remaining failure is a protocol failure. Nothing else
	# in this client is watching for one.
	if _signon_watchdog != null:
		_signon_watchdog.start(signon_timeout_sec)


func _on_connection_failed() -> void:
	# A failed first attempt (UDP, or TLS) is not the join failing: the fallback is tried
	# next, and an ERROR line and a FAILED phase for it would be a lie the player sees.
	if _trying_first:
		last_error = GSError.make(GSError.CODE_NETWORK, "The first connect attempt failed.")
		return
	_fail(GSError.make(
		GSError.CODE_NETWORK,
		"Could not reach the server.",
		"the address may be wrong, or the server may be using a different transport"
	))


## The server accepted a socket and then never said anything.
## Most often a server built against a different addon version (the @rpc sets differ, so Godot never confirms the path); other causes look the same, so the message says "probably".
## The message names the fix a player can act on; the detail names the operator's.
func _on_signon_timeout() -> void:
	if phase != Phase.AUTHENTICATING:
		return

	GSLog.error(CHANNEL, "the server never sent a challenge", {
		"host": server_hostname,
		"seconds": signon_timeout_sec,
		"client_signon": GSSignon.revision([load("res://addons/gs_server/client/gs_client_link.gd")]),  # GSClientLink, loaded: this file is one of its bases
	})

	var err := GSError.make(
		GSError.CODE_TIMEOUT,
		"This server accepted the connection and then said nothing.",
		"it is probably built against a different version of the game -- this client's "
		+ "signon revision is %s; try an older build, or ask the operator which one "
		% GSSignon.revision([load("res://addons/gs_server/client/gs_client_link.gd")])
		+ "this server was built with"
	)

	_fail(err)
	disconnect_from_server(err.message)


## The transport reported that the connection is gone.
## Shares the teardown with [method disconnect_from_server]: both endings must leave the same state, or a closed peer stays assigned.
## Clearing the peer from inside the poll that reported the drop is supported by [MultiplayerAPI].
func _on_server_disconnected() -> void:
	GSLog.info(CHANNEL, "server closed the connection")
	# No reason, so it does not emit; this function owns the reason it reports.
	disconnect_from_server()
	# The server's own notice ("banned", "wrong build") arrives before the socket closes behind it; the generic
	# sentence would replace the reason a player should read, so it is only the answer when nothing else was said.
	if not _reason_reported:
		_reason_reported = true
		disconnected.emit("Connection to the server was lost.")


## Content addresses this server added; they leave with the connection.
var _adopted_bases := PackedStringArray()


# hot-script: rules once per connect or disconnect
func _drop_adopted_content_bases() -> void:
	if _adopted_bases.is_empty():
		return
	var cloud := GSRegistry.get_service(cloud_service)
	if cloud != null and cloud.get("http_base_urls") is PackedStringArray:  # perf-lint: allow dynamic_call once per connect
		var bases: PackedStringArray = cloud.get("http_base_urls")  # perf-lint: allow dynamic_call once per connect
		var kept := Array(bases).filter(func(url: String) -> bool: return not _adopted_bases.has(url))  # perf-lint: allow alloc once per connect
		var left := PackedStringArray(kept)  # perf-lint: allow alloc once per connect
		cloud.set("http_base_urls", left)  # perf-lint: allow dynamic_call once per connect
	_adopted_bases.clear()
