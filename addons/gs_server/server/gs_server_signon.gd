@tool
extends "res://addons/gs_server/server/gs_server_admission.gd"

## Handshake, PROFILE stage, authentication and content sync of [GSServer].

## A client that has not answered its challenge is asked again this often, this many times.
const CHALLENGE_RETRY_SEC := 3.0
const CHALLENGE_RETRIES := 3


## A client's answer to the challenge. The one unauthenticated entry point, so everything it
## touches is bounded: fields are validated, the password compare is constant-time, and a failure
## closes the connection.
func _on_credentials(peer_id: int, payload: Dictionary) -> void:
	var session: GSClientSession = _sessions.get(peer_id)

	if session == null:
		return

	session.touch()

	if session.credentials_seen:
		# A re-challenge crossed the first answer; the first is already being handled.
		return
	if session.state == GSClientSession.State.AUTHENTICATING:
		session.credentials_seen = true

	if session.state != GSClientSession.State.AUTHENTICATING:
		GSLog.warn(
			CHANNEL,
			"credentials submitted in the wrong state",
			{"userid": session.userid, "state": session.state_name()}
		)
		return

	if not _accept_hello(session, peer_id, payload):
		return

	if _password_refused(session, payload):
		return

	var identity := await _authenticate(session, payload)

	if identity == null or not session.is_active():
		return

	session.identity = identity

	if admins != null:
		admins.resolve(session)

	var admitted := check_identity_admission(session)
	if not admitted.ok:
		GSLog.info(
			CHANNEL,
			"banned player refused",
			{"user": session.label(), "why": admitted.error.detail}
		)
		_reject_session(session, admitted.error.message)
		await _ban_guests_behind(session)
		return

	_take_seat(session)

	if not _claim_slot(session):
		return

	if identity.has_method("get"):
		var name_value: Variant = identity.get("display_name")
		if name_value != null and str(name_value) != "":
			session.display_name = str(name_value)

	GSLog.info(
		CHANNEL,
		"client authenticated",
		{
			"user": session.label(),
			"admin": session.is_admin(),
			"immunity": session.immunity,
		}
	)

	_enter_profile(session)


## False (and the session rejected) when the client's protocol or platform is refused.
func _accept_hello(session: GSClientSession, peer_id: int, payload: Dictionary) -> bool:
	# First, so a client too old to play reads "needs a newer game client" instead of
	# waiting out an auth timeout.
	var compatible := envelope.adopt(peer_id, payload.get("kinds"), true)
	if not compatible.ok:
		GSLog.info(CHANNEL, "client refused: it cannot speak this server's protocol", {
			"userid": session.userid,
			"from": session.address,
			"why": compatible.error.message,
			"detail": compatible.error.detail,
		})
		_reject_session(session, compatible.error.message, compatible.error)
		return false

	var requested_name := str(payload.get("name", "")).strip_edges()
	var max_name := console.get_int("sv_max_name_length", 32)
	if requested_name != "" and max_name > 0 and requested_name.length() > max_name:
		GSLog.info(CHANNEL, "client name refused: past sv_max_name_length, it keeps its default name", {
			"userid": session.userid,
			"length": requested_name.length(),
			"limit": max_name,
		})
	elif requested_name != "":
		session.display_name = requested_name

	# Before the password and authentication: no sign-in round trip for a refused platform.
	session.platform = str(payload.get("platform", "")).strip_edges().to_lower()
	var platform_refusal := platform_refusal_for(session.platform)
	if platform_refusal != "":
		GSLog.info(CHANNEL, "client refused: this server does not take its platform", {
			"userid": session.userid,
			"from": session.address,
			"platform": session.platform,
		})
		_reject_session(session, platform_refusal)
		return false
	return true


## address -> wrong join passwords left to it.
var _password_limiter: GSRateLimiter = null


## Null when unlimited.
# hot-script: rules sign-on check
func _password_guesses() -> GSRateLimiter:
	var allowed := config.join_password_max_failures
	var window := config.join_password_lockout_sec
	if allowed <= 0 or window <= 0.0:
		return null
	if _password_limiter == null:
		_password_limiter = GSRateLimiter.new(float(allowed) / window, float(allowed))
		_password_limiter.idle_eviction_sec = window
	return _password_limiter


