@tool
class_name GSRconServer
extends GSSimServerFrameNode

## Remote console speaking the classic RCON protocol (and WebSocket for browser panels).
## A remote shell: no password means no listener, constant-time compare, per-address lockout,
## allow-list before the password, plaintext wire.

const CHANNEL := "rcon"
const SERVICE := &"gs_rcon_server"

## gs-sim looks at the sockets every frame and calls the methods below only when one has something to do.

## RCON packet types.
const TYPE_RESPONSE := 0
const TYPE_AUTH_RESPONSE := 2
const TYPE_EXECCOMMAND := 2
const TYPE_AUTH := 3

## Default for cvar [code]sv_rcon_max_packet_bytes[/code]. The protocol's limit is 4096; anything
## larger is not a real command. 0 = unlimited (a hostile client can then make the server buffer
## without bound).
const MAX_PACKET_BYTES := 4096

## Default for cvar [code]sv_rcon_max_response_bytes[/code]. Largest response body in one packet;
## longer output is split at line boundaries, since clients handle multi-packet responses
## inconsistently. 0 = never split.
const MAX_RESPONSE_BYTES := 3500

## Default for cvar [code]sv_rcon_max_unauthed[/code]: sockets one address may hold open without
## the password. 0 = unlimited.
const MAX_UNAUTHED_PER_ADDRESS := 8

const Outbox := preload("res://addons/gs_server/rcon/gs_rcon_outbox.gd")

signal authenticated(address: String)
signal auth_failed(address: String, attempts: int)
signal command_received(address: String, command: String)

var server: Node = null  # a GSServer, held as Node so this file and gs_server.gd do not keep each other's parsers alive

var _tcp: TCPServer = null
var _ws: TCPServer = null

## Connected sessions: each is a dictionary of state per socket.
var _clients: Array[Dictionary] = []

## address -> failure count
var _failures: Dictionary = {}

## One WARN per address per [constant REFUSAL_LOG_SEC]. An internet-wide scanner dials the
## RCON port a handful of times in a row; a line per attempt buries the console, and the
## count of the ones left out is on the next line instead.
const REFUSAL_LOG_SEC := 300.0
var _refusal_log := GSRateLimiter.new(1.0 / REFUSAL_LOG_SEC, 1.0)
## address -> refusals not logged since that address's last WARN
var _refusals_quiet: Dictionary = {}

## address -> unix seconds when the lockout lifts
var _lockouts: Dictionary = {}

var _limiter: GSRateLimiter = null
var _next_client_id: int = 1


func setup(p_server: Node) -> void:
	server = p_server
	GSRegistry.register(SERVICE, self)

	if server.config.rcon_password == "":
		GSLog.info(CHANNEL, "RCON disabled (no password)")
		return

	# Commands per address per minute. Generous for a human, and enough to stop a
	# script from using RCON to make the server do work.
	_limiter = GSRateLimiter.new(2.0, 20.0)

	var started := _start()
	if not started.ok:
		GSLog.error(
			CHANNEL,
			"could not start RCON",
			{"detail": started.error.message}
		)
		return

	set_process(true)


func _exit_tree() -> void:
	_close_all()
	GSRegistry.unregister_instance(SERVICE, self)


func _start() -> GSResult:
	if not GSPlatform.can_listen():
		return GSResult.fail(
			GSError.CODE_UNSUPPORTED,
			"This platform cannot listen for connections."
		)

	var port: int = server.config.effective_rcon_port()

	_tcp = TCPServer.new()
	var err: Error = _tcp.listen(port, server.config.bind_address)
	if err != OK:
		return GSResult.failure(
			GSError.from_engine(err, "listening for RCON on port %d" % port)
		)

	GSLog.info(
		CHANNEL,
		"RCON listening",
		{
			"port": port,
			"allow_list": Array(server.config.rcon_allowed_addresses)
				if not server.config.rcon_allowed_addresses.is_empty() else "any",
		}
	)

	if server.config.rcon_websocket:
		var ws_port: int = server.config.effective_rcon_websocket_port()
		_ws = TCPServer.new()
		var ws_err: Error = _ws.listen(ws_port, server.config.bind_address)
		if ws_err != OK:
			GSLog.warn(
				CHANNEL,
				"could not open the RCON WebSocket port",
				{"port": ws_port, "detail": error_string(ws_err)}
			)
			_ws = null
		else:
			GSLog.info(CHANNEL, "RCON WebSocket listening", {"port": ws_port})

	return GSResult.success(port)


