@tool
class_name GSBanManager
extends Node

## Bans by account (precise, but a guest returns as another guest) and by address (catches
## households and shared NATs, defeated by a router reboot), with durations and an audit trail.
## Checked before authentication (address) and right after (account): refuse, not admit-then-drop.

const CHANNEL := "bans"
const SERVICE := &"gs_ban_manager"

## Stored format version.
const FORMAT_VERSION := 1

## Emitted when a ban is added.
signal ban_added(ban: Dictionary)

## Emitted when a ban is lifted.
signal ban_removed(key: String)

@export var config: GSServerConfig = null

## Where bans are persisted; a JSON file by default. Assign a [GSBanStore] subclass to share
## one ban list across several servers.
@export var store: GSBanStore = null

## Audit log, if one is attached. Every ban and unban is recorded there too.
var audit: GSAuditLog = null

var _refresh_timer: Timer = null

## key -> ban dictionary. Keys are [code]uid:<uid>[/code] or [code]ip:<address>[/code].
var _bans: Dictionary = {}

var _dirty: bool = false
var _sweep_timer: Timer = null


func _ready() -> void:
	if Engine.is_editor_hint():
		return

	GSRegistry.register(SERVICE, self)

	if config != null:
		await load_bans()

	# Expired bans are dropped periodically so the file does not grow without
	# bound, but expiry is also checked on read — a ban that has expired but not
	# been swept must not still block anyone.
	_sweep_timer = Timer.new()
	_sweep_timer.wait_time = 300.0
	_sweep_timer.autostart = true
	_sweep_timer.timeout.connect(_sweep)
	add_child(_sweep_timer)


func _exit_tree() -> void:
	if _dirty:
		save_bans()
	GSRegistry.unregister_instance(SERVICE, self)



static func uid_key(uid: String) -> String:
	return "uid:%s" % uid


static func ip_key(address: String) -> String:
	return "ip:%s" % normalise_address(address)


## Key of the guests-only address ban a banned account leaves behind.
static func guest_ip_key(address: String) -> String:
	return "gip:%s" % normalise_address(address)


## Strips a port and normalises an address, so a ban on [code]1.2.3.4[/code] matches
## [code]1.2.3.4:51234[/code] in any IPv6 form.
static func normalise_address(address: String) -> String:
	var parts := GSTransport.normalise_address(address, 0)
	var host := str(parts["host"])
	return host if host != "" else address



## Whether an account is banned. Returns the ban when it is.
func check_uid(uid: String) -> GSResult:
	if uid == "":
		return GSResult.success(null)
	return _check(uid_key(uid))


## Whether an address is banned.
func check_address(address: String) -> GSResult:
	if address == "":
		return GSResult.success(null)
	return _check(ip_key(address))


## Checks both for a session that has just authenticated. A failure carries a player-facing
## message, including when a temporary ban lifts.
func check_session(session: GSClientSession) -> GSResult:
	var by_address := check_address(session.address)
	if not by_address.ok:
		return by_address

	var by_uid := check_uid(session.uid())
	if not by_uid.ok:
		return by_uid

	# A guest is a new identity every device id, so a banned account would walk back in as one.
	if not session.is_account() and session.address != "":
		return _check(guest_ip_key(session.address))

	return GSResult.success(null)


## Whether guests from [param address] are already refused by a banned account's guest ban.
func guests_refused_at(address: String) -> bool:
	return not _check(guest_ip_key(address)).ok


func _check(key: String) -> GSResult:
	if not _bans.has(key):
		return GSResult.success(null)

	var ban: Dictionary = _bans[key]
	var expires := int(ban.get("expires_at", 0))

	if expires > 0 and int(Time.get_unix_time_from_system()) >= expires:
		# Expired. Dropped on read so it cannot block anyone even if the sweep has
		# not run.
		_bans.erase(key)
		_dirty = true
		return GSResult.success(null)

	var err := GSError.make(
		GSError.CODE_FORBIDDEN,
		_player_message(ban),
		"ban %s, reason: %s" % [key, str(ban.get("reason", ""))]
	)
	err.context = ban

	return GSResult.failure(err)


