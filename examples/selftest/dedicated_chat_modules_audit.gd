extends "res://examples/selftest/dedicated_scoreboard_targeting.gd"

## dedicated_server selftest sections: chat, events, identity, bot quota, modules, audit and chat commands.

## `GSChatManager.sanitise` against the definition it replaced, as written before it was
## made linear: filter, collapse, strip, cut. Empty when every case agrees.
func _sanitise_mismatch() -> String:
	var alphabet := ["a", "b", " ", "\n", "\t", "\u007F", "\u200B", "\u202E", "\u0001", "é",
		"\u0085", "\u200E", "\u00AD", "\u2060"]
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	var cases: Array[String] = ["", " ", "  a  ", "a \u200B b", "\u200B", "ab cd", "ab  ", " \n\t "]
	for n in 400:
		var one := PackedStringArray()
		for k in rng.randi_range(0, 12):
			one.append(alphabet[rng.randi_range(0, alphabet.size() - 1)])
		cases.append("".join(one))
	for raw in cases:
		for limit in [0, 1, 2, 3, 5, 160]:
			var got := GSChatManager.sanitise(raw, limit)
			var want := _sanitise_reference(raw, limit)
			if got != want:
				return "%s at %d: got %s, want %s" % [raw.c_escape(), limit, got.c_escape(), want.c_escape()]
	return ""

func _sanitise_reference(raw: String, max_length: int) -> String:
	var out := ""
	for i in range(raw.length()):
		var code := raw.unicode_at(i)
		if code == 9 or code == 10 or code == 13:
			out += " "
			continue
		if code < 32 or code == 127 or (code >= 0x80 and code <= 0x9F):
			continue
		if code in [0x00AD, 0x061C, 0x180E, 0xFEFF]:
			continue
		if (code >= 0x200B and code <= 0x200F) or (code >= 0x202A and code <= 0x202E):
			continue
		if (code >= 0x2060 and code <= 0x2064) or (code >= 0x2066 and code <= 0x206F):
			continue
		out += raw[i]
	while out.contains("  "):
		out = out.replace("  ", " ")
	out = out.strip_edges()
	if max_length > 0 and out.length() > max_length:
		out = out.substr(0, max_length)
	return out

func _test_chat_state() -> void:
	print("")
	_section("[chat state]")
	var chat := server.chat

	_check("a server nobody told carries chat nowhere else", not chat.is_relayed())
	_check(
		"and says so in a payload a client can tell from a line",
		str(chat.chat_state().get("kind", "")) == "state"
	)
	_check("with relay false", not bool(chat.chat_state().get("relay", true)))

	# The point of the seam: gs-server never names a relay, it asks.
	chat.relay_fn = func() -> bool: return true
	_check("a server with a relay says so", chat.is_relayed())
	_check("and the payload carries it", bool(chat.chat_state().get("relay", false)))

	# A seam that answers with something that is not a bool must read as "no" rather
	# than as truthy: a host wiring this to a method that returns a GSResult would
	# otherwise tell every client the conversation is carried when it is not.
	chat.relay_fn = func() -> Variant: return "yes"
	_check("a non-boolean answer is no", not chat.is_relayed())

	# `watch_relay` is duck-typed because gs-server cannot name GSChatRelay. Held in a variable:
	# a [Callable] does not keep a [RefCounted] alive, so an inline `FakeRelay.new()` is freed at
	# once and the seam reads "no relay".
	var fake := FakeRelay.new()
	chat.watch_relay(fake)
	_check("watch_relay takes anything with is_carrying", chat.is_relayed())

	var plain := RefCounted.new()
	chat.watch_relay(plain)
	_check("and an object without one carries nothing", not chat.is_relayed())

	chat.watch_relay(null)
	_check("and clearing it goes back to no", not chat.is_relayed())
	_done()

