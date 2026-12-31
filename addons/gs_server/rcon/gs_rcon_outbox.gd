extends GSSimRconOutbox

## Reply bytes waiting for one RCON client. put_data() waits for the peer to read, so one client that
## stopped reading, with the password or without it, froze the whole server.

const CHANNEL := "rcon"

## Default for cvar [code]sv_rcon_max_pending_bytes[/code]: past it the client is dropped.
## 0 = unlimited.
const MAX_PENDING_BYTES := 4_194_304

## The same for a client that has not authenticated, whose replies are a few bytes each.
const MAX_PENDING_UNAUTHED_BYTES := 4096

var _pending := PackedByteArray()


func _log_overflow(address: String, limit: int) -> void:
	GSLog.warn(
		CHANNEL,
		"dropping an RCON client that is not reading its replies",
		{"from": address, "bytes": _pending.size(), "limit": limit,
			"setting": "sv_rcon_max_pending_bytes"}
	)