## True (and the session rejected) when the server has a password and the payload's differs.
## Checked before authentication so an unauthenticated client cannot probe the auth path.
# hot-script: rules sign-on check
func _password_refused(session: GSClientSession, payload: Dictionary) -> bool:
	var server_password := _cv_password.get_string()
	if server_password == "":
		return false
	var host := GSBanManager.normalise_address(session.address)
	var guesses := _password_guesses()
	if guesses != null and not guesses.peek(host):
		_reject_session(session, "Too many wrong passwords. Try again later.")
		return true
	var supplied := str(payload.get("password", ""))
	if GSHash.constant_time_equal(supplied.to_utf8_buffer(), server_password.to_utf8_buffer()):
		return false
	if guesses != null:
		guesses.allow(host)
	GSLog.info(CHANNEL, "wrong server password", {"userid": session.userid, "from": session.address})
	_reject_session(session, "Incorrect server password.")
	return true


## Puts an authenticated session in [constant GSClientSession.State.PROFILE] and lets it
## through at once unless something holds it. A stage, not a spawn hook: it is the last point at
## which a refusal takes nothing back. Holders claim it synchronously from [signal client_state_changed].
# hot-script: rules sign-on stage
func _enter_profile(session: GSClientSession) -> void:
	# The credentials handler awaited authentication; the player may have gone meanwhile.
	if not session.is_active():
		return

	if not session.transition_to(GSClientSession.State.PROFILE):
		return

	_restore_silence(session)

	client_state_changed.emit(session)

	# A holder may already have released, or refused, from inside its handler: a module
	# that decides synchronously. Only a session still in the stage with nobody holding
	# it moves on here, so it is never advanced twice.
	if session.state == GSClientSession.State.PROFILE and session.profile_holds.is_empty():
		_advance_to_content(session)
		return

	if session.state == GSClientSession.State.PROFILE:
		GSLog.debug(CHANNEL, "client held in the profile stage", {
			"user": session.label(),
			"by": ", ".join(session.profile_holds),
		})


## Holds [param session] in the PROFILE stage until [param holder] releases it.
## False, holding nothing, when the session is past PROFILE. Call it from a [signal client_state_changed]
## handler before awaiting; the stage has its own deadline, [member GSServerConfig.profile_timeout_sec].
func hold_profile(session: GSClientSession, holder: String) -> bool:
	if session == null or not session.is_active():
		return false
	if session.state != GSClientSession.State.PROFILE:
		return false
	if holder == "":
		push_error("hold_profile needs a holder name, so it can be released")
		return false
	if not session.profile_holds.has(holder):
		session.profile_holds.append(holder)
	return true


## Releases [param holder]'s hold. The last release sends the player on to content.
## Safe for a session that has left the stage, been refused or gone.
func release_profile(session: GSClientSession, holder: String) -> void:
	if session == null or session.state != GSClientSession.State.PROFILE:
		return

	var at := session.profile_holds.find(holder)
	if at < 0:
		return
	session.profile_holds.remove_at(at)

	if session.profile_holds.is_empty() and session.is_active():
		_advance_to_content(session)


## Refuses a player still in the PROFILE stage: they are told [param reason] and never appear.
## False when the session is past PROFILE and has to be kicked instead. A refusal, not a kick: the
## session is REJECTED, with no kicked event and no leave line, because nobody saw them join.
func refuse_profile(session: GSClientSession, reason: String, why: GSError = null) -> bool:
	if session == null or not session.is_active():
		return false
	if session.state != GSClientSession.State.PROFILE:
		return false

	GSLog.info(CHANNEL, "client refused in the profile stage", {
		"user": session.label(),
		"reason": reason,
	})
	_reject_session(session, reason, why)
	return true


