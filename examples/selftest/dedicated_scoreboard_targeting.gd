extends "res://examples/selftest/dedicated_console_config_platforms.gd"

## dedicated_server selftest sections (the scoreboard and targeting).

func _test_scoreboard_own_row() -> void:
	print("")
	_section("[scoreboard keeps the recipient's own row]")

	var made: Array[GSClientSession] = []
	for i in GSServer.SCOREBOARD_MAX_ROWS + 6:
		var s := _adopt(5000 + i, "198.51.100.1:%d" % i, "P%d" % i)
		s.state = GSClientSession.State.SPAWNED
		made.append(s)
	var last: GSClientSession = made[-1]
	var snap: Dictionary = server.scoreboard_snapshot(last)
	var ids: Array = snap.players.map(func(r: Dictionary) -> int: return int(r.id))
	_check("past the row cap the board stays within it (the byte budget trims further)", snap.players.size() <= GSServer.SCOREBOARD_MAX_ROWS)
	_check("the recipient last in session order still has their row", ids.has(last.userid))
	server.console.set_cvar("sv_scoreboard_max_rows", "0")
	server.console.set_cvar("sv_scoreboard_max_bytes", "0")
	_check("sv_scoreboard_max_rows 0 and max_bytes 0 send every row", (server.scoreboard_snapshot(last).players as Array).size() == made.size())
	server.console.set_cvar("sv_scoreboard_max_rows", "10")
	_check("sv_scoreboard_max_rows 10 sends ten, the recipient's among them", (server.scoreboard_snapshot(last).players as Array).size() == 10)
	server.console.set_cvar("sv_scoreboard_max_rows", str(GSServer.SCOREBOARD_MAX_ROWS))
	server.console.set_cvar("sv_scoreboard_max_bytes", str(GSServer.SCOREBOARD_MAX_BYTES))

	for s in made:
		server.release_session(s.peer_id)
	made.clear()

	# A row names its account (user_id) so a click can open the profile; a guest has none.
	var acct := _adopt(5900, "198.51.100.9:1", "Acct")
	acct.state = GSClientSession.State.SPAWNED
	acct.local = false
	acct.identity = GSAuthIdentityStub.make("backbone:acct5900", false)
	var guest := _adopt(5901, "198.51.100.9:2", "Guest")
	guest.state = GSClientSession.State.SPAWNED
	guest.local = false
	guest.identity = GSAuthIdentityStub.make("guest:g5901", true)
	var rows: Array = server.scoreboard_snapshot(acct).players
	var arow: Dictionary = rows.filter(func(r: Dictionary) -> bool: return int(r.peer) == acct.peer_id)[0]
	var grow: Dictionary = rows.filter(func(r: Dictionary) -> bool: return int(r.peer) == guest.peer_id)[0]
	_check("a row carries the account uid as user_id", str(arow.get("user_id", "")) == "backbone:acct5900")
	_check("a guest's row has no user_id", not grow.has("user_id"))
	server.release_session(acct.peer_id)
	server.release_session(guest.peer_id)

	# scoreboard_fields may overwrite "id"; the own row must still be matched by position.
	for i in 40:
		var s := _adopt(6000 + i, "198.51.100.2:%d" % i, "Q%d" % i)
		s.state = GSClientSession.State.SPAWNED
		s.score = 1000 + i
		made.append(s)
	var me: GSClientSession = made[0]
	me.score = -5
	server.scoreboard_fields = func(s: GSClientSession) -> Dictionary:
		return {"id": 0, "pad": "x".repeat(900)}
	snap = server.scoreboard_snapshot(me)
	var kept: Array = snap.players.filter(func(r: Dictionary) -> bool: return int(r.get("score", 0)) == -5)
	_check("a trimmed board drops rows", snap.players.size() < 40)
	_check("the lowest-scored recipient survives although every id was overwritten", kept.size() == 1)

	# An own row too big for the whole budget is cut to id, name and score, not dropped.
	server.scoreboard_fields = func(s: GSClientSession) -> Dictionary:
		return {"blob": "y".repeat(20000)} if s == me else {}
	snap = server.scoreboard_snapshot(me)
	kept = snap.players.filter(func(r: Dictionary) -> bool: return int(r.get("score", 0)) == -5)
	_check("an oversized own row is kept", kept.size() == 1)
	_check("and cut to its minimal fields", kept.size() == 1 and not kept[0].has("blob") and kept[0].name == me.display_name)

	server.scoreboard_fields = Callable()
	for s in made:
		server.release_session(s.peer_id)
	_done()