func _test_events() -> void:
	print("")
	_section("[events]")
	var events := server.events

	var fired := [0]
	events.hook_post("example_event", func(_e: GSEvent) -> void: fired[0] += 1)
	events.fire("example_event", {})
	_check("post hook ran", fired[0] == 1)

	# A pre-hook that cancels must stop the event and skip post hooks.
	var post_ran := [false]
	events.hook_pre("cancel_me", func(e: GSEvent) -> void: e.cancel("nope"))
	events.hook_post("cancel_me", func(_e: GSEvent) -> void: post_ran[0] = true)

	var event := events.fire("cancel_me", {})
	_check("pre hook cancelled", event.cancelled and event.cancel_reason == "nope")
	_check("post hook skipped after cancel", not post_ran[0])

	# A pre-hook rewriting data is how a chat filter works without rejecting.
	events.hook_pre("rewrite_me", func(e: GSEvent) -> void:
		e.set_value("text", "clean"))
	var rewritten := events.fire("rewrite_me", {"text": "dirty"})
	_check("pre hook rewrote data", rewritten.get_string("text") == "clean")

	# Typed accessors must coerce rather than crash on unexpected types.
	var typed := events.fire("typed", {"n": "42", "f": 1, "b": "yes"})
	_check("get_int coerces a string", typed.get_int("n") == 42)
	_check("get_float coerces an int", is_equal_approx(typed.get_float("f"), 1.0))
	_check("get_bool coerces 'yes'", typed.get_bool("b"))
	_check("missing key returns default", typed.get_int("absent", 7) == 7)

	# Past max_events_per_frame the rest are dropped and counted; 0 = unlimited.
	var flood := GSEventBus.new()
	flood.max_events_per_frame = 16
	var ran := [0]
	flood.hook_post("loop", func(_e: GSEvent) -> void: ran[0] += 1)
	for i in 20:
		flood.fire("loop", {})
	_check("past max_events_per_frame events are dropped and counted", ran[0] == 16 and flood.dropped_events == 4)
	flood.max_events_per_frame = 0
	for i in 20:
		flood.fire("loop", {})
	_check("max_events_per_frame 0 runs every one", ran[0] == 36 and flood.dropped_events == 4)
	flood.free()
	_done()

## The identity used when gs-auth is absent; only a test reaches it with gs-auth installed.
func _test_guest_identity() -> void:
	print("")
	_section("[guest identity]")

	var guest := GSGuestIdentity.from_device("device-abc", "Ada")

	_check("valid", guest.is_valid())
	_check("uid namespaced", guest.uid.begins_with("guest:"))
	_check("marked as guest", guest.is_guest)
	_check("requested name used", guest.display_name == "Ada")
	_check("label includes the uid", guest.label().contains(guest.uid))

	# The device id is hashed, not stored: it is client-supplied and arbitrary.
	_check("device id not stored raw", not guest.uid.contains("device-abc"))

	# Stable, so a mute or kick lasts across a reconnect within the session.
	var again := GSGuestIdentity.from_device("device-abc")
	_check("same device gives the same uid", again.uid == guest.uid)

	var other := GSGuestIdentity.from_device("device-xyz")
	_check("different device gives a different uid", other.uid != guest.uid)

	# No device id at all must not make every anonymous client the same person.
	var anon_a := GSGuestIdentity.from_device("")
	var anon_b := GSGuestIdentity.from_device("")
	_check("missing device id yields distinct ids", anon_a.uid != anon_b.uid)
	_check("generated name when none given", anon_a.display_name.begins_with("Guest-"))

	# What a client sends differs per server host, and only by host.
	var creds := preload("res://addons/gs_server/client/gs_client_credentials.gd")
	var here: String = creds.device_id_for("wss://a.example:6005/")
	_check("same host gives the same device id", here == creds.device_id_for("A.example:7000"))
	_check("another host gives another device id", here != creds.device_id_for("b.example:6005"))
	_check("the install id is not what is sent", here != creds.device_id())

	# The session reads identity through this surface, so it must satisfy it.
	var session := GSClientSession.new(99, 99)
	session.identity = guest
	_check("session accepts it", session.is_authenticated())
	_check("session reads the uid", session.uid() == guest.uid)
	_check("session sees it is not an account", not session.is_account())

	# A guest must never receive admin permissions, even when an entry names its uid.
	server.admins._admins[guest.uid] = {"flags": ["root"], "immunity": 50}
	server.admins.resolve(session)
	server.admins._admins.erase(guest.uid)
	_check("guest gets no permissions", session.permissions.is_empty())
	_done()