## The message shown to the banned player, with the remaining time for a temporary ban: one
## who does not know how long it lasts keeps reconnecting.
func _player_message(ban: Dictionary) -> String:
	var reason := str(ban.get("reason", ""))
	var expires := int(ban.get("expires_at", 0))

	if expires <= 0:
		if reason != "":
			return "You are banned from this server: %s" % reason
		return "You are banned from this server."

	var remaining := expires - int(Time.get_unix_time_from_system())
	var window := format_duration(maxi(0, remaining))

	if reason != "":
		return "You are banned for %s: %s" % [window, reason]
	return "You are banned for %s." % window



## Bans an account. [param duration_sec] 0 is permanent; [param by] is the admin's label,
## recorded in the ban and the audit log.
func ban_uid(
	uid: String,
	reason: String,
	duration_sec: int = 0,
	by: String = "console",
	name: String = ""
) -> GSResult:
	if uid.strip_edges() == "":
		return GSResult.fail(
			GSError.CODE_INVALID,
			"Cannot ban without an account id.",
			"the player may be a guest; ban their address instead"
		)

	return await _add(uid_key(uid), {
		"kind": "uid",
		"target": uid,
		"name": name,
		"reason": reason,
		"by": by,
		"created_at": int(Time.get_unix_time_from_system()),
		"expires_at": _expiry(duration_sec),
		"duration_sec": duration_sec,
	})


## Bans an address: catches everybody behind it, so prefer [method ban_uid] for accounts.
func ban_address(
	address: String,
	reason: String,
	duration_sec: int = 0,
	by: String = "console",
	name: String = ""
) -> GSResult:
	var host := normalise_address(address)

	if host == "":
		return GSResult.fail(GSError.CODE_INVALID, "No address given.")

	# Banning loopback locks the operator out of their own listen server and is
	# almost always a mistyped argument.
	if host == "127.0.0.1" or host == "::1" or host == "localhost":
		return GSResult.fail(
			GSError.CODE_INVALID,
			"Refusing to ban the loopback address.",
			"this would lock out local connections"
		)

	return await _add(ip_key(host), {
		"kind": "ip",
		"target": host,
		"name": name,
		"reason": reason,
		"by": by,
		"created_at": int(Time.get_unix_time_from_system()),
		"expires_at": _expiry(duration_sec),
		"duration_sec": duration_sec,
	})


## Bans a connected session by account, falling back to address; the entry point for a `ban`
## command, and says which it did.
func ban_session(
	session: GSClientSession,
	reason: String,
	duration_sec: int = 0,
	by: String = "console"
) -> GSResult:
	var uid := session.uid()

	if session.is_account() and uid != "":
		var res := await ban_uid(uid, reason, duration_sec, by, session.display_name)
		if res.ok:
			await ban_guests_at(session.address, uid, reason, duration_sec, by, session.display_name)
		return res

	GSLog.info(
		CHANNEL,
		"no account to ban; banning the address instead",
		{"user": session.label()}
	)

	return await ban_address(
		session.address, reason, duration_sec, by, session.display_name
	)


## Refuses guests (not accounts) from the banned account's address, capped by
## [member GSServerConfig.guest_ban_max_sec] since a NAT shares the address with innocents.
func ban_guests_at(
	address: String, uid: String, reason: String, duration_sec: int, by: String, name: String
) -> void:
	if config != null and not config.ban_guests_with_account:
		return

	var host := normalise_address(address)
	if host == "" or host == "127.0.0.1" or host == "::1" or host == "localhost":
		return

	var cap := config.guest_ban_max_sec if config != null else 604800
	if cap > 0 and (duration_sec <= 0 or duration_sec > cap):
		duration_sec = cap

	# Never shortened: a second banned account here must not free the first one's guests early.
	var key := guest_ip_key(host)
	if guests_refused_at(host):
		var until := int((_bans[key] as Dictionary).get("expires_at", 0))
		var wanted := _expiry(duration_sec)
		if until == 0 or (wanted > 0 and until > wanted):
			return

	await _add(key, {
		"kind": "guest_ip",
		"target": host,
		"linked_uid": uid,
		"name": name,
		"reason": reason,
		"by": by,
		"created_at": int(Time.get_unix_time_from_system()),
		"expires_at": _expiry(duration_sec),
		"duration_sec": duration_sec,
	})