func _test_scoreboard_pages() -> void:
	print("")
	_section("[scoreboard pages: 128 players, none over the datagram]")

	var made: Array[GSClientSession] = []
	for i in 128:
		var s := _adopt(7000 + i, "198.51.100.3:%d" % i, "Pager%d" % i)
		s.state = GSClientSession.State.SPAWNED
		s.score = i
		made.append(s)
	server.scoreboard_fields = func(s: GSClientSession) -> Dictionary:
		return {"team": 2, "kills": s.score, "note": "n".repeat(60)}
	var me: GSClientSession = made[0]
	var pages := server.scoreboard_pages(me, 5)
	var worst := 0
	var rows := 0
	for p in pages:
		worst = maxi(worst, var_to_bytes(p).size())
		rows += (p["players"] as Array).size()
	_check("128 rows go out as several pages (%d)" % pages.size(), pages.size() > 1)
	_check("every page fits the 1392 B datagram, envelope included (worst %d)" % worst, worst + 64 <= 1392)
	_check("no row is lost across the pages (%d)" % rows, rows == 128)
	_check("pages carry the wire version and count", int(pages[0]["v"]) == 2 and int(pages[-1]["pages"]) == pages.size())

	var link := GSClientLink.new()
	var got: Array[Dictionary] = []
	link.scoreboard_received.connect(func(b: Dictionary) -> void: got.append(b))
	var order: Array = range(pages.size())
	order.reverse()
	order.erase(pages.size() - 1)
	order.append(pages.size() - 1)
	for i in order:
		link._on_scoreboard(1, pages[i])
	_check("the client rebuilds one board from out-of-order pages", got.size() == 1 and (got[0]["players"] as Array).size() == 128)
	_check("with the header from page 0", got.size() == 1 and got[0].has("server") and int(got[0]["you"]) == me.userid)

	var next := server.scoreboard_pages(me, 6)
	for i in next.size():
		if i != 1:
			link._on_scoreboard(1, next[i])
	_check("a lost page keeps its previous copy: the board still has all rows",
		got.size() == 2 and (got[1]["players"] as Array).size() == 128)

	_scoreboard_pages_reorder(me, made, link, pages, got)
	_scoreboard_pages_budget(me, made)
	link.free()
	server.scoreboard_fields = Callable()
	for s in made:
		server.release_session(s.peer_id)
	_done()


func _scoreboard_pages_budget(me: GSClientSession, made: Array[GSClientSession]) -> void:
	# Long names, fat rows and a fat header: every page, serialized, stays inside the datagram budget.
	for s in made:
		s.display_name = "LongName%d_" % s.userid + "x".repeat(40)
	server.scoreboard_extra = func() -> Dictionary: return {"notice": "h".repeat(900)}
	var worst := 0
	var rows := 0
	var pages := server.scoreboard_pages(me, 20)
	for p in pages:
		worst = maxi(worst, var_to_bytes(p).size())
		rows += (p["players"] as Array).size()
	_check("long names and a 900 B header: no serialized page over the MTU budget (worst %d)" % worst, worst + 64 <= 1392)
	_check("no row is lost across them (%d)" % rows, rows == 128)
	var link := GSClientLink.new()
	var got: Array[Dictionary] = []
	link.scoreboard_received.connect(func(b: Dictionary) -> void: got.append(b))
	for i in pages.size():
		link._on_scoreboard(1, pages[i])
	link.free()
	_check("the client still rebuilds the full board from them",
		not got.is_empty() and (got[-1]["players"] as Array).size() == 128 and got[-1].has("notice"))
	server.scoreboard_extra = Callable()