func _test_bot_quota() -> void:
	print("")
	_section("[bot quota]")

	var F := GSBotQuota.Mode.FILL
	# fill: people take bots' places, and a bot comes back when they leave.
	_check("fill: nobody here, the quota is bots", GSBotQuota.compute(F, 4, 0) == 4)
	_check("fill: a person replaces a bot", GSBotQuota.compute(F, 4, 1) == 3)
	_check("fill: a full quota of people, no bots", GSBotQuota.compute(F, 4, 4) == 0)
	_check("fill: more people than the quota, still none", GSBotQuota.compute(F, 4, 9) == 0)
	_check("fixed: the quota whoever is here", GSBotQuota.compute(GSBotQuota.Mode.FIXED, 3, 5) == 3)
	_check("per_player: per person", GSBotQuota.compute(GSBotQuota.Mode.PER_PLAYER, 2, 3) == 6)
	_check("off: none", GSBotQuota.compute(GSBotQuota.Mode.OFF, 8, 0) == 0)
	_check("a bot never takes a person's seat", GSBotQuota.compute(GSBotQuota.Mode.FIXED, 10, 6, 8) == 2)
	_check("a full server has no bots", GSBotQuota.compute(F, 16, 8, 8) == 0)
	_check("empty and told not to keep them: none", GSBotQuota.compute(F, 4, 0, -1, false) == 0)
	_check("but a person brings them back", GSBotQuota.compute(F, 4, 1, -1, false) == 3)

	var source := """
extends GSModule

var quota: GSBotQuota

func _module_name() -> String: return "quota_probe"

func _module_load() -> GSResult:
	quota = GSBotQuota.install(self, 5)
	return GSResult.success(null)
"""
	GSPaths.write_text("user://example/modules/quota_probe.gd", source)
	var loaded: GSResult = await server.modules.load_module("user://example/modules/quota_probe.gd")
	_check("a module installs the quota", loaded.ok)

	if not loaded.ok:
		return

	var module: Object = server.modules.get_module("quota_probe")
	var q: GSBotQuota = module.get("quota") if module != null else null
	_check("and holds it", q != null)

	if q == null:
		return

	_check("default mode is fill", q.mode() == GSBotQuota.Mode.FILL)
	_check("the game's default quota", q.wanted(0) == 5 and q.wanted(2) == 3)
	_run("bot_quota_mode fixed")
	_check("the mode is a cvar", q.wanted(2) == 5)
	_run("bot_quota_mode nonsense")
	_check("a mode that is not one is refused", q.mode() == GSBotQuota.Mode.FIXED)
	_run("bot_quota_mode fill")
	for n in [32, 64, 128, 1000]:
		_run("bot_quota %d" % n)
		_check("bot_quota %d is not clamped" % n, q.quota() == n and q.wanted(0) == n)
		_check("bot_quota %d with 0 slots (unlimited) wants %d" % [n, n - 1], q.wanted(1, 0) == n - 1)
	_check("a real slot count still caps", GSBotQuota.compute(GSBotQuota.Mode.FILL, 128, 1, 32) == 31)
	_run("bot_quota 5")
	_run("bot_quota_empty 0")
	_check("bot_quota_empty 0 empties an empty server", q.wanted(0) == 0 and q.wanted(1) == 4)

	server.modules.unload_module("quota_probe")
	_check("its cvars go with the module", server.console.find_cvar("bot_quota") == null)
	_done()

