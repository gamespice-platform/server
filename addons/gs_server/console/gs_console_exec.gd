@tool
extends "res://addons/gs_server/console/gs_console_registry.gd"

## Execution half of [GSConsole]: statements, the command buffer, aliases, tokenizing.


## Parses and runs a command line immediately.
## Semicolons separate commands; quotes group arguments containing spaces.
func execute(line: String, ctx_template: GSCmdContext = null) -> GSResult:
	var last := GSResult.success(null)

	for part in split_statements(line):
		last = _execute_one(part, ctx_template)

	return last


## Queues a command line to run from the buffer.
## For effects that must not happen inside another command's handler: `changelevel` from a vote callback would free the emitter mid-signal.
func enqueue(line: String) -> void:
	for part in split_statements(line):
		_buffer.append(part)


func _execute_one(statement: String, ctx_template: GSCmdContext) -> GSResult:
	var trimmed := statement.strip_edges()
	if trimmed == "" or trimmed.begins_with("//") or trimmed.begins_with("#"):
		return GSResult.success(null)

	var tokens := tokenize(trimmed)
	if tokens.is_empty():
		return GSResult.success(null)

	var name := tokens[0].to_lower()
	var args := PackedStringArray(Array(tokens).slice(1))

	# Aliases expand before anything else, so an alias may name a cvar or wrap a
	# sequence of commands. A name already being expanded is read as the command or
	# cvar itself, so an alias naming itself (or two naming each other) terminates.
	if _aliases.has(name) and not _expanding.has(name):
		var expansion := str(_aliases[name])
		if not args.is_empty():
			expansion += " " + " ".join(Array(args))
		_expanding[name] = true
		var expanded := execute(expansion, ctx_template)
		_expanding.erase(name)
		return expanded

	var ctx := _build_context(name, args, ctx_template)

	var cmd := find_command(name)
	if cmd != null:
		return _run_command(cmd, ctx)

	var c := find_cvar(name)
	if c != null:
		return _run_cvar(c, ctx)

	ctx.reply("Unknown command '%s'." % tokens[0])

	# A close match is worth offering: most unknown-command reports are typos, and
	# an operator over RCON cannot press tab.
	var near := suggest(name, 3)
	if not near.is_empty():
		ctx.reply("Did you mean: %s" % ", ".join(Array(near)))

	command_refused.emit(ctx, "unknown command")
	return GSResult.fail(
		GSError.CODE_INVALID, "Unknown command '%s'." % tokens[0]
	)


func _build_context(
	name: String,
	args: PackedStringArray,
	template: GSCmdContext
) -> GSCmdContext:
	if template == null:
		return _with_body(GSCmdContext.console(name, args))

	# Copy rather than mutate: the caller's template is reused across statements in
	# one line, and overwriting its args would make `a; b` run `b` twice with a's
	# arguments.
	var ctx := GSCmdContext.new()
	ctx.source = template.source
	ctx.command = name
	ctx.args = args
	ctx.identity = template.identity
	ctx.session = template.session
	ctx.permissions = template.permissions
	ctx.immunity = template.immunity
	ctx.reply_sink = template.reply_sink
	ctx.address = template.address
	ctx.pending = template.pending
	return _with_body(ctx)


## Gives a console line the player sitting at this process, when there is one ([member body_fn]). Only the console:
## RCON, config files and chat say who they are themselves.
func _with_body(ctx: GSCmdContext) -> GSCmdContext:
	if ctx.session == null and ctx.source == GSCmdContext.Source.CONSOLE and body_fn.is_valid():
		ctx.session = body_fn.call() as RefCounted  # perf-lint: allow dynamic_call once per typed console line
	return ctx