func is_listening() -> bool:
	return _tcp != null



## Logs a refusal as a WARN the first time per window for [param address], and counts the
## rest to be reported with the next one.
func _log_refusal(address: String, what: String) -> void:
	# Both tables are bounded by the addresses refused inside the window: the limiter drops
	# a refilled bucket on its own sweep, and the counts of an address it dropped go too.
	for known: String in _refusals_quiet.keys():
		if not _refusal_log.is_tracked(known):
			_refusals_quiet.erase(known)
	if _refusal_log.allow(address):
		var quiet := int(_refusals_quiet.get(address, 0))
		_refusals_quiet.erase(address)
		var fields := {"from": address}
		if quiet > 0:
			fields["also_refused"] = quiet
		GSLog.warn(CHANNEL, what, fields)
	else:
		_refusals_quiet[address] = int(_refusals_quiet.get(address, 0)) + 1



func _rcon_log(level: String, message: String, fields: Dictionary) -> void:
	if level == "warn":
		GSLog.warn(CHANNEL, message, fields)
	else:
		GSLog.debug(CHANNEL, message, fields)


func _handle_auth(
	client: Dictionary,
	packet_id: int,
	password: String
) -> void:
	var address := str(client["address"])

	if _is_locked_out(address):
		_send_packet(client, -1, TYPE_AUTH_RESPONSE, "")
		return

	var expected: String = server.config.rcon_password

	# Constant time: comparing with == leaks how many leading characters matched,
	# which turns guessing a password into guessing it one character at a time.
	var ok := GSHash.constant_time_equal(
		password.to_utf8_buffer(), expected.to_utf8_buffer()
	)

	if not ok:
		var attempts := int(_failures.get(address, 0)) + 1
		_failures[address] = attempts

		GSLog.warn(
			CHANNEL,
			"RCON authentication failed",
			{"from": address, "attempts": attempts}
		)

		auth_failed.emit(address, attempts)

		if server.audit != null:
			server.audit.record(
				"rcon_auth_failed", address, "", {"attempts": attempts}
			)

		if attempts >= server.config.rcon_max_failures:
			_lockouts[address] = int(Time.get_unix_time_from_system()) + int(
				server.config.rcon_lockout_sec
			)
			GSLog.warn(
				CHANNEL,
				"RCON address locked out",
				{
					"from": address,
					"seconds": int(server.config.rcon_lockout_sec),
				}
			)

		# The protocol sends an empty response then an auth response with id -1 on
		# failure. Real clients depend on both.
		if not bool(client["is_websocket"]):
			_send_packet(client, packet_id, TYPE_RESPONSE, "")
		_send_packet(client, -1, TYPE_AUTH_RESPONSE, "")
		return

	client["authed"] = true
	_failures.erase(address)

	GSLog.info(CHANNEL, "RCON authenticated", {"from": address})
	authenticated.emit(address)

	if server.audit != null:
		server.audit.record("rcon_auth", address, "", {})

	if not bool(client["is_websocket"]):
		_send_packet(client, packet_id, TYPE_RESPONSE, "")
	_send_packet(client, packet_id, TYPE_AUTH_RESPONSE, "")


func _execute(
	client: Dictionary,
	packet_id: int,
	command_line: String
) -> void:
	var address := str(client["address"])

	if not _limiter.allow(address):
		_send_response(client, packet_id, "Rate limited. Slow down.")
		return

	var trimmed := command_line.strip_edges()
	if trimmed == "":
		_send_response(client, packet_id, "")
		return

	GSLog.info(CHANNEL, "rcon command", {"from": address, "cmd": trimmed})
	command_received.emit(address, trimmed)

	var lines := PackedStringArray()

	var ctx := GSCmdContext.new()
	ctx.source = GSCmdContext.Source.RCON
	ctx.address = address
	# An authenticated RCON session holds the RCON flag and everything else the
	# password implies. Whoever has the password can already do anything the
	# console can, so pretending to a finer granularity here would be theatre.
	ctx.permissions = PackedStringArray([GSAdminFlags.ROOT])
	ctx.immunity = GSAdminFlags.root_immunity()
	ctx.reply_sink = func(line: String) -> void: lines.append(line)

	server.console.execute(trimmed, ctx)

	# `changelevel` and `ban` reply after an await; the one response waits for them.
	if ctx.pending.count > 0:
		await ctx.pending.settled
		if not _clients.has(client):
			return

	_send_response(client, packet_id, "\n".join(lines))