func _test_modules() -> void:
	print("")
	_section("[modules]")

	var module_source := """
extends GSModule

func _module_name() -> String: return "example"
func _module_version() -> String: return "1.2.3"
func _module_description() -> String: return "A test module."

func _module_load() -> GSResult:
	add_command("example_hello", _hello, "Say hello", "")
	add_cvar("example_mod_cvar", "7", "A module variable.")
	hook_post("client_spawn", _on_spawn)
	return GSResult.success(null)

func _hello(ctx: GSCmdContext) -> void:
	ctx.reply("hello from the module")

func _on_spawn(_e: GSEvent) -> void:
	pass
"""

	GSPaths.write_text("user://example/modules/example.gd", module_source)

	var loaded: GSResult = await server.modules.load_module(
		"user://example/modules/example.gd"
	)
	_check("module loaded", loaded.ok)

	if loaded.ok:
		_check("module command registered", server.console.find_command("example_hello") != null)
		_check("module cvar registered", server.console.find_cvar("example_mod_cvar") != null)
		_check("module command runs", _run("example_hello").contains("hello from the module"))
		_check("modules listed", _run("modules").contains("example"))

		var hooks_before := server.events.hook_count("client_spawn")

		var unloaded := server.modules.unload_module("example")
		_check("module unloaded", unloaded.ok)

		# The reason the registration helpers exist: an unloaded module must leave
		# nothing behind that can be called into.
		_check(
			"module command removed",
			server.console.find_command("example_hello") == null
		)
		_check(
			"module cvar removed",
			server.console.find_cvar("example_mod_cvar") == null
		)
		_check(
			"module hooks removed",
			server.events.hook_count("client_spawn") < hooks_before
		)

	# A script that is not a GSModule must be refused rather than half-loaded.
	GSPaths.write_text(
		"user://example/bad_module.gd",
		"extends Node\nfunc _ready() -> void: pass\n"
	)
	_check(
		"non-module script refused",
		not (await server.modules.load_module("user://example/bad_module.gd")).ok
	)

	await _test_module_export_layout()

	# A module that does not compile must come back as a failed result, not abort the coroutine. The cached script is
	# uncompiled while the file on disk compiles, since a disk parse error fails the suite (module_load_error_check.sh
	# covers a real one). The `can_instantiate()` guard stays armed.
	GSPaths.write_text(
		"user://example/unlinked_module.gd",
		"extends GSModule\n"
	)
	var uncompiled := GDScript.new()
	uncompiled.source_code = "extends GSNoSuchModuleBase\n"
	uncompiled.take_over_path("user://example/unlinked_module.gd")
	var unlinked: Variant = await server.modules.load_module(
		"user://example/unlinked_module.gd"
	)
	_check(
		"uncompilable module refused with a result",
		unlinked is GSResult and not (unlinked as GSResult).ok
	)
	_check(
		"uncompilable module's result names the script",
		unlinked is GSResult and str((unlinked as GSResult).error).contains("unlinked_module.gd does not compile")
	)
	_done()

# An export ships x.gd as x.gd.remap (plus x.gdc), so the .gd path is not a file but still loads.
func _test_module_export_layout() -> void:
	var dir := "user://example/modules_export"
	GSPaths.write_text(
		"user://example/remap_target/remapped.gd",
		"extends GSModule\nfunc _module_name() -> String: return \"remapped\"\n"
	)
	GSPaths.write_text(
		dir + "/remapped.gd.remap",
		"[remap]\n\npath=\"user://example/remap_target/remapped.gd\"\n"
	)
	GSPaths.write_text(dir + "/remapped.gdc", "")
	var path := dir + "/remapped.gd"
	_check("export layout: no .gd file on disk", not FileAccess.file_exists(path))
	_check("export layout: script found", GSModuleHost.module_script_exists(path))
	_check(
		"export layout: listed names map to the .gd path",
		GSModuleHost.module_script_of("a/x.gd.remap") == "a/x.gd"
		and GSModuleHost.module_script_of("x.gdc") == "x.gd"
		and GSModuleHost.module_script_of("x.gd") == "x.gd"
		and GSModuleHost.module_script_of("x.gd.uid") == ""
	)

	var loaded: GSResult = await server.modules.load_module(path)
	_check("export layout: module loads by its .gd path", loaded.ok)
	server.modules.unload_module("remapped")

	var saved_dirs := server.modules.search_dirs
	server.modules.search_dirs = PackedStringArray([dir])
	var count: int = await server.modules.load_all()
	server.modules.search_dirs = saved_dirs
	_check("export layout: load_all loads it once", count == 1 and server.modules.get_module("remapped") != null)
	server.modules.unload_module("remapped")


func _test_audit() -> void:
	print("")
	_section("[audit]")
	var audit := server.audit

	audit.record("test_action", "tester", "target", {"detail": "value"})

	var recent := audit.recent(10)
	_check("action recorded", recent.size() > 0)
	_check(
		"recorded action found",
		audit.search("test_action").size() > 0
	)

	# Permissioned commands go into the audit trail; unpermissioned ones do not, or
	# `status` would bury every real action.
	var before := audit.recent(200).size()
	_run("status")
	_check("public command not audited", audit.recent(200).size() == before)

	var console := server.console
	console.execute("admin_reload", _client_context(
		PackedStringArray([GSAdminFlags.ROOT])
	))
	_check("permissioned command audited", audit.recent(200).size() > before)

	_check("audit command runs", _run("audit 5").length() > 0)
	_done()

# The query tests live in gs-server-query's suite, which drives both protocols through
# handle_datagram() without a socket.