## Every command a caller arriving on [param source] could reach, as plain documents, for [code]GSChatRelay.commands_fn[/code].
## The source gate is the one [method _run_command] applies (RCON reaches all, CHAT what chat takes, per [member chat_commands_open] and [method GSConCommand.no_chat]),
## so a menu built from a flag alone would hide or wrongly offer commands. It answers no permission question: the admin manager decides per line. Hidden commands are left out.
func command_document(
	source: GSCmdContext.Source = GSCmdContext.Source.CHAT
) -> Array[Dictionary]:
	var out: Array[Dictionary] = []

	for name in command_names():
		var cmd: GSConCommand = _commands.get(name)
		if cmd == null or cmd.hidden:
			continue
		if source == GSCmdContext.Source.RCON and not cmd.rcon_allowed:
			continue
		if source == GSCmdContext.Source.CHAT and not cmd.allows_chat(
			chat_commands_are_open()
		):
			continue

		out.append({
			"name": cmd.name,
			"usage": cmd.usage,
			"description": cmd.description,
			# What the READER is being told: "you can type this here". The relay's source
			# is what decided it a few lines above, so a deployment that made its site
			# admins remote administrators gets a menu that says so.
			"chat_allowed": true,
			"permission": cmd.permission,
		})

	return out


func _run_command(cmd: GSConCommand, ctx: GSCmdContext) -> GSResult:
	if ctx.source == GSCmdContext.Source.RCON and not cmd.rcon_allowed:
		ctx.reply("'%s' cannot be run remotely." % cmd.name)
		command_refused.emit(ctx, "not allowed over rcon")
		return GSResult.fail(
			GSError.CODE_FORBIDDEN, "Not allowed over RCON."
		)

	if ctx.source == GSCmdContext.Source.CHAT and not cmd.allows_chat(
		chat_commands_are_open()
	):
		# Two refusals, because they are two conversations: "not this command, ever" and "not this server, by a setting";
		# the second tells the operator there is a cvar to look for.
		var why := (
			"'%s' cannot be run from chat." % cmd.name
			if cmd.chat_policy == GSConCommand.ChatPolicy.REFUSED
			else "This server does not take commands from chat."
		)
		ctx.reply(why)
		command_refused.emit(ctx, "not allowed from chat")
		return GSResult.fail(
			GSError.CODE_FORBIDDEN, "Not allowed from chat."
		)

	if not ctx.has_permission(cmd.permission):
		ctx.reply("You do not have permission to use '%s'." % cmd.name)
		GSLog.warn(
			CHANNEL,
			"command refused",
			{
				"command": cmd.name,
				"by": ctx.caller_label(),
				"needed": cmd.permission,
			}
		)
		command_refused.emit(ctx, "missing permission " + cmd.permission)
		return GSResult.fail(
			GSError.CODE_FORBIDDEN,
			"Missing permission '%s'." % cmd.permission
		)

	var arg_check := cmd.check_args(ctx.argc())
	if not arg_check.ok:
		ctx.reply(arg_check.error.message)
		ctx.reply("Usage: %s" % cmd.usage_line())
		return arg_check

	if log_commands and ctx.source != GSCmdContext.Source.CONFIG:
		GSLog.info(
			CHANNEL,
			"command",
			{
				"cmd": cmd.name,
				"args": redact_args(cmd.name, ctx.args),
				"by": ctx.caller_label(),
				"via": ctx.source_name(),
			}
		)

	_call_handler(cmd, ctx)
	command_executed.emit(ctx)

	return GSResult.success(null)


## Runs a handler, counting it in [member GSCmdContext.pending] for as long as it awaits.
## A synchronous handler has finished, and been uncounted, by the time this returns.
func _call_handler(cmd: GSConCommand, ctx: GSCmdContext) -> void:
	var pending := ctx.pending
	pending.count += 1
	await cmd.handler.call(ctx)  # perf-lint: allow dynamic_call the handler dispatch, once per command, moved from _run_command
	pending.count -= 1
	if pending.count == 0:
		pending.settled.emit()


