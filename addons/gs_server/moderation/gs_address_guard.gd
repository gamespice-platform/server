@tool
class_name GSAddressGuard
extends GSSimAddressGuard

## How many clients one address may have connected at the same time.
## Neither a ban nor a rate limit stops one machine holding many slots; this does. It is told the addresses
## in use rather than counting, so it cannot drift when a path forgets to decrement (docs/design-notes.md).

## Addresses this never applies to, whatever the limit is.
## Loopback is here so a limit never locks the operator's own listen client or test harness out.
const ALWAYS_EXEMPT := ["127.0.0.1", "::1", "localhost"]

## What [GSServer] uses when the transport cannot report a peer's address.
const UNKNOWN := "unknown"

## Most simultaneous connections from one address. 0 removes the limit.
## Off by default: a household, a university or CGNAT is one address, the same bluntness as banning an address.
var limit: int = 0

## Addresses exempt on top of [constant ALWAYS_EXEMPT] — a LAN party, a known NAT, an
## office everybody plays from.
var exempt_addresses: PackedStringArray = PackedStringArray()

## Refusals since boot, for `status` and for noticing that a limit is doing something.
var refused: int = 0


func _init(p_limit: int = 0) -> void:
	limit = p_limit


func describe() -> Dictionary:
	return {
		"limit": limit,
		"exempt": Array(exempt_addresses),
		"refused": refused,
	}


func describe_lines() -> PackedStringArray:
	var out := PackedStringArray()

	if limit <= 0:
		out.append("per-address limit: off")
		return out

	out.append("per-address limit: %d simultaneous, %d refused since boot" % [
		limit, refused
	])

	if not exempt_addresses.is_empty():
		out.append("exempt: %s" % ", ".join(Array(exempt_addresses)))

	return out


func _to_string() -> String:
	return "GSAddressGuard(limit=%d)" % limit
