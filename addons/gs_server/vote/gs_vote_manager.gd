@tool
class_name GSVoteManager
extends Node

## Player votes: map changes, kicks, and anything a game defines.
## One vote at a time with a deadline, quorum and per-player cooldowns; without cooldowns a votekick could be repeated until it passes.

const CHANNEL := "votes"
const SERVICE := &"gs_vote_manager"

signal vote_started(vote: Dictionary)
signal vote_ended(vote: Dictionary, passed: bool)

@export_group("Rules")

## Seconds a vote stays open.
@export_range(5.0, 300.0, 5.0) var duration_sec: float = 30.0

## Fraction of voters who must vote yes, of those who voted.
@export_range(0.1, 1.0, 0.05) var pass_threshold: float = 0.6

## Fraction of playing clients who must vote at all for the result to count, so 2-1 among 30 players cannot pass.
@export_range(0.0, 1.0, 0.05) var quorum: float = 0.4

## Seconds before the same player may start another vote.
@export_range(0.0, 3600.0, 10.0) var per_player_cooldown_sec: float = 180.0

## Seconds after any vote before another may start.
@export_range(0.0, 600.0, 5.0) var global_cooldown_sec: float = 30.0

## Minimum playing clients before votes are allowed.
##
## A vote among two people is not a vote.
@export_range(1, 64, 1) var min_players: int = 3

var server: Node = null  # a GSServer, held as Node so this file and gs_server.gd do not keep each other's parsers alive

## The open vote, or empty.
var _vote: Dictionary = {}

## userid -> true / false
var _ballots: Dictionary = {}

## uid -> unix seconds of their last started vote.
var _last_started: Dictionary = {}

var _last_vote_ended_at: int = 0
var _timer: Timer = null


func setup(p_server: Node) -> void:
	server = p_server
	GSRegistry.register(SERVICE, self)

	_timer = Timer.new()
	_timer.one_shot = true
	_timer.timeout.connect(_finish)
	add_child(_timer)

	# A player who leaves mid-vote must not still count toward the quorum, or a
	# vote can become unpassable by attrition.
	server.client_disconnected.connect(_on_client_left)


func _exit_tree() -> void:
	GSRegistry.unregister_instance(SERVICE, self)



## Opens a vote.
## [param kind] is a short tag the caller branches on when it passes; [param on_passed] runs only if it passes, once.
func start(
	kind: String,
	question: String,
	starter: GSClientSession,
	on_passed: Callable,
	payload: Dictionary = {}
) -> GSResult:
	if is_active():
		return GSResult.fail(
			GSError.CODE_STATE,
			"A vote is already running.",
			str(_vote.get("question", ""))
		)

	var playing: int = server.player_count()

	if playing < min_players:
		return GSResult.fail(
			GSError.CODE_STATE,
			"There are not enough players to hold a vote.",
			"%d playing, %d needed" % [playing, min_players]
		)

	var now := int(Time.get_unix_time_from_system())

	if global_cooldown_sec > 0.0 and _last_vote_ended_at > 0:
		var since := now - _last_vote_ended_at
		if since < int(global_cooldown_sec):
			return GSResult.fail(
				GSError.CODE_RATE_LIMITED,
				"Please wait %ds before starting another vote."
					% (int(global_cooldown_sec) - since)
			)

	if starter != null and per_player_cooldown_sec > 0.0:
		var key := starter.uid() if starter.uid() != "" else str(starter.userid)
		var last := int(_last_started.get(key, 0))
		if last > 0 and (now - last) < int(per_player_cooldown_sec):
			return GSResult.fail(
				GSError.CODE_RATE_LIMITED,
				"You can start another vote in %ds."
					% (int(per_player_cooldown_sec) - (now - last))
			)
		_last_started[key] = now

	_vote = {
		"kind": kind,
		"question": question,
		"payload": payload,
		"started_by": starter.display_name if starter != null else "console",
		"started_by_userid": starter.userid if starter != null else 0,
		"started_at": now,
		"ends_at": now + int(duration_sec),
		"eligible": playing,
		"on_passed": on_passed,
	}
	_ballots.clear()

	# The starter is assumed to vote yes. Making them vote separately means a vote
	# nobody else notices can fail with zero votes cast.
	if starter != null:
		_ballots[starter.userid] = true

	_timer.start(duration_sec)

	GSLog.info(
		CHANNEL,
		"vote started",
		{"kind": kind, "question": question, "by": _vote["started_by"]}
	)

	if server.events != null:
		server.events.notify("vote_started", {
			"kind": kind, "question": question,
		})

	if server.chat != null:
		server.chat.broadcast_system(
			"Vote: %s  —  type !yes or !no (%ds)" % [question, int(duration_sec)]
		)

	vote_started.emit(_vote)
	return GSResult.success(_vote)



## Records a ballot. A player may change their vote until the deadline.
func cast_vote(session: GSClientSession, yes: bool) -> GSResult:
	if not is_active():
		return GSResult.fail(
			GSError.CODE_STATE, "There is no vote running."
		)

	if not session.is_playing():
		return GSResult.fail(
			GSError.CODE_STATE, "You must be in the game to vote."
		)

	var changed := _ballots.has(session.userid) and bool(_ballots[session.userid]) != yes
	_ballots[session.userid] = yes

	GSLog.debug(
		CHANNEL,
		"vote cast",
		{"user": session.label(), "yes": yes, "changed": changed}
	)

	# End as soon as the outcome cannot change: everyone eligible has voted. Waiting
	# out the timer at that point is pure delay.
	_finish_if_everyone_voted()

	return GSResult.success(
		"Vote changed." if changed else "Vote recorded."
	)