func _add(key: String, ban: Dictionary) -> GSResult:
	# A read-only store must refuse before anything is recorded, or the ban appears
	# to work locally and vanishes on the next refresh.
	var written := await _store().put(key, ban)
	if not written.ok:
		return written.wrap("Could not record the ban.")

	var existing := _bans.has(key)
	_bans[key] = ban
	_dirty = true

	GSLog.info(
		CHANNEL,
		"ban updated" if existing else "ban added",
		{
			"key": key,
			"reason": ban["reason"],
			"by": ban["by"],
			"duration": "permanent" if int(ban["expires_at"]) == 0
				else format_duration(int(ban["duration_sec"])),
		}
	)

	if audit != null:
		audit.record("ban", str(ban["by"]), key, {
			"reason": ban["reason"],
			"duration_sec": ban["duration_sec"],
			"name": ban.get("name", ""),
		})

	_save_or_log()
	ban_added.emit(ban)

	return GSResult.success(ban)


static func _expiry(duration_sec: int) -> int:
	if duration_sec <= 0:
		return 0
	return int(Time.get_unix_time_from_system()) + duration_sec



## Lifts a ban by its key, or by a bare uid or address (a list shows keys, an appeal has a uid).
func unban(key_or_target: String, by: String = "console") -> GSResult:
	var candidates := PackedStringArray([
		key_or_target,
		uid_key(key_or_target),
		ip_key(key_or_target),
		guest_ip_key(key_or_target),
	])

	for key in candidates:
		if _bans.has(key):
			var removed := await _store().remove(key)
			if not removed.ok:
				return removed.wrap("Could not lift the ban.")

			_bans.erase(key)
			_dirty = true

			if key.begins_with("uid:"):
				await lift_guest_bans(key.substr(4))

			GSLog.info(CHANNEL, "ban lifted", {"key": key, "by": by})

			if audit != null:
				audit.record("unban", by, key, {})

			_save_or_log()
			ban_removed.emit(key)

			return GSResult.success(key)

	return GSResult.fail(
		GSError.CODE_INVALID, "No ban found for '%s'." % key_or_target
	)


## Lifts the guests-only address bans left behind by banning [param uid].
func lift_guest_bans(uid: String) -> void:
	var lifted := false
	for k in _bans.keys():
		var ban: Dictionary = _bans[k]
		if str(ban.get("kind", "")) == "guest_ip" and str(ban.get("linked_uid", "")) == uid:
			if (await _store().remove(k)).ok:
				_bans.erase(k)
				lifted = true
	if lifted:
		_dirty = true
		_save_or_log()


## Removes expired bans from the in-memory set. Local only: a shared [GSBanStore] owns its
## expiry. Expired bans are refused on read regardless; see [method _check].
func _sweep() -> void:
	var now := int(Time.get_unix_time_from_system())
	var expired: Array = []

	for key in _bans:
		var expires := int((_bans[key] as Dictionary).get("expires_at", 0))
		if expires > 0 and now >= expires:
			expired.append(key)

	if expired.is_empty():
		return

	for key in expired:
		_bans.erase(key)

	_dirty = true
	_save_or_log()

	GSLog.debug(CHANNEL, "expired bans removed", {"count": expired.size()})



## The store, creating the default file store if none was assigned.
func _store() -> GSBanStore:
	if store == null:
		store = GSBanStore.FileStore.new(config.bans_path)
	return store


func load_bans() -> GSResult:
	var loaded := await _store().load_bans()

	if not loaded.ok:
		# A ban list that cannot be read must be loud, and must NOT clear what is
		# already in force — silently starting with no bans readmits everyone who
		# was ever removed. Keeping the previous set is the safe failure.
		GSLog.error(
			CHANNEL,
			"could not load the ban list; keeping %d ban(s) already in force"
				% _bans.size(),
			{"store": _store().store_name(), "detail": loaded.error.detail}
		)
		return loaded

	_bans = loaded.value

	GSLog.info(
		CHANNEL,
		"bans loaded",
		{"count": _bans.size(), "store": _store().store_name()}
	)

	return GSResult.success(_bans.size())


