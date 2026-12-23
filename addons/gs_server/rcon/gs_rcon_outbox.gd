extends RefCounted

## Reply bytes waiting for one RCON client. put_data() waits for the peer to read, so one client that
## stopped reading, with the password or without it, froze the whole server.

const CHANNEL := "rcon"

## Default for cvar [code]sv_rcon_max_pending_bytes[/code]: past it the client is dropped.
## 0 = unlimited.
const MAX_PENDING_BYTES := 4_194_304

## The same for a client that has not authenticated, whose replies are a few bytes each.
const MAX_PENDING_UNAUTHED_BYTES := 4096

var _pending := PackedByteArray()


func add(packet: PackedByteArray) -> void:
	_pending.append_array(packet)


## Writes what the socket takes now and keeps the rest. Returns false when the client should be
## dropped: the socket failed, or more than [param limit] bytes are left.
func flush(tcp: StreamPeerTCP, limit: int, address: String) -> bool:
	if _pending.is_empty():
		return true

	var wrote: Array = tcp.put_partial_data(_pending)  # perf-lint: allow untyped_array returns [error, sent]
	if int(wrote[0]) != OK:
		return false

	_pending = _pending.slice(int(wrote[1]))
	if limit <= 0 or _pending.size() <= limit:
		return true

	GSLog.warn(
		CHANNEL,
		"dropping an RCON client that is not reading its replies",
		{"from": address, "bytes": _pending.size(), "limit": limit,
			"setting": "sv_rcon_max_pending_bytes"}
	)
	return false
