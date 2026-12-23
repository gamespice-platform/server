@tool
extends "res://addons/gs_server/server/gs_server_teardown.gd"

## Address and identity admission, ban enforcement and the query host of [GSServer].

## Plugs a query responder (GameSpice Server Query's [code]GSQueryHost[/code], duck-typed) into this server.
## Opened once the server is running, or at once when it attaches later, as a runtime-loaded module does.
## See [member query_host].
func attach_query_host(host: Object) -> GSResult:
	if host == null:
		return GSResult.fail(GSError.CODE_INVALID, "A query host cannot be null.")

	if not host.has_method("open"):
		return GSResult.fail(
			GSError.CODE_INVALID,
			"A query host needs an open() method.",
			"got a %s" % host.get_class()
		)

	if query_host != null and query_host != host:
		# Two responders would bind the same port, and the second failure would be
		# reported as a bind error rather than as the configuration mistake it is.
		return GSResult.fail(
			GSError.CODE_STATE,
			"This server already has a query host.",
			"attached: %s" % query_host.get_class()
		)

	query_host = host

	# An empty server hibernates from boot, and must still answer queries.
	if state == State.RUNNING or state == State.HIBERNATING:
		return host.call("open") as GSResult

	return GSResult.success(host)


## Opens the attached query host, if there is one. Called once the server is up.
func _open_query_host() -> void:
	if query_host == null or not is_instance_valid(query_host):
		return

	var opened := query_host.call("open") as GSResult

	if opened != null and not opened.ok:
		# Warned, never fatal. A server that is running and unlisted is worth far
		# more than one that refused to boot because a query port was taken.
		GSLog.warn(
			CHANNEL,
			"the query host could not open its listeners",
			{"detail": opened.error.message}
		)


## Whether a peer at [param address] may connect at all, before a session exists: the ban list, an
## optional external ban source and the per-address limit.
## The identity half is [method check_identity_admission].
func check_address_admission(address: String) -> GSResult:
	if bans != null:
		var banned := bans.check_address(address)
		if not banned.ok:
			return banned

	var source := _ban_source()
	if source != null:
		var external: Variant = source.call("check_admission", "", address)
		if external is GSResult and not (external as GSResult).ok:
			return external

	if address_guard != null:
		var allowed := address_guard.check(address, addresses_in_use())
		if not allowed.ok:
			return allowed

	return GSResult.success(null)


## Whether an authenticated session may stay.
##
## Checks the account and the address: a client connected before a ban has passed only the address half.
func check_identity_admission(session: GSClientSession) -> GSResult:
	if session == null:
		return GSResult.fail(GSError.CODE_INVALID, "No session.")

	if bans != null:
		var banned := bans.check_session(session)
		if not banned.ok:
			return banned

	var source := _ban_source()
	if source != null:
		var external: Variant = source.call(
			"check_admission", session.uid(), session.address
		)
		if external is GSResult and not (external as GSResult).ok:
			return external

	return GSResult.success(null)


## Refuses guests from the address a banned account just tried from: it may have been banned
## while offline, or have moved since, and would otherwise walk back in as a guest.
func _ban_guests_behind(session: GSClientSession) -> void:
	if bans == null or not session.is_account() or bans.guests_refused_at(session.address):
		return

	var refused := bans.check_uid(session.uid())
	if refused.ok:
		return

	var ban: Dictionary = refused.error.context  # perf-lint: allow untyped_array an error context is untyped
	var expires := int(ban.get("expires_at", 0))
	var duration := 0
	if expires > 0:
		duration = maxi(1, expires - int(Time.get_unix_time_from_system()))
	await bans.ban_guests_at(
		session.address, session.uid(), str(ban.get("reason", "")), duration,  # perf-lint: allow string_build once a refused join
		str(ban.get("by", "")), session.display_name  # perf-lint: allow string_build once a refused join
	)


## Follows the external ban source's [code]punished[/code] and [code]revoked[/code] signals so its
## account bans get the same guests-only address ban as [method GSBanManager.ban_session].
func watch_ban_source() -> void:
	var bus := GSRegistry.signals()
	if not bus.service_registered.is_connected(_on_service_registered):
		bus.service_registered.connect(_on_service_registered)
	_hook_ban_source(GSRegistry.get_service(BAN_SOURCE))


func _on_service_registered(service_name: StringName, instance: Object) -> void:
	if service_name == BAN_SOURCE:
		_hook_ban_source(instance)


func _hook_ban_source(source: Object) -> void:
	if source == null or not source.has_signal("punished") or not source.has_signal("revoked"):
		return
	if not source.is_connected("punished", _on_source_punished):
		source.connect("punished", _on_source_punished)
		source.connect("revoked", _on_source_revoked)


func _source_uid(punishment: Object) -> String:
	if punishment == null or int(punishment.get("kind")) != 0:
		return ""
	var subject := str(punishment.get("subject"))
	if subject.begins_with("ip:"):
		return ""
	return subject.trim_prefix("uid:")


func _on_source_punished(punishment: Object) -> void:
	var uid := _source_uid(punishment)
	if uid == "" or bans == null:
		return
	var expires := int(punishment.get("expires_at"))
	var duration := 0
	if expires > 0:
		duration = maxi(1, expires - int(Time.get_unix_time_from_system()))
	for session in sessions():
		if session.is_account() and session.uid().trim_prefix("uid:") == uid:
			await bans.ban_guests_at(
				session.address, uid, str(punishment.get("reason")), duration,
				str(punishment.get("issuer")), session.display_name
			)


func _on_source_revoked(punishment: Object, _by: String) -> void:
	var uid := _source_uid(punishment)
	if uid != "" and bans != null:
		await bans.lift_guest_bans(uid)


## An externally registered ban list ([code]gs_ban_source[/code], from GameSpice Moderation), or null.
## Checked, not assumed: a registration that cannot answer the method is reported once, loudly,
## instead of silently skipped.
func _ban_source() -> Object:
	var source := GSRegistry.get_service(BAN_SOURCE)

	if source == null:
		return null

	if not source.has_method("check_admission"):
		if not _warned_about_ban_source:
			_warned_about_ban_source = true
			GSLog.error(
				CHANNEL,
				"a gs_ban_source is registered but cannot answer check_admission(uid, address); "
				+ "its bans are enforced by nothing",
				{"service": str(source)}
			)
		return null

	return source


## Re-checks every connected player against the ban list and removes those now banned.
##
## Otherwise a ban against somebody connected takes effect only on their next join. Returns how many were removed.
func enforce_bans(reason: String = "") -> int:
	var removed := 0

	for session in sessions():
		if not session.is_active():
			continue

		var admitted := check_identity_admission(session)
		if admitted.ok:
			continue

		kick(session, reason if reason != "" else admitted.error.message)
		removed += 1

	return removed
