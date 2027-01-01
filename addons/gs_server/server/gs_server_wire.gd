@tool
extends "res://addons/gs_server/server/gs_server_runtime.gd"

## Sending to clients: kinds, notices, the scoreboard and replicated cvars of [GSServer].

## The kinds this server knows, and what each client it has heard from knows (see [GSEnvelope]).
## A game or module adds a kind here, never an [code]@rpc[/code]: a seventh RPC moves the signon
## revision and locks out every older client.
var envelope: GSEnvelope = _make_envelope()
## Rate limit of the "scoreboard left players out" warning (gs-sim), per cvar: last warning (msec) and cuts since.
var _sb_cut_warned_ms: Dictionary = {}
var _sb_cut_skipped: Dictionary = {}


## Built by [GSServer], which owns the handlers.
func _make_envelope() -> GSEnvelope:
	return GSEnvelope.new()


func _watch_replicated_cvars() -> void:
	if console == null:
		return
	if not console.cvar_changed.is_connected(_on_replicated_cvar_changed):
		console.cvar_changed.connect(_on_replicated_cvar_changed)
	if not console.cvar_registered.is_connected(_on_replicated_cvar_registered):
		console.cvar_registered.connect(_on_replicated_cvar_registered)


# hot-script: rules runs on sign-on, a command, a notice or a log line. Per-tick work here: WRITE IT IN RUST.
func _log_replication(name: String, value: String, sent: int) -> void:
	GSLog.debug(CHANNEL, "replicated cvar sent", {"cvar": name, "value": value, "clients": sent})


# hot-script: rules runs on sign-on, a command, a notice or a log line. Per-tick work here: WRITE IT IN RUST.
func _log_notice(notice: GSNotice, sent: int) -> void:
	GSLog.debug(CHANNEL, "notice", {
		"cue": String(notice.cue),
		"topic": String(notice.topic),
		"seconds": notice.seconds,
		"text": notice.text,
		"recipients": sent,
	})


func _send_scoreboards() -> void:
	_broadcast_boards()


## Numbers every scoreboard sent, so a client can tell an old one from a new one.
var _scoreboard_seq: int = 0


## Wire version of a paged board: `v`, `seq`, `page`, `pages`; page 0 also carries the header keys.
const SCOREBOARD_WIRE_VERSION := 2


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
	return _board_key(session)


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
	return _board_max_rows()


## How long this session may say nothing before it is dropped: `sv_timeout`, or longer after a
## granted background announcement ([method set_session_background]).
func silence_budget(session: GSClientSession) -> float:
	return _silence_sec(session)


## Sends a system message to every playing client.
func broadcast_message(text: String) -> void:
	if chat != null:
		chat.broadcast_system(text)


## Sends a message to clients holding a permission flag; decided server-side (admin chat).
func broadcast_to_permission(flag: String, text: String) -> void:
	if chat == null:
		return
	for session in playing_sessions():
		if session.has_permission(flag):
			chat.send_system_to(session, text)