func _scoreboard_pages_reorder(me: GSClientSession, made: Array[GSClientSession], link: GSClientLink, pages: Array, got: Array[Dictionary]) -> void:
	# Rows that differ between seqs, delivered last page first, must never mix.
	for s in made:
		s.score = 5000 + s.score
	var newer := server.scoreboard_pages(me, 8)
	got.clear()
	for i in range(newer.size() - 1, -1, -1):
		link._on_scoreboard(1, newer[i])
	var last: Dictionary = got[-1] if not got.is_empty() else {}
	var all_new := not last.is_empty() and (last["players"] as Array).size() == 128
	for row in (last.get("players", []) as Array):
		all_new = all_new and int(row["score"]) >= 5000
	_check("reversed pages of a newer seq end as one board of only that seq", all_new and not last.has("partial"))
	_check("the early board (last page first) is marked partial", got.size() > 1 and got[0].has("partial"))

	for s in made:
		s.score -= 5000
	var newest := server.scoreboard_pages(me, 9)
	got.clear()
	for i in range(1, newest.size()):
		link._on_scoreboard(1, newest[i])
	var kept_rows := (got[-1]["players"] as Array).size() if not got.is_empty() else -1
	_check("page 0 lost: the older copy of it fills in, marked partial (%d rows)" % kept_rows,
		kept_rows == 128 and got[-1].has("partial"))
	link._sb_pages[0]["t"] = Time.get_ticks_msec() - 60000
	got.clear()
	link._on_scoreboard(1, server.scoreboard_pages(me, 10)[-1])
	var stale_rows := (got[-1]["players"] as Array).size() if not got.is_empty() else -1
	_check("a kept page older than the ttl is dropped (%d rows)" % stale_rows, stale_rows > 0 and stale_rows < 128)

	var other := made[1]
	# Seq 10 above replaced the cache: build 9 again, or a changed ping between the two builds fails this.
	newest = server.scoreboard_pages(me, 9)
	var viewer := server.scoreboard_pages(other, 9)
	_check("pages are built once per seq and shared; only `you` differs",
		viewer.size() == newest.size() and int(viewer[0]["you"]) == other.userid and int(newest[0]["you"]) == me.userid
		and viewer[-1] == newest[-1])

	var old_epoch: int = server._sb_epoch
	server._sb_epoch = old_epoch + 1
	got.clear()
	for p in server._build_scoreboard_pages(null, 1, 1100):
		link._on_scoreboard(1, p)
	_check("a seq reset under a new epoch is accepted", not got.is_empty() and int(got[-1]["seq"]) == 1)
	link._reset_scoreboard_state()
	_check("disconnect clears the held board and pages", link.scoreboard.is_empty() and link._sb_pages.is_empty())
	server._sb_epoch = old_epoch

	server.console.execute("sv_scoreboard_page_bytes 60000")
	var huge_worst := 0
	for p in server.scoreboard_pages(me, 12):
		huge_worst = maxi(huge_worst, var_to_bytes(p).size())
	_check("a page size over the datagram is refused (worst %d)" % huge_worst, huge_worst + 64 <= 1392)

	server.console.execute("sv_scoreboard_page_bytes 600")
	var small := server.scoreboard_pages(me, 7)
	_check("sv_scoreboard_page_bytes tunes the page size (%d then %d pages)" % [pages.size(), small.size()], small.size() > pages.size())
	server.console.execute("sv_scoreboard_page_bytes 1100")



func _test_input_caps() -> void:
	print("")
	_section("[input ceilings are settings: sv_max_ping_report]")

	_check("default keeps the old ceiling (60000 ms)", server.console.get_int("sv_max_ping_report", -1) == 60000)

	var p := _adopt(9100, "198.51.100.9:1", "Pinger")
	p.state = GSClientSession.State.SPAWNED
	server._on_ping(9100, {"ms": 5000})
	_check("a report inside the limit is kept", p.ping_ms == 5000)
	server._on_ping(9100, {"ms": 70000})
	_check("a report over the limit is refused, not clamped (%d)" % p.ping_ms, p.ping_ms == 5000)
	server._on_ping(9100, {"ms": -3})
	_check("a negative report is refused", p.ping_ms == 5000)
	server.console.execute("sv_max_ping_report 0")
	server._on_ping(9100, {"ms": 70000})
	_check("0 lifts the ping limit", p.ping_ms == 70000)
	server.console.execute("sv_max_ping_report 100")
	server._on_ping(9100, {"ms": 101})
	_check("a lowered limit refuses above it", p.ping_ms == 70000)
	server.console.execute("sv_max_ping_report -1")
	_check("a negative cvar value is refused and the old one stays", server.console.get_int("sv_max_ping_report", -1) == 100)
	server.console.execute("sv_max_ping_report 60000")
	server.release_session(p.peer_id)
	_done()