## The sentence a client of [param platform] is refused with, or "" to admit it.
## A client naming no platform, or an unrecognised one, is admitted: this is an owner's switch,
## not a whitelist, and old builds send none.
func platform_refusal_for(platform: String) -> String:
	match platform:
		"web":
			if _cv_allow_web != null and not _cv_allow_web.get_bool():
				return "This server does not take players in a web browser. Join it from the TMC desktop app."
		"desktop":
			if _cv_allow_desktop != null and not _cv_allow_desktop.get_bool():
				return "This server does not take players on the desktop client. Join it from the website."
		"mobile":
			if _cv_allow_mobile != null and not _cv_allow_mobile.get_bool():
				return "This server does not take players on a phone or tablet."
	return ""


## The platforms this server admits right now, for a query answer or a listing.
func allowed_platforms() -> PackedStringArray:
	var out := PackedStringArray()
	for pair in [["web", _cv_allow_web], ["desktop", _cv_allow_desktop], ["mobile", _cv_allow_mobile]]:
		var cv: GSConVar = pair[1]
		if cv == null or cv.get_bool():
			out.append(pair[0])
	return out


## Runs GameSpice Auth if it is present, or admits everyone as a guest. Null after rejecting the session.
# hot-script: rules runs on sign-on, a command, a notice or a log line. Per-tick work here: WRITE IT IN RUST.
func _authenticate(
	session: GSClientSession,
	payload: Dictionary
) -> Object:
	var auth := GSRegistry.get_service(&"gs_auth_server")

	if auth == null or not auth.has_method("authenticate"):
		# No GameSpice Auth installed. Everyone is a guest, which is the only honest
		# option — inventing an identity would make bans look like they work.
		return _guest_identity(session, payload)

	var credential := {
		"ticket": str(payload.get("ticket", "")),
		"access_token": str(payload.get("access_token", "")),
		"username": str(payload.get("username", "")),
		"password": str(payload.get("auth_password", "")),
		"device_id": str(payload.get("device_id", "")),
		"name": session.display_name,
	}

	# Our own copy of the challenge nonce, never the client's; an older GameSpice Auth takes two.
	var res: Variant
	if auth.get_method_argument_count("authenticate") >= 3:
		res = await auth.call("authenticate", credential, session.address, session.ticket_nonce)
	else:
		res = await auth.call("authenticate", credential, session.address)

	# Left during sign-in: seating it now would kick the same account's live connection.
	if not session.is_active():
		return null

	if not (res is GSResult):
		GSLog.error(
			CHANNEL, "the auth service returned something unexpected"
		)
		_reject_session(session, "Server authentication is misconfigured.")
		return null

	var result := res as GSResult

	if not result.ok:
		_reject_session(session, result.error.message)
		return null

	return result.value


## A minimal identity for servers running without GameSpice Auth.
## Duck-typed to what [GSClientSession] reads. See [GSGuestIdentity].
# hot-script: rules runs on sign-on, a command, a notice or a log line. Per-tick work here: WRITE IT IN RUST.
func _guest_identity(
	session: GSClientSession,
	payload: Dictionary
) -> Object:
	return GSGuestIdentity.from_device(
		str(payload.get("device_id", "")), session.display_name
	)


## Under `sv_single_seat`, an account signing in again replaces its older connection:
## newest wins, so a player whose old connection is still timing out can come back.
func _take_seat(session: GSClientSession) -> void:
	if _cv_single_seat == null or not _cv_single_seat.get_bool() or not session.is_account():
		return
	var uid := session.uid()
	if uid == "":
		return
	for other in sessions():
		if other != session and other.is_active() and other.is_authenticated() and other.uid() == uid:
			GSLog.info(CHANNEL, "account signed in again; replacing its older connection", {
				"user": session.label(), "old_userid": other.userid,
			})
			kick(other, "You signed in from another connection.")


