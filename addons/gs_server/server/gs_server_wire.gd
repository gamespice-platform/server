@tool
extends "res://addons/gs_server/server/gs_server_runtime.gd"

## Sending to clients: kinds, notices, the scoreboard and replicated cvars of [GSServer].

## The kinds this server knows, and what each client it has heard from knows (see [GSEnvelope]).
## A game or module adds a kind here, never an [code]@rpc[/code]: a seventh RPC moves the signon
## revision and locks out every older client.
var envelope: GSEnvelope = _make_envelope()
## [method _warn_scoreboard_cut] rate limit, per cvar: last warning (msec) and cuts since.
var _sb_cut_warned_ms: Dictionary = {}
var _sb_cut_skipped: Dictionary = {}


## Built by [GSServer], which owns the handlers.
func _make_envelope() -> GSEnvelope:
	return GSEnvelope.new()


## Sends a kind to one client. False when not sent: no peer, or a client that does not know the
## kind, which is what an older client looks like. The only way GameSpice Server reaches a client;
## see [GSEnvelope]. Implemented by [GSServer], which declares the RPCs it rides on.
func send_kind(
	_peer_id: int,
	_kind: StringName,
	_payload: Dictionary = {},
	_lane: GSEnvelope.Lane = GSEnvelope.Lane.CONTROL
) -> bool:
	return false


func _watch_replicated_cvars() -> void:
	if console == null:
		return
	if not console.cvar_changed.is_connected(_on_replicated_cvar_changed):
		console.cvar_changed.connect(_on_replicated_cvar_changed)
	if not console.cvar_registered.is_connected(_on_replicated_cvar_registered):
		console.cvar_registered.connect(_on_replicated_cvar_registered)


## Sends [param session] every replicated cvar. False when it was not sent (no peer, or a
## client that does not know the kind).
func _send_replicated_cvars(session: GSClientSession) -> bool:
	if console == null or session == null:
		return false
	return send_kind(session.peer_id, GSEnvelope.CVARS, {
		"values": console.replicated_values(),
		"full": true,
	})


func _on_replicated_cvar_changed(c: GSConVar, _old_value: String) -> void:
	_broadcast_replicated_cvar(c)


func _on_replicated_cvar_registered(c: GSConVar) -> void:
	_broadcast_replicated_cvar(c)


func _broadcast_replicated_cvar(c: GSConVar) -> void:
	if not GSConsole.is_replicated(c):
		return

	var payload := {"values": {c.name: c.get_string()}, "full": false}
	var sent := 0

	for session in sessions():
		if session.state != GSClientSession.State.LOADING and not session.is_playing():
			continue
		if send_kind(session.peer_id, GSEnvelope.CVARS, payload):
			sent += 1

	GSLog.debug(CHANNEL, "replicated cvar sent", {"cvar": c.name, "value": c.get_string(), "clients": sent})


## A client's scoreboard opened or closed. Open is answered at once, then every
## [member scoreboard_interval_sec] until it closes.
func _on_scoreboard_want(peer_id: int, payload: Dictionary) -> void:
	var session: GSClientSession = _sessions.get(peer_id)
	if session == null:
		return
	# A client that reassembles pages says so; one that does not gets the single trimmed board.
	if payload.has("paged"):
		session.scoreboard_paged = GSEnvelope.flag(payload, "paged", false)
	# `once`: one board now, held state untouched, so a client's periodic block-list roster
	# request does not close a board the player holds open.
	if GSEnvelope.flag(payload, "once", false):
		_send_scoreboard(session)
		return
	session.wants_scoreboard = GSEnvelope.flag(payload, "open", false)
	if session.wants_scoreboard:
		_send_scoreboard(session)


func _send_scoreboards() -> void:
	_broadcast_boards()


## Numbers every scoreboard sent, so a client can tell an old one from a new one.
var _scoreboard_seq: int = 0


func _send_scoreboard(session: GSClientSession, bump: bool = true) -> void:
	# `seq`: unreliable over ENet is unordered, so the client drops a board older than the one it
	# holds.
	if bump:
		_scoreboard_seq += 1
	if session.scoreboard_paged:
		_send_scoreboard_pages(session)
		return
	var snap := scoreboard_snapshot(session)
	snap["seq"] = _scoreboard_seq
	var _sent := send_kind(session.peer_id, GSEnvelope.SCOREBOARD, snap, GSEnvelope.Lane.UNRELIABLE)