## Reads or writes a cvar typed bare at the console.
func _run_cvar(c: GSConVar, ctx: GSCmdContext) -> GSResult:
	if ctx.argc() == 0:
		ctx.reply_lines(c.describe_help())
		return GSResult.success(c.get_string())

	# Everything after the name, so `hostname My Cool Server` works without quotes.
	var value := ctx.rest(0)

	# The same flag `set` asks for. Chat only checks that a line STARTS with a command, so
	# without this `!help; sv_cheats 1` let any player write any variable.
	if not ctx.is_trusted() and not ctx.has_permission(GSAdminFlags.CVAR):
		ctx.reply("You do not have permission to change '%s'." % c.name)  # perf-lint: allow string_build once a typed line
		command_refused.emit(ctx, "missing permission " + GSAdminFlags.CVAR)  # perf-lint: allow string_build once a typed line
		return GSResult.fail(
			GSError.CODE_FORBIDDEN, "Missing permission '%s'." % GSAdminFlags.CVAR  # perf-lint: allow string_build once a typed line
		)

	var res := c.set_value(value, _context_dict(c, ctx))

	if not res.ok:
		ctx.reply_error(res)
		command_refused.emit(ctx, res.error.message)
		return res

	if log_commands:
		GSLog.info(
			CHANNEL,
			"cvar set",
			{
				"cvar": c.name,
				"to": c.display_value(),
				"by": ctx.caller_label(),
			}
		)

	command_executed.emit(ctx)
	return res


# native-twin: GSSimServerFrame.console
func _process(_delta: float) -> void:
	if not Engine.is_editor_hint():
		_per_frame.console(self)


func pending_commands() -> int:
	return _buffer.size()


func clear_buffer() -> void:
	_buffer.clear()
	_wait_frames = 0


# hot-script: rules alias table edit, once per typed command
## [param by_operator] marks an alias only an operator may replace; game code and configs the server runs itself are one.
func set_alias(name: String, expansion: String, by_operator: bool = true) -> void:
	_aliases[name.to_lower()] = expansion
	_operator_aliases[name.to_lower()] = by_operator


# hot-script: rules alias table edit, once per typed command
func remove_alias(name: String) -> void:
	_aliases.erase(name.to_lower())
	_operator_aliases.erase(name.to_lower())


func aliases() -> Dictionary:
	return _aliases


# hot-script: rules alias check, once per typed alias command
## True for a name only an operator may alias: an alias expands with the rights of whoever types it,
## so it must not stand in for a command, a variable or an operator's alias.
func alias_name_reserved(name: String) -> bool:
	return find_command(name) != null or find_cvar(name) != null or _operator_aliases.get(name.to_lower(), false)


# hot-script: rules log masking, once per logged command
## [param line] as it may be logged: everything after the name of a secret setting is masked.
func redact_line(line: String) -> String:
	var found := RegEx.create_from_string(_secret_words).search(line.to_lower())
	if found == null or found.get_end() >= line.length():
		return line
	return line.substr(0, found.get_end()) + " ***"  # perf-lint: allow string_build once a logged command


# hot-script: rules log masking, once per logged command
## The arguments of [param command] as they may be logged.
func redact_args(command: String, args: PackedStringArray) -> String:
	return redact_line(command + " " + " ".join(args)).substr(command.length() + 1)  # perf-lint: allow string_build once a logged command


## The command name at the start of a statement, without its arguments.
static func _first_token(statement: String) -> String:
	var trimmed := statement.strip_edges()
	var space := trimmed.find(" ")

	return trimmed if space < 0 else trimmed.substr(0, space)


## Splits on semicolons, respecting quotes.
##
## [code]say "hello; goodbye"[/code] is one command, not two.
static func split_statements(line: String) -> PackedStringArray:
	var out := PackedStringArray()
	var current := ""
	var in_quotes := false

	for i in range(line.length()):
		var ch := line[i]

		if ch == "\"":
			in_quotes = not in_quotes
			current += ch
		elif ch == ";" and not in_quotes:
			out.append(current)
			current = ""
		else:
			current += ch

	if current.strip_edges() != "":
		out.append(current)

	return out


## Splits a statement into tokens, honouring double quotes.
static func tokenize(statement: String) -> PackedStringArray:
	var out := PackedStringArray()
	var current := ""
	var in_quotes := false
	var has_token := false

	for i in range(statement.length()):
		var ch := statement[i]

		if ch == "\"":
			in_quotes = not in_quotes
			# An empty quoted string is a real argument — `say ""` — so opening a
			# quote marks a token as present even before any characters arrive.
			has_token = true
		elif (ch == " " or ch == "\t") and not in_quotes:
			if has_token:
				out.append(current)
				current = ""
				has_token = false
		else:
			current += ch
			has_token = true

	if has_token:
		out.append(current)

	return out