## Re-reads bans changed elsewhere. Only meaningful for a shared store.
func refresh_bans() -> GSResult:
	var refreshed := await _store().refresh()

	if not refreshed.ok:
		GSLog.warn(
			CHANNEL,
			"ban refresh failed; keeping the current list",
			{"detail": refreshed.error.message}
		)
		return refreshed

	var before := _bans.size()
	_bans = refreshed.value

	if _bans.size() != before:
		GSLog.info(
			CHANNEL,
			"ban list changed",
			{"was": before, "now": _bans.size()}
		)

	return GSResult.success(_bans.size())


## True while a change to the list has not reached disk, so a restart would undo it.
# hot-script: rules ban bookkeeping
func is_unsaved() -> bool:
	return _dirty


func _save_or_log() -> void:
	var saved := save_bans()
	if not saved.ok:
		GSLog.error(CHANNEL, "could not save the ban list; the change will not survive a restart", {
			"detail": saved.error.message,
		})


func save_bans() -> GSResult:
	var target := _store()

	# The file store owns the whole document, so it is written wholesale; a custom
	# store persisted each ban as it was made and has nothing left to do here.
	if target is GSBanStore.FileStore:
		var written := (target as GSBanStore.FileStore).write_all(_bans)
		if written.ok:
			_dirty = false
		return written

	_dirty = false
	return GSResult.success(_bans.size())



func count() -> int:
	return _bans.size()


func all_bans() -> Dictionary:
	return _bans


## Bans matching a substring of target, name or reason.
func search(query: String) -> Array:
	var out: Array = []
	var needle := query.to_lower()

	for key in _bans:
		var ban: Dictionary = _bans[key]
		var haystack := "%s %s %s" % [
			str(ban.get("target", "")),
			str(ban.get("name", "")),
			str(ban.get("reason", "")),
		]
		if haystack.to_lower().contains(needle):
			out.append(ban)

	return out


## A duration in a form an operator reads without counting zeroes.
static func format_duration(seconds: int) -> String:
	if seconds <= 0:
		return "permanent"
	if seconds < 60:
		return "%ds" % seconds
	if seconds < 3600:
		return "%dm" % (seconds / 60)
	if seconds < 86400:
		return "%dh" % (seconds / 3600)
	return "%dd" % (seconds / 86400)


## Parses a duration like [code]30m[/code], [code]2h[/code], [code]7d[/code]. A bare number is
## minutes; [code]0[/code] and [code]perm[/code] are permanent.
static func parse_duration(text: String) -> int:
	var s := text.strip_edges().to_lower()

	if s == "" or s == "0" or s == "perm" or s == "permanent" or s == "forever":
		return 0

	if s.is_valid_int():
		return s.to_int() * 60

	var unit := s[s.length() - 1]
	var value := s.substr(0, s.length() - 1)

	if not value.is_valid_float():
		return -1

	var n := value.to_float()

	match unit:
		"s": return int(n)
		"m": return int(n * 60.0)
		"h": return int(n * 3600.0)
		"d": return int(n * 86400.0)
		"w": return int(n * 604800.0)
		_: return -1


func describe_lines() -> PackedStringArray:
	var out := PackedStringArray()

	if _bans.is_empty():
		out.append("no bans")
		return out

	var now := int(Time.get_unix_time_from_system())

	for key in _bans:
		var ban: Dictionary = _bans[key]
		var expires := int(ban.get("expires_at", 0))
		var remaining := "permanent" if expires == 0 else format_duration(
			maxi(0, expires - now)
		)

		out.append("%-40s %-10s %-16s %s" % [
			key,
			remaining,
			str(ban.get("by", "")).substr(0, 16),
			str(ban.get("reason", "")),
		])

	return out
