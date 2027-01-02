@tool
extends "res://addons/gs_server/server/gs_server_signon.gd"

## Peer connect and disconnect, session adoption and target lookup of [GSServer].

## Set by a process that knows who is at its console (a solo server obeying its owner): `func() -> GSClientSession`.
var console_body_fn: Callable = Callable()


## The player `@me` means at this server's console: [member console_body_fn]'s answer, else the one player connected from
## this machine to a server with a window (a listen or in-process server). Null on a dedicated server, whose terminal
## and stdin have nobody behind them.
func console_body() -> GSClientSession:
	if console_body_fn.is_valid():
		return console_body_fn.call() as GSClientSession  # perf-lint: allow dynamic_call once per typed console line
	if DisplayServer.get_name() == "headless":
		return null
	var found: GSClientSession = null
	for session: GSClientSession in sessions():
		if session.local or not is_this_machine(session.address):
			continue
		if found != null:
			return null
		found = session
	return found


## Whether [param address] is this machine; empty is a link with no network at all.
static func is_this_machine(address: String) -> bool:
	return address == "" or address == "localhost" or address == "::1" or address.begins_with("127.") or address.begins_with("::ffff:127.")


## Runs a console command as the person a uid names, and returns the reply lines.
## For a relay with no game connection. Permissions are the uid's own from the admin file, not ROOT's;
## [param source] defaults to [code]CHAT[/code], so [method GSConCommand.no_chat] commands stay withheld.
# hot-script: rules runs on sign-on, a command, a notice or a log line. Per-tick work here: WRITE IT IN RUST.
func run_command_as_uid(
	uid: String,
	command: String,
	args: PackedStringArray,
	source: GSCmdContext.Source = GSCmdContext.Source.CHAT
) -> PackedStringArray:
	var lines := PackedStringArray()

	if console == null or admins == null:
		return lines

	var held: Dictionary = admins.uid_permissions(uid)

	var ctx := GSCmdContext.new()
	ctx.source = source
	ctx.command = command
	ctx.args = args
	ctx.permissions = held["flags"] as PackedStringArray
	ctx.immunity = int(held["immunity"])
	ctx.reply_sink = func(line: String) -> void: lines.append(line)

	# A ';' in an argument (or the name) would run a second command with this uid's rights.
	if command.contains(";"):
		return lines

	var line := command
	var splits := ";" in "".join(args)

	for arg in args:
		if splits:
			# Quotes cannot be escaped, so an embedded one would reopen the line to splitting.
			arg = arg.replace("\"", "")
			if arg.contains(";") or arg.contains(" "):
				arg = "\"%s\"" % arg
		line += " " + arg

	console.execute(line, ctx)

	if audit != null:
		audit.record("command_as_uid", uid, command, {
			"args": console.redact_args(command, PackedStringArray(args)),
			"flags": Array(held["flags"]),
		})

	return lines


## Finds sessions by userid, name, username, account id or address; every match, so a command can refuse an ambiguous one.
## Precedence: `#12`/`12` userid, `@me`, `ip:ADDR` (several on purpose), exact name, exact username, `backbone:<id>`, then substring.
## Exact forms win, or a name that is another's prefix is unbannable.
func find_sessions(target: String, caller: GSClientSession = null) -> Array[GSClientSession]:
	var out: Array[GSClientSession] = []
	var query := target.strip_edges()

	if query == "":
		return out

	# A leading # means a userid, the same id `kickid` takes.
	if query.begins_with("#") and query.substr(1).is_valid_int():
		var by_id := session_by_userid(query.substr(1).to_int())
		if by_id != null:
			out.append(by_id)
		return out

	if query.is_valid_int():
		var by_id2 := session_by_userid(query.to_int())
		if by_id2 != null:
			out.append(by_id2)
			return out

	var lowered := query.to_lower()

	if lowered == "@me" or lowered == "@self":
		if caller != null:
			out.append(caller)
		return out

	# Deliberately returns everybody at the address rather than the first of them:
	# an address is a household, and a command acting on one of three players at it
	# without saying so is the kind of mistake that ends an appeal badly.
	if lowered.begins_with("ip:") or lowered.begins_with("@ip:"):
		var host := query.substr(query.find(":") + 1)
		return sessions_from(host)

	for session in sessions():
		if session.display_name.to_lower() == lowered:
			# An exact name match wins outright: it is unambiguous by definition.
			return [session]

	# The account name, which is what a player is called on the site and what an
	# appeal, a report or a ticket names them by. Their display name can be anything.
	for session in sessions():
		var username: String = session.username()
		if username != "" and username.to_lower() == lowered:
			return [session]

	for session in sessions():
		if session.uid() == query:
			return [session]

	for session in sessions():
		if session.display_name.to_lower().contains(lowered):
			out.append(session)

	return out


## Resolves a target for an admin command, checking immunity.
##
## Fails with a showable message when nobody matched, several matched, or the target outranks the caller.
# hot-script: rules runs on sign-on, a command, a notice or a log line. Per-tick work here: WRITE IT IN RUST.
func resolve_target(
	ctx: GSCmdContext,
	target: String
) -> GSResult:
	var matches := find_sessions(target, ctx.session)

	if matches.is_empty():
		return GSResult.fail(
			GSError.CODE_INVALID, "No player matching '%s'." % target
		)

	if matches.size() > 1:
		var names := PackedStringArray()
		for session in matches:
			names.append("#%d %s" % [session.userid, session.display_name])
		return GSResult.fail(
			GSError.CODE_INVALID,
			"'%s' matches several players." % target,
			", ".join(Array(names))
		)

	var session := matches[0]

	if not ctx.outranks(session.immunity):
		return GSResult.fail(
			GSError.CODE_FORBIDDEN,
			"%s has equal or higher immunity than you." % session.display_name,
			"their immunity %d, yours %d" % [session.immunity, ctx.immunity]
		)

	return GSResult.success(session)