func _test_hard_caps() -> void:
	print("")
	_section("[hard caps are settings: envelope, rcon, notice, immunity]")
	var c := server.console

	# Defaults keep the old values.
	_check("default sv_envelope_max_kinds 512", c.get_int("sv_envelope_max_kinds", -1) == 512 and GSEnvelope.max_kinds == 512)
	_check("default sv_envelope_max_kind_bytes 64", c.get_int("sv_envelope_max_kind_bytes", -1) == 64 and GSEnvelope.max_kind_bytes == 64)
	_check("default rcon packet 4096, response 3500", c.get_int("sv_rcon_max_packet_bytes", -1) == 4096 and c.get_int("sv_rcon_max_response_bytes", -1) == 3500)
	_check("default notice text 160, id 64, data 65536", GSNotice.max_text == 160 and GSNotice.max_id == 64 and GSNotice.max_data_bytes == 65536)
	_check("default sv_max_immunity 100", c.get_int("sv_max_immunity", -1) == 100 and GSAdminFlags.max_immunity == 100)

	_check_envelope_caps(c)
	_check_rcon_caps(c)

	# Notice.
	_check("text of exactly the limit is kept", GSNotice.make(&"", "y".repeat(160)).text.length() == 160)
	_check("text over the limit is cut", GSNotice.make(&"", "y".repeat(161)).text.length() == 160)
	c.execute("sv_notice_max_text 0")
	_check("0 lifts the notice text limit", GSNotice.make(&"", "y".repeat(500)).text.length() == 500)
	c.execute("sv_notice_max_text -1")
	_check("a negative notice limit is refused", GSNotice.max_text == 0)
	c.execute("sv_notice_max_id 4")
	_check("a shorter cue limit cuts the cue", String(GSNotice.make(&"abcdefgh", "t").cue) == "abcd")
	c.execute("sv_notice_max_id 0")
	_check("0 lifts the cue limit", String(GSNotice.make(&"abcdefgh", "t").cue) == "abcdefgh")
	_check("a 32 KiB menu offer is kept by default", not GSNotice.make(&"", "", -1.0, &"x", {"offer": "x".repeat(32768)}).data.is_empty())
	var big := {"big": "x".repeat(GSNotice.MAX_DATA_BYTES)}
	_check("data over the limit is dropped", GSNotice.make(&"", "", -1.0, &"x", big).data.is_empty())
	c.execute("sv_notice_max_data_bytes 0")
	_check("0 lifts the data limit", not GSNotice.make(&"", "", -1.0, &"x", big).data.is_empty())
	_check("set_limits refuses a negative", not GSNotice.set_limits(1, 1, -1) and GSNotice.max_data_bytes == 0)
	c.execute("sv_notice_max_text 160")
	c.execute("sv_notice_max_id 64")
	c.execute("sv_notice_max_data_bytes %d" % GSNotice.MAX_DATA_BYTES)

	# Immunity.
	var admins := server.admins
	_check("immunity 100 is inside the limit", admins.set_admin("caps:a", GSAdminFlags.parse("kick"), 100).ok)
	_check("immunity 101 is refused, not clamped", not admins.set_admin("caps:b", GSAdminFlags.parse("kick"), 101).ok)
	_check("a negative immunity is refused", not admins.set_group("caps_g", GSAdminFlags.parse("kick"), -1).ok)
	c.execute("sv_max_immunity 0")
	_check("0 lifts the immunity limit", admins.set_admin("caps:c", GSAdminFlags.parse("kick"), 5000).ok)
	_check("root then outranks any immunity", GSAdminFlags.root_immunity() > 5000)
	c.execute("sv_max_immunity -1")
	_check("a negative immunity limit is refused", c.get_int("sv_max_immunity", -1) == 0)
	c.execute("sv_max_immunity 100")
	admins.remove_admin("caps:a")
	admins.remove_admin("caps:c")
	_done()


func _check_envelope_caps(c: GSConsole) -> void:
	# Envelope.
	var names := []
	for i in 512:
		names.append("k%d" % i)
	var env := GSEnvelope.new()
	_check("512 kinds is inside the limit", env.adopt(9200, {"kinds": names, "required": []}, true).ok)
	names.append("one_more")
	_check("513 kinds is refused", not env.adopt(9201, {"kinds": names, "required": []}, true).ok)
	c.execute("sv_envelope_max_kinds 0")
	_check("0 lifts the kind count limit", env.adopt(9202, {"kinds": names, "required": []}, true).ok)
	c.execute("sv_envelope_max_kinds 600")
	_check("a raised kind limit takes effect", GSEnvelope.max_kinds == 600)
	c.execute("sv_envelope_max_kinds -1")
	_check("a negative kind limit is refused, the old one stays", c.get_int("sv_envelope_max_kinds", -1) == 600 and GSEnvelope.max_kinds == 600)
	_check("set_limits refuses a negative", not GSEnvelope.set_limits(-1, 64) and GSEnvelope.max_kinds == 600)
	var long_kind := "x".repeat(65)
	_check("a 64-byte kind name is kept", GSEnvelope._names(["x".repeat(64)]).size() == 1)
	_check("a 65-byte kind name is skipped", GSEnvelope._names([long_kind]).is_empty())
	c.execute("sv_envelope_max_kind_bytes 0")
	_check("0 lifts the kind name limit", GSEnvelope._names([long_kind]).size() == 1)
	c.execute("sv_envelope_max_kinds 512")
	c.execute("sv_envelope_max_kind_bytes 64")


