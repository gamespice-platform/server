@tool
extends "res://addons/gs_server/server/gs_server_wire.gd"

## Chat submit, kicks and disconnects of [GSServer].

## Flushes what is queued for a peer, then closes it after [constant CLOSE_GRACE_SEC].
## Closing in the same frame lost the reason: a closing client drops what it has not yet handed on.
## `poll()` sends now; the session is already gone, so nothing sent in between is handled.
func _close_peer(peer_id: int) -> void:
	var peer := multiplayer.multiplayer_peer if multiplayer != null else null
	if peer == null:
		return
	peer.poll()
	# By the clock, and two frames at least: a SceneTreeTimer is charged the whole of the frame it was
	# made in, so after a hitch it fired at once and the close overtook the reason.
	var until := Time.get_ticks_msec() + int(CLOSE_GRACE_SEC * 1000.0)
	var frames := 0
	while is_inside_tree() and (frames < 2 or Time.get_ticks_msec() < until):
		await get_tree().process_frame
		frames += 1
	peer = multiplayer.multiplayer_peer if multiplayer != null else null
	if peer == null or peer.get_connection_status() == MultiplayerPeer.CONNECTION_DISCONNECTED:
		return
	peer.disconnect_peer(peer_id)


## uid -> the session of a player who left while silenced, for this run.
var _silenced: Dictionary = {}  # perf-lint: allow untyped_array keyed by uid


# hot-script: rules a mute follows the player
func _remember_silence(session: GSClientSession) -> void:
	if session.uid() != "" and session.is_silenced():
		_silenced[session.uid()] = session


# hot-script: rules a mute follows the player
func _restore_silence(session: GSClientSession) -> void:
	var held: GSClientSession = _silenced.get(session.uid())
	if held == null:
		return
	var _was := _silenced.erase(session.uid())
	session.muted = held.muted
	session.gagged = held.gagged
	session.mute_expires_at = held.mute_expires_at
