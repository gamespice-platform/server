@tool
class_name GSChatManager
extends GSSimServerChat

## Chat, and the chat-trigger path into the console: routing, flood control, length limits,
## mutes, and turning [code]!kick someone[/code] into a command with the speaker's own flags.
## Chat is the least trusted input: cap length, strip controls, rate-limit before parsing.

const CHANNEL := "chat"
const SERVICE := &"gs_chat_manager"

const CHANNEL_EVENT := GSTransport.Channel.EVENT

## Code points [method sanitise] removes outright: zero-width and formatting characters, the
## directional marks, overrides and isolates, and the byte-order mark. The same list as
## GameSpice Chat's [code]GSChatFilter.INVISIBLE[/code] — see [method is_refused] for why.
const INVISIBLE: Array[int] = [
	0x00AD, 0x061C, 0x180E,
	0x200B, 0x200C, 0x200D, 0x200E, 0x200F,
	0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
	0x2060, 0x2061, 0x2062, 0x2063, 0x2064,
	0x2066, 0x2067, 0x2068, 0x2069,
	0x206A, 0x206B, 0x206C, 0x206D, 0x206E, 0x206F,
	0xFEFF,
]

## Emitted after a message is accepted and broadcast.
signal message_sent(session: GSClientSession, text: String, team_only: bool)

## Emitted when a message is refused, for abuse detection.
signal message_blocked(session: GSClientSession, reason: String)

@export_group("Announcements")

## Announce joins and leaves.
@export var announce_joins: bool = true

## Prefix on system messages, so players can tell them from player chat.
@export var system_prefix: String = "[Server]"

## Prefix on admin chat.
@export var admin_prefix: String = "[ADMIN]"

var server: Node = null  # a GSServer, held as Node so this file and gs_server.gd do not keep each other's parsers alive

var _limiter: GSRateLimiter = null


func setup(p_server: Node) -> void:
	server = p_server
	GSRegistry.register(SERVICE, self)

	var per_minute: int = server.config.chat_rate_per_minute
	# Burst equal to a quarter of the per-minute budget: enough for a player typing
	# three quick lines, not enough to paste a wall of text.
	_limiter = GSRateLimiter.new(
		float(per_minute) / 60.0, maxf(3.0, float(per_minute) / 4.0)
	)

	if server.events != null:
		server.events.declare("chat_filtered", "A message was rejected.")


func _exit_tree() -> void:
	GSRegistry.unregister_instance(SERVICE, self)



# hot-script: rules runs on sign-on, a command, a notice or a log line. Per-tick work here: WRITE IT IN RUST.
func _log_chat(message: String, fields: Dictionary) -> void:
	GSLog.info(CHANNEL, message, fields)


# hot-script: rules runs on sign-on, a command, a notice or a log line. Per-tick work here: WRITE IT IN RUST.
func _log_throttle(session: GSClientSession) -> void:
	GSLog.debug(CHANNEL, "chat rate limited", {"user": session.label()})


## Runs a chat command with the speaker's permissions.
# hot-script: rules runs on sign-on, a command, a notice or a log line. Per-tick work here: WRITE IT IN RUST.
func _handle_command(
	session: GSClientSession,
	command_line: String
) -> GSResult:
	var trimmed := command_line.strip_edges()
	if trimmed == "":
		return GSResult.fail(GSError.CODE_INVALID, "No command given.")

	var tokens := GSConsole.tokenize(trimmed)
	if tokens.is_empty():
		return GSResult.fail(GSError.CODE_INVALID, "No command given.")

	var command_name := tokens[0].to_lower()

	if server.events != null:
		var event: GSEvent = server.events.fire("player_command", {
			"userid": session.userid,
			"name": session.display_name,
			"command": command_name,
			"args": Array(tokens).slice(1),
			"session": session,
		})
		if event.cancelled:
			return GSResult.fail(
				GSError.CODE_FORBIDDEN, "Command blocked."
			)

	var cmd: GSConCommand = server.console.find_command(command_name)

	if cmd == null:
		# Not a command: ignored silently, since an error would confirm which commands
		# exist to anyone probing.
		GSLog.debug(
			CHANNEL,
			"unknown chat command ignored",
			{"user": session.label(), "command": command_name}
		)
		return GSResult.fail(
			GSError.CODE_INVALID, "Unknown command."
		)

	# Replies go to the speaker only. A chat command's output is for the person who
	# ran it; broadcasting it would leak admin output to everyone.
	var ctx := session.make_context(
		command_name,
		PackedStringArray(Array(tokens).slice(1)),
		GSCmdContext.Source.CHAT,
		func(line: String) -> void: send_system_to(session, line)
	)

	# Dispatched through the console so permissions, argument checks and the audit
	# trail all apply exactly as they do over RCON.
	return server.console.execute(trimmed, ctx)




## Whether chat is also carried somewhere off this server. `() -> bool`, a callable because
## GameSpice Server cannot name GameSpice Chat's relay. Unset means no.
var relay_fn: Callable = Callable()

## Points [member relay_fn] at a relay and tells everybody what changed. Duck-typed (a
## method `is_carrying() -> bool`) because naming [code]GSChatRelay[/code] would not compile
## without GameSpice Chat. A null relay, or one without the method, means nothing carries chat.
func watch_relay(relay: Object) -> void:
	if relay != null and relay.has_method("is_carrying"):
		relay_fn = Callable(relay, "is_carrying")
	else:
		relay_fn = Callable()

	announce_state()


## What the client is told about the conversation it just joined. Only the server knows
## whether a player's lines already reach a web page; what the client does with that
## ([code]GSChatWindow.enabled[/code] and a setting) is the client's.
func chat_state() -> Dictionary:
	return {
		"kind": "state",
		"relay": is_relayed(),
	}


## Whether anything is carrying chat off this server right now.
func is_relayed() -> bool:
	if not relay_fn.is_valid():
		return false

	var answer: Variant = relay_fn.call()
	return answer is bool and answer


# No RPCs here: a line in arrives as the envelope's `chat.submit` kind, a line out goes as
# `chat.line` through [method GSServer.send_kind]. RPCs here would be a second surface
# a client had to match exactly; see [GSEnvelope].



func describe() -> Dictionary:
	return {
		"rate_per_minute": server.config.chat_rate_per_minute if server != null else 0,
		"max_length": server.config.chat_max_length if server != null else 0,
		"prefixes": Array(server.config.chat_command_prefixes) if server != null else [],
		"tracked": _limiter.tracked_count() if _limiter != null else 0,
	}
