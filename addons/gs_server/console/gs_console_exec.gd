@tool
extends "res://addons/gs_server/console/gs_console_registry.gd"

## Execution half of [GSConsole]: statements, the command buffer, aliases, tokenizing.


## Every command a caller arriving on [param source] could reach, as plain documents, for [code]GSChatRelay.commands_fn[/code].
## The source gate is the one [method _run_command] applies (RCON reaches all, CHAT what chat takes, per [member chat_commands_open] and [method GSConCommand.no_chat]),
## so a menu built from a flag alone would hide or wrongly offer commands. It answers no permission question: the admin manager decides per line. Hidden commands are left out.
# hot-script: rules runs per typed command or moderation action. Per-tick work here: WRITE IT IN RUST.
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