## Sends a response, split into packets at line boundaries if long, so a client that does
## not concatenate still gets whole lines.
func _send_response(
	client: Dictionary,
	packet_id: int,
	text: String
) -> void:
	# Bytes, not characters: the limit is on the encoded packet, and a CJK character is up to
	# four bytes, so 2400 characters can overrun sv_rcon_max_packet_bytes and be rejected by clients.
	var limit := response_limit_bytes()
	if limit <= 0 or text.to_utf8_buffer().size() <= limit:
		_send_packet(client, packet_id, TYPE_RESPONSE, text)
		return

	var chunk := ""
	var chunk_bytes := 0

	for line in text.split("\n"):
		# A single line can be longer than one packet on its own, in which case
		# there is no line boundary to split at and it is cut by bytes instead.
		for piece in _split_to_byte_limit(line + "\n", limit):
			var piece_bytes := piece.to_utf8_buffer().size()
			# Only flush a chunk that has something in it. Flushing an empty one
			# put a stray zero-length packet on the wire ahead of every over-long
			# line.
			if chunk_bytes > 0 and chunk_bytes + piece_bytes > limit:
				_send_packet(client, packet_id, TYPE_RESPONSE, chunk)
				chunk = ""
				chunk_bytes = 0
			chunk += piece
			chunk_bytes += piece_bytes

	if chunk != "":
		_send_packet(client, packet_id, TYPE_RESPONSE, chunk)


## Cuts [param text] into pieces of at most [param limit] encoded bytes, never splitting a
## character. Only reached by a line with no newline to break at. [param limit] 0 = no cut.
static func _split_to_byte_limit(text: String, limit: int = MAX_RESPONSE_BYTES) -> PackedStringArray:
	var out := PackedStringArray()

	if limit <= 0 or text.to_utf8_buffer().size() <= limit:
		out.append(text)
		return out

	var piece := ""
	var piece_bytes := 0

	for i in text.length():
		var character := text[i]
		var character_bytes := character.to_utf8_buffer().size()
		if piece_bytes > 0 and piece_bytes + character_bytes > limit:
			out.append(piece)
			piece = ""
			piece_bytes = 0
		piece += character
		piece_bytes += character_bytes

	if piece != "":
		out.append(piece)

	return out




## The IPv4-mapped IPv6 prefix. A dual-stack listener reports an IPv4 client as
## "::ffff:192.168.1.5", so an allow-list holding either spelling must cover the other.
const V4_MAPPED_PREFIX := "::ffff:"


## Clears a lockout, for an operator who locked themselves out.
func clear_lockout(address: String) -> void:
	var host := GSBanManager.normalise_address(address)
	_lockouts.erase(host)
	_failures.erase(host)



func _close_all() -> void:
	for client in _clients:
		_close_client(client)
	_clients.clear()

	if _tcp != null:
		_tcp.stop()
		_tcp = null
	if _ws != null:
		_ws.stop()
		_ws = null


func client_count() -> int:
	return _clients.size()


func authenticated_count() -> int:
	var n := 0
	for client in _clients:
		if bool(client["authed"]):
			n += 1
	return n


func describe_lines() -> PackedStringArray:
	var out := PackedStringArray()

	if _tcp == null:
		out.append("rcon disabled")
		return out

	out.append("port        %d" % server.config.effective_rcon_port())
	if _ws != null:
		out.append("websocket   %d" % server.config.effective_rcon_websocket_port())
	out.append("clients     %d (%d authenticated)" % [
		_clients.size(), authenticated_count()
	])
	out.append("lockouts    %d" % _lockouts.size())

	for client in _clients:
		out.append("  %-24s %s" % [
			str(client["address"]),
			"authenticated" if bool(client["authed"]) else "unauthenticated",
		])

	return out