func _check_rcon_caps(c: GSConsole) -> void:
	# RCON.
	var rcon := GSRconServer.new()
	rcon.server = server
	_check("rcon limits read the cvars", rcon.packet_limit_bytes() == 4096 and rcon.response_limit_bytes() == 3500)
	c.execute("sv_rcon_max_response_bytes 10")
	_check("a lowered response limit is read", rcon.response_limit_bytes() == 10)
	_check("a long line is cut at the limit", GSRconServer._split_to_byte_limit("x".repeat(25), 10).size() == 3)
	_check("0 response limit never cuts", GSRconServer._split_to_byte_limit("x".repeat(9000), 0).size() == 1)
	c.execute("sv_rcon_max_packet_bytes 0")
	_check("0 lifts the packet limit", rcon.packet_limit_bytes() == 0)
	c.execute("sv_rcon_max_packet_bytes -5")
	_check("a negative packet limit is refused", rcon.packet_limit_bytes() == 0)
	c.execute("sv_rcon_max_packet_bytes 4096")
	c.execute("sv_rcon_max_response_bytes 3500")
	rcon.free()


func _test_targeting() -> void:
	print("")
	_section("[targeting a player]")

	var alpha := _adopt(911, "203.0.113.30:1", "Alpha")
	var alphabet := _adopt(912, "203.0.113.31:1", "Alphabet")
	var bob := _adopt(913, "203.0.113.30:2", "Bob")

	_named(alpha, "backbone:alpha", "alpha_the_first")
	_named(alphabet, "backbone:alphabet", "letters")
	_named(bob, "backbone:bob", "bobby")

	# The exact forms must beat the substring one, or a player whose whole name is
	# another player's prefix cannot be named at all.
	var by_name := server.find_sessions("Alpha")
	_check("an exact name wins outright", by_name.size() == 1 and by_name[0] == alpha)
	_check("case does not matter", server.find_sessions("alpha").size() == 1)
	_check("a substring matches several", server.find_sessions("alph").size() == 2)

	var by_username := server.find_sessions("alpha_the_first")
	_check(
		"a username resolves",
		by_username.size() == 1 and by_username[0] == alpha
	)
	var by_uid := server.find_sessions("backbone:bob")
	_check("an account id resolves", by_uid.size() == 1 and by_uid[0] == bob)
	_check("a userid resolves", server.find_sessions("912")[0] == alphabet)
	_check("a #userid resolves", server.find_sessions("#913")[0] == bob)

	# An address is a household. Returning one of the people at it without saying so is
	# how the wrong player gets removed.
	var by_address := server.find_sessions("ip:203.0.113.30")
	_check("an address matches everybody behind it", by_address.size() == 2)

	_check("@me is the caller", server.find_sessions("@me", bob)[0] == bob)
	_check("@me with no caller matches nobody", server.find_sessions("@me").is_empty())
	_check("nothing matches nothing", server.find_sessions("nobody-here").is_empty())

	# Immunity is checked on the way through resolve_target, from chat as well as here.
	var ctx := GSCmdContext.new()
	ctx.permissions = PackedStringArray([GSAdminFlags.KICK])
	ctx.immunity = 10
	alphabet.immunity = 50

	_check(
		"a target with higher immunity is refused",
		not server.resolve_target(ctx, "Alphabet").ok
	)
	_check("an ambiguous target is refused", not server.resolve_target(ctx, "alph").ok)
	_check("a clear target resolves", server.resolve_target(ctx, "Bob").ok)

	# whois is what makes the rest usable: it is where an admin reads the account id an
	# appeal will name.
	var whois := _run("whois Bob")
	_check("whois shows the account", whois.contains("backbone:bob"))
	_check("whois shows the username", whois.contains("bobby"))
	_check("whois shows the address", whois.contains("203.0.113.30"))

	server.release_session(alpha.peer_id)
	server.release_session(alphabet.peer_id)
	server.release_session(bob.peer_id)
	_done()

## A session the server did not get from a socket. Userid and peer id are the same number
## here so checks read clearly; on a real server they are unrelated.