## Counted now, not when the vote opened: people join and leave while it runs.
func _refresh_eligible() -> void:
	_vote["eligible"] = maxi(1, server.player_count())


func _finish_if_everyone_voted() -> void:
	_refresh_eligible()
	if _ballots.size() >= int(_vote.get("eligible", 0)):
		_finish()


func _on_client_left(session: GSClientSession, _reason: String) -> void:
	if not is_active():
		return

	_ballots.erase(session.userid)

	if int(_vote.get("started_by_userid", 0)) == session.userid:
		# The starter leaving is usually a votekick target's accuser giving up, or
		# somebody trying to dodge the result. Either way the vote stands; only its
		# attribution changes.
		_vote["started_by"] = "%s (left)" % str(_vote.get("started_by", ""))

	# The one person still to vote may be the one who left.
	if not _ballots.is_empty():
		_finish_if_everyone_voted()



func _finish() -> void:
	if not is_active():
		return

	_timer.stop()
	_refresh_eligible()

	var yes := 0
	var no := 0
	for userid in _ballots:
		if bool(_ballots[userid]):
			yes += 1
		else:
			no += 1

	var cast_count := yes + no
	var eligible := maxi(1, int(_vote.get("eligible", 1)))
	var turnout := float(cast_count) / float(eligible)
	var share := float(yes) / float(maxi(1, cast_count))

	var met_quorum := turnout >= quorum
	var passed := met_quorum and share >= pass_threshold

	var vote := _vote.duplicate()
	var callback: Callable = _vote.get("on_passed", Callable())

	# Cleared before the callback runs: a callback that starts another vote — a map
	# vote chaining into the next — must not see this one as still open.
	_vote = {}
	_ballots.clear()
	_last_vote_ended_at = int(Time.get_unix_time_from_system())

	var summary := "%d yes, %d no" % [yes, no]
	if not met_quorum:
		summary += " (not enough votes)"

	GSLog.info(
		CHANNEL,
		"vote passed" if passed else "vote failed",
		{
			"kind": str(vote.get("kind", "")),
			"yes": yes,
			"no": no,
			"turnout": "%.0f%%" % (turnout * 100.0),
		}
	)

	if server.chat != null:
		server.chat.broadcast_system(
			"Vote %s: %s — %s" % [
				"passed" if passed else "failed",
				str(vote.get("question", "")),
				summary,
			]
		)

	if server.events != null:
		server.events.notify("vote_ended", {
			"kind": str(vote.get("kind", "")),
			"passed": passed,
			"yes": yes,
			"no": no,
		})

	vote_ended.emit(vote, passed)

	if passed and callback.is_valid():
		callback.call(vote)


## Ends the open vote early without running its callback.
func cancel(reason: String = "cancelled") -> GSResult:
	if not is_active():
		return GSResult.fail(
			GSError.CODE_STATE, "There is no vote running."
		)

	var question := str(_vote.get("question", ""))

	_timer.stop()
	_vote = {}
	_ballots.clear()
	_last_vote_ended_at = int(Time.get_unix_time_from_system())

	GSLog.info(CHANNEL, "vote cancelled", {"reason": reason})

	if server.chat != null:
		server.chat.broadcast_system("Vote cancelled: %s" % question)

	return GSResult.success(question)


## Ends the open vote now, honouring whatever has been cast.
func force_finish() -> GSResult:
	if not is_active():
		return GSResult.fail(
			GSError.CODE_STATE, "There is no vote running."
		)
	_finish()
	return GSResult.success(true)



# hot-script: rules runs on an event: vote commands ask it. Per-tick work here: WRITE IT IN RUST.
func is_active() -> bool:
	return not _vote.is_empty()


# hot-script: rules read when a vote changes. Per-tick work here: WRITE IT IN RUST.
func current() -> Dictionary:
	return _vote


func seconds_remaining() -> int:
	if not is_active():
		return 0
	return maxi(0, int(_vote.get("ends_at", 0)) - int(Time.get_unix_time_from_system()))


func tally() -> Dictionary:
	var yes := 0
	var no := 0
	for userid in _ballots:
		if bool(_ballots[userid]):
			yes += 1
		else:
			no += 1
	return {"yes": yes, "no": no, "cast": yes + no}


func describe_lines() -> PackedStringArray:
	var out := PackedStringArray()

	if not is_active():
		out.append("no vote running")
		return out

	var t := tally()
	out.append("question  %s" % str(_vote.get("question", "")))
	out.append("kind      %s" % str(_vote.get("kind", "")))
	out.append("started   %s" % str(_vote.get("started_by", "")))
	out.append("tally     %d yes, %d no of %d eligible" % [
		int(t["yes"]), int(t["no"]), int(_vote.get("eligible", 0))
	])
	out.append("remaining %ds" % seconds_remaining())

	return out