## Wire version of a paged board: `v`, `seq`, `page`, `pages`; page 0 also carries the header keys.
const SCOREBOARD_WIRE_VERSION := 2


## The board as pages that each fit one datagram, so no lost fragment can drop the whole board.
## Pages are unreliable: the client keeps the last copy of a page that did not arrive.
func _send_scoreboard_pages(session: GSClientSession) -> void:
	var pages := scoreboard_pages(session, _scoreboard_seq)
	for page in pages:
		var _sent := send_kind(session.peer_id, GSEnvelope.SCOREBOARD, page, GSEnvelope.Lane.UNRELIABLE)


## [method scoreboard_snapshot] split into payloads of at most [code]sv_scoreboard_page_bytes[/code]
## (a single row bigger than that still gets a page of its own). Built once per [param seq] and
## shared by every viewer; only page 0's `you` differs.
func scoreboard_pages(for_session: GSClientSession, seq: int) -> Array[Dictionary]:
	return _board_pages(for_session, seq)


var _sb_cache_key: Array = []
var _sb_cache: Array[Dictionary] = []
## Names this server run, so a client can tell a restarted server's seq 1 from a stale one.
var _sb_epoch: int = 0


## Where [method player_key]'s salt is kept. A server's own file: the salt is what stops a
## key meaning anything on another server, so it is never configured, logged or sent.
var player_key_salt_path: String = "user://cfg/player_key.salt"

var _player_key_salt: String = ""


## A player's key for a CLIENT's block list: stable for one account on this server, meaningless
## elsewhere. A digest salted with a per-server secret, not the uid (which would let anyone follow
## a person between servers). Empty without an identity (a bot): the client matches by name.
func player_key(session: GSClientSession) -> String:
	if session == null or session.local:
		return ""
	var uid := session.uid()
	if uid == "":
		return ""
	return GSHash.sha256_text("%s|%s" % [_key_salt(), uid]).substr(0, 20)


func _key_salt() -> String:
	if _player_key_salt != "":
		return _player_key_salt
	if FileAccess.file_exists(player_key_salt_path):
		var read := FileAccess.get_file_as_string(player_key_salt_path).strip_edges()
		if read.length() >= 16:
			_player_key_salt = read
			return _player_key_salt
	_player_key_salt = GSHash.random_hex(16)
	var _made := DirAccess.make_dir_recursive_absolute(player_key_salt_path.get_base_dir())
	var file := FileAccess.open(player_key_salt_path, FileAccess.WRITE)
	if file == null:
		# Kept for this process: keys stay stable until a restart, which only costs a
		# client's mutes falling back to matching by name.
		GSLog.warn(CHANNEL, "could not keep the player key salt; keys change on restart", {
			"path": player_key_salt_path, "error": error_string(FileAccess.get_open_error()),
		})
		return _player_key_salt
	file.store_string(_player_key_salt)
	file.close()
	return _player_key_salt


## What a held scoreboard shows: `server`, `you`, `players` (plus [member scoreboard_fields]
## columns) and whatever [member scoreboard_extra] returns. Sent unreliable, only to a client
## holding its board open; the server has numbers (everyone's ping, join time) a client does not.
func scoreboard_snapshot(for_session: GSClientSession = null, trim: bool = true) -> Dictionary:
	return _board_snapshot(for_session, trim)


## Unreliable ENet fragments anything over the MTU and one lost fragment drops the whole board, so
## a single-message send stays near [code]sv_scoreboard_max_bytes[/code]; paged clients never hit it.
const SCOREBOARD_MAX_BYTES := 16384

## Default bytes of one scoreboard page: under the 1392 B datagram, leaving room for the envelope.
const SCOREBOARD_PAGE_BYTES := 1100

## Hard ceiling of a page: the 1392 B datagram less the envelope.
const SCOREBOARD_PAGE_MAX := 1300


## [code]sv_scoreboard_max_rows[/code]; 0 = unlimited.
func scoreboard_max_rows() -> int:
	return console.get_int("sv_scoreboard_max_rows", SCOREBOARD_MAX_ROWS) if console != null else SCOREBOARD_MAX_ROWS


