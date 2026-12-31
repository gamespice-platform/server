@tool
extends "res://addons/gs_server/client/gs_client_link_signon.gd"

## Page visibility, scoreboard, replicated cvars, chat and notices of [GSClientLink].


## Subscribes to the browser's visibility events. No-op off-web.
## Not gated on [member background_keepalive] because a host can change it at runtime; the flag is checked where acted on.
## [signal page_visibility_changed] is about the page, so a game can pause or mute on a tab switch either way.
func _watch_page_visibility() -> void:
	# Keyed by instance rather than by class: two links in one process would
	# otherwise root their listeners under the same name, and the second would
	# silently replace the first.
	var key := "gs_client_link_visibility_%d" % get_instance_id()
	if GSWeb.watch_visibility(
		key, func(visible: bool) -> void: _on_page_visibility(visible)
	):
		_visibility_key = key


func _on_page_visibility(visible: bool) -> void:
	page_visibility_changed.emit(visible)

	if not background_keepalive or not _connected:
		return

	GSLog.debug(
		CHANNEL,
		"page visibility changed",
		{"visible": visible, "grace": background_grace_sec}
	)

	send_kind(GSEnvelope.VISIBILITY, {"visible": visible, "grace": background_grace_sec})

	if visible:
		# Coming back, the heartbeat timer resumes, but its next tick may be far off while the server
		# counts silence from the whole hidden time. Say something now rather than spend the nearly gone budget.
		_send_heartbeat()

	_flush_peer()


## Pushes what [code]rpc_id[/code] queued out of the socket without waiting for a frame.
## visibilitychange arrives as a JS-to-wasm call as the browser stops requestAnimationFrame, so the poll that would send it may never run again;
## an announcement that never leaves costs the player the slot it asked to keep.
func _flush_peer() -> void:
	var peer := multiplayer.multiplayer_peer
	if peer == null:
		return
	if peer.get_connection_status() != MultiplayerPeer.CONNECTION_CONNECTED:
		return
	peer.poll()


## Tells the server this client's scoreboard opened or closed. While it is open the server
## sends the roster twice a second; closed, nothing — a board nobody holds costs nothing.
## False when it was not sent (not connected, or a server that predates the kind).
func want_scoreboard(open: bool) -> bool:
	_scoreboard_held = open
	if not _connected:
		return false
	return send_kind(GSEnvelope.SCOREBOARD_WANT, {"open": open, "paged": true})


## Asks for ONE board, leaving a held board held; a client's block list (GameSpice Chat's `sm`) uses it to learn who is here.
## The held state goes along, so a server that predates `once` reads "no change" instead of a close. False when not sent.
func request_scoreboard() -> bool:
	if not _connected:
		return false
	return send_kind(GSEnvelope.SCOREBOARD_WANT, {"open": _scoreboard_held, "once": true, "paged": true})


## The server's value of a replicated cvar, or [param fallback] when it has not said one.
func replicated_cvar(cvar_name: String, fallback: String = "") -> String:
	return String(replicated_cvars.get(cvar_name, fallback))


func _log_cvar_limits(skipped: PackedStringArray) -> void:
	GSLog.warn(CHANNEL, "replicated cvars skipped past a limit (0 = unlimited)",
		{"skipped": skipped.size(), "first": Array(skipped.slice(0, 8))})


## Sends a chat message, or a chat command when it starts with a prefix.
func send_chat(text: String, team_only: bool = false) -> void:
	if not _connected or _chat == null:
		return
	_chat.send(text, team_only)


## Creates the child that mirrors the server's chat node.
## Named to match [GSServer]'s [code]chat_ref[/code] default, because the name is the routing.
func _ensure_chat() -> void:
	if _chat != null and is_instance_valid(_chat):
		return

	_chat = GSClientChat.new()
	_chat.name = "Chat"
	_chat.link = self
	add_child(_chat)


## The server's HUD line, countdown or cue. See [signal notice_received].
## Decoded through [method GSNotice.from_wire], which defaults and bounds every field, since a server one build off may send an unknown shape;
## a payload that decodes to nothing is dropped here rather than handed to a HUD.
func _on_notice(_peer_id: int, payload: Dictionary) -> void:
	var notice := GSNotice.from_wire(payload)

	if notice.is_empty():
		return

	last_notice = notice
	GSLog.debug(CHANNEL, "notice", notice.describe())
	notice_received.emit(notice)


## The server explaining why it is about to close the connection.
## Sent before the socket closes: the only way a player learns they were banned rather than disconnected.
## A protocol-mismatch refusal carries its code and detail, so a shell can tell "this build cannot play here" from a kick.
func _on_disconnect_notice(_peer_id: int, payload: Dictionary) -> void:
	var reason := GSEnvelope.text(payload, "reason")
	var code := GSEnvelope.text(payload, "code", GSError.CODE_FORBIDDEN)
	GSLog.info(CHANNEL, "disconnected by server", {"reason": reason, "code": code})
	last_error = GSError.make(code, reason, GSEnvelope.text(payload, "detail"))
	_set_phase(Phase.FAILED, reason)
	_reason_reported = true
	disconnected.emit(reason)