## Enforces the slot limit, honouring reserved slots.
func _claim_slot(session: GSClientSession) -> bool:
	var occupied := 0
	for other in sessions():
		if other.peer_id != session.peer_id and other.is_active():
			occupied += 1

	var max_players := _cv_maxplayers.get_int()

	if occupied < config.public_slots():
		return true

	if (max_players <= 0 or occupied < max_players) and session.has_permission(GSAdminFlags.RESERVATION):
		session.used_reserved_slot = true
		GSLog.info(
			CHANNEL, "reserved slot used", {"user": session.label()}
		)
		return true

	GSLog.info(
		CHANNEL,
		"server full",
		{"user": session.label(), "occupied": occupied, "max": max_players}
	)
	_reject_session(session, "The server is full.")
	return false


## Moves an authenticated client into content sync, or straight to loading.
func _advance_to_content(session: GSClientSession) -> void:
	# A joiner during a change's sync fetches the game being changed to, not the one about to go.
	var syncing: GSGameDescriptor = games.syncing_descriptor() if games != null else null
	if syncing != null:
		session.transition_to(GSClientSession.State.DOWNLOADING)
		session.request_content(syncing.content_key())
		client_state_changed.emit(session)
		send_kind(session.peer_id, GSEnvelope.CONTENT_SYNC, content_sync_info(
			syncing.manifest_url,
			Array(syncing.content_groups),  # perf-lint: allow alloc once a join
			syncing.content_key(),
			syncing.dependencies
		))
		return

	var manifest_url := ""
	if games != null:
		manifest_url = games.current_manifest_url()
	if manifest_url == "":
		manifest_url = config.content_manifest_url

		# Having an address is not the same as having content to fetch: a pack is findable by id, so a
		# delivered game needs no URL. The game says whether it is delivered; the URL only says where from.
	var delivered := games != null and games.current_needs_content()

	if manifest_url == "" and not delivered:
		session.transition_to(GSClientSession.State.LOADING)
		client_state_changed.emit(session)
		_send_load_game(session)
		return

	session.transition_to(GSClientSession.State.DOWNLOADING)
	session.request_content(games.current_content_key() if games != null else "")
	client_state_changed.emit(session)

	send_kind(session.peer_id, GSEnvelope.CONTENT_SYNC, content_sync_info(
		manifest_url,
		# Documented on the descriptor since the first version and sent by nothing,
		# so a game that named optional groups had every client fetch only the
		# required set and then miss the assets the groups held.
		games.current_content_groups() if games != null else [],
		games.current_content_key() if games != null else "",
		games.current_dependencies() if games != null else PackedStringArray()
	))


## The payload that tells a client what to download and where from.
## Built here because the join path and [GSGameManager] both send it; two copies of config-derived
## fields drifted (`content_base_urls` reached only the join path). There is one copy.
# hot-script: rules runs on sign-on, a command, a notice or a log line. Per-tick work here: WRITE IT IN RUST.
func content_sync_info(
	manifest_url: String,
	content_groups: Array,
	content_key: String,
	dependencies: PackedStringArray = PackedStringArray()
) -> Dictionary:
	var info := {
		"manifest_url": manifest_url,
		"content_groups": content_groups,
		"content_key": content_key,
		# The game's other packs, `<id>@<version>` each. A payload field rather than an
		# RPC, so the signon revision does not move: a shell from before this ignores
		# it and still joins a game that has no dependencies.
		"content_extra": Array(dependencies),
		"allow_netchan": config.allow_netchan_content,
		"chunk_bytes": config.netchan_chunk_bytes,
				# Sent with every sync, not once at the handshake: a client that connected before an
				# operator corrected the setting would otherwise keep the old answer until it reconnected.
		"content_base_urls": config.content_base_urls,
	}
	# Off unless the operator set it, and absent rather than empty so an old client sees the payload it always did.
	if not config.client_content.is_empty():
		info["client_content"] = config.client_content.duplicate(true)
	return info


## A client reporting content-sync progress.
## Advisory (it drives `status` only), so it is clamped rather than validated.
# hot-script: rules runs on sign-on, a command, a notice or a log line. Per-tick work here: WRITE IT IN RUST.
func _log_ping_refusal(peer_id: int, reported: int, max_ping: int) -> void:
	GSLog.error(CHANNEL, "ping report refused: outside 0 to sv_max_ping_report", {
		"peer": peer_id, "ms": reported, "sv_max_ping_report": max_ping})