## The whole chat-command path, end to end: the prefix, the manager's parse and the dispatch
## into the console, which assertions on a hand-built `Source.CHAT` context skip.
func _test_chat_commands() -> void:
	print("")
	_section("[chat commands]")

	var chat := server.chat
	var console := server.console

	# A session the manager will accept: SPAWNED, with a peer id no transport knows. The
	# replies really are sent — this is the whole path, not a stubbed one — and the
	# multiplayer layer drops them, which is what it does for a player who left mid-command.
	var session := GSClientSession.new()
	session.userid = 9001
	session.peer_id = 424242
	session.display_name = "operator"
	session.address = "203.0.113.9"
	session.state = GSClientSession.State.SPAWNED
	session.immunity = 50
	session.permissions = PackedStringArray([GSAdminFlags.RCON])

	var ran: Array[String] = []
	var on_run := func(c: GSCmdContext) -> void: ran.append(c.command)
	console.command_executed.connect(on_run)

	# `/` and `!`, both of gs-server's default prefixes, on a command that never marked
	# itself `with_chat()`. This is the line the screenshot was of.
	chat.handle_message(session, "/rcon_status")
	_check("a `/` line runs an unmarked command", ran.has("rcon_status"))
	ran.clear()
	chat.handle_message(session, "!rcon_status")
	_check("and so does a `!` line", ran.has("rcon_status"))
	ran.clear()

	# Without the flag it stops at the permission check. The refusal is the same one RCON
	# gets, from the same line of the same function.
	session.permissions = PackedStringArray()
	var denied: GSResult = chat.handle_message(session, "/rcon_status")
	_check(
		"the flag is what refuses, not the prefix",
		not denied.ok and denied.code() == GSError.CODE_FORBIDDEN and ran.is_empty()
	)

	# A command that refuses chat outright stays refused for somebody holding ROOT.
	session.permissions = PackedStringArray([GSAdminFlags.ROOT])
	var quit_res: GSResult = chat.handle_message(session, "/quit")
	_check(
		"and `no_chat()` refuses even root, because it is about the operation",
		not quit_res.ok and ran.is_empty()
	)

	# An ordinary sentence that happens to start with a slash must not be eaten silently
	# and must not become a command either.
	var typo: GSResult = chat.handle_message(session, "/what is this")
	_check("an unknown `/` line is refused rather than spoken", not typo.ok)
	_check("and nothing ran", ran.is_empty())

	console.command_executed.disconnect(on_run)
	_done()

## Long output has to survive being split into several packets: a client must reassemble the
## exact text and no packet may exceed the protocol's bound.
func _test_rcon_long_responses(peer: StreamPeerTCP) -> void:
	# A command whose output is long, but built from short lines.
	server.console.register_command(GSConCommand.new(
		"selftest_long",
		func(ctx: GSCmdContext) -> void:
			for i in 400:
				ctx.reply("line %03d: %s" % [i, "x".repeat(20)]),
		"Long output, for the response splitter."
	))
	# A command whose output is one very long line of multi-byte text. Characters
	# are not bytes, and the packet limit is in bytes.
	server.console.register_command(GSConCommand.new(
		"selftest_wide",
		func(ctx: GSCmdContext) -> void:
			ctx.reply("é".repeat(2400)),
		"One long multi-byte line, for the response splitter."
	))

	var expected_long := _run("selftest_long")
	peer.put_data(_rcon_encode(51, RCON_TYPE_EXECCOMMAND, "selftest_long"))
	var long_packets := await _rcon_read(peer, 4, 240)

	_check("long output is split into several packets", long_packets.size() >= 2)

	var joined := ""
	var oversized := 0
	for packet in long_packets:
		if int(packet["size"]) > 4096:
			oversized += 1
		joined += str(packet["body"])
	_check(
		"a split response reassembles to the same text",
		joined.strip_edges() == expected_long.strip_edges()
	)
	_check("no split packet exceeds the protocol limit", oversized == 0)

	var expected_wide := _run("selftest_wide")
	peer.put_data(_rcon_encode(61, RCON_TYPE_EXECCOMMAND, "selftest_wide"))
	var wide_packets := await _rcon_read(peer, 2, 240)

	var wide_joined := ""
	var wide_oversized := 0
	for packet in wide_packets:
		if int(packet["type"]) == -1 or int(packet["size"]) > 4096:
			wide_oversized += 1
			continue
		wide_joined += str(packet["body"])
	_check(
		"a multi-byte response stays within the packet limit",
		wide_oversized == 0
	)
	_check(
		"a multi-byte response reassembles to the same text",
		wide_joined.strip_edges() == expected_wide.strip_edges()
	)