## A board that left players out says so, at most every 10 s per cvar (it is built twice a second).
func _warn_scoreboard_cut(cvar_name: String, detail: Dictionary) -> void:
	var now_ms := Time.get_ticks_msec()
	var last: int = _sb_cut_warned_ms.get(cvar_name, -1)
	var skipped: int = _sb_cut_skipped.get(cvar_name, 0)
	if last >= 0 and now_ms - last < 10000:
		_sb_cut_skipped[cvar_name] = skipped + 1
		return
	_sb_cut_warned_ms[cvar_name] = now_ms
	_sb_cut_skipped[cvar_name] = 0
	detail["cut_since_last_warning"] = skipped
	GSLog.warn(CHANNEL, "scoreboard left players out; raise %s (0 = unlimited)" % cvar_name, detail)


## A client announcing that its page went into, or came back from, the background. Reliable,
## because a lost announcement costs the player their slot. The requested grace is clamped to
## [code]sv_background_grace[/code]; 0 asks for the maximum.
func _on_visibility(peer_id: int, payload: Dictionary) -> void:
	var session: GSClientSession = _sessions.get(peer_id)
	if session == null:
		return

	session.touch()
	set_session_background(
		session,
		not GSEnvelope.flag(payload, "visible", true),
		GSEnvelope.number(payload, "grace", 0.0)
	)


## Records that a session has gone into, or come back from, the background.
## Split from the RPC so the clamp is reachable without a peer. A server whose maximum is 0
## grants nothing and leaves the session unflagged, so `status` shows no `B` for it.
func set_session_background(
	session: GSClientSession,
	backgrounded: bool,
	requested_grace_sec: float = 0.0
) -> void:
	if session == null:
		return

	var cap := (
		_cv_background_grace.get_float() if _cv_background_grace != null else 0.0
	)

	if not backgrounded or cap <= 0.0:
		session.backgrounded = false
		session.background_grace_sec = 0.0
		return

	session.backgrounded = true
	session.background_grace_sec = (
		clampf(requested_grace_sec, 0.0, cap) if requested_grace_sec > 0.0 else cap
	)


## How long this session may say nothing before it is dropped: `sv_timeout`, or longer after a
## granted background announcement ([method set_session_background]).
func silence_budget(session: GSClientSession) -> float:
	var budget := _cv_timeout.get_float() if _cv_timeout != null else 0.0
	if session != null and session.backgrounded:
		budget = maxf(budget, session.background_grace_sec)
	return budget




## Sends a system message to every playing client.
func broadcast_message(text: String) -> void:
	if chat != null:
		chat.broadcast_system(text)


## Puts a [GSNotice] on every playing client's HUD. Returns how many it reached.
## Playing clients only, like [method broadcast_message]; a host resends a still-true line from
## [signal client_spawned] for late joiners.
func broadcast_notice(notice: GSNotice) -> int:
	if notice == null or notice.is_empty():
		return 0

	var payload := notice.to_wire()
	var sent := 0

	for session in playing_sessions():
		if _put_notice(session, payload):
			sent += 1

	GSLog.debug(CHANNEL, "notice", {
		"cue": String(notice.cue),
		"topic": String(notice.topic),
		"seconds": notice.seconds,
		"text": notice.text,
		"recipients": sent,
	})

	notice_sent.emit(notice, sent)
	return sent


## Puts a [GSNotice] on one client's HUD. False when it could not be sent.
func send_notice(session: GSClientSession, notice: GSNotice) -> bool:
	if notice == null or notice.is_empty() or session == null or not session.is_playing():
		return false

	var ok := _put_notice(session, notice.to_wire())

	if ok:
		notice_sent.emit(notice, 1)

	return ok


## Sends the payload if the peer list still has this session, and says whether it did. The peer
## list is asked, not the session state: an rpc_id to a departed peer prints an engine error
## each time. An adopted session has no peer.
func _put_notice(session: GSClientSession, payload: Dictionary) -> bool:
	if session == null or session.local or not session.is_active():
		return false

	if multiplayer == null or multiplayer.multiplayer_peer == null:
		return false

	if session.peer_id <= 0 or not Array(multiplayer.get_peers()).has(session.peer_id):
		return false

	# False for a client that does not know notices -- an older one. Not an error: it
	# keeps its game and loses the HUD line.
	return send_kind(session.peer_id, GSEnvelope.NOTICE, payload, GSEnvelope.Lane.EVENT)


## Sends a message to clients holding a permission flag; decided server-side (admin chat).
func broadcast_to_permission(flag: String, text: String) -> void:
	if chat == null:
		return
	for session in playing_sessions():
		if session.has_permission(flag):
			chat.send_system_to(session, text)
