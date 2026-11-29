class_name GSTickTiers
extends RefCounted

## A table mapping a player count to a tick rate, from one string: [code]players<=32:66,<=64:33,else:22[/code].
## Comma-separated tiers, first match wins; an empty string, a rate below [constant MIN_RATE] or anything that does not
## parse is "off" ([member error] says why), never a half-read table. Why and full grammar: docs/boot.md, "sv_tickrate_tiers".

## The slowest rate a table may name.
const MIN_RATE := 15

## [code][max_players, rate][/code] pairs, rising in player count.
var tiers: Array = []
var fallback: int = 0
var error: String = ""


## The table [param spec] names. [member error] is empty when it parsed; an empty [param spec] is a valid, empty table.
static func parse(spec: String) -> GSTickTiers:
	var table := GSTickTiers.new()
	var text := spec.strip_edges()
	if text == "":
		return table

	var last_limit := -1
	for raw in text.split(",", false):
		var part := raw.strip_edges().to_lower()
		if part.begins_with("players"):
			part = part.substr(7).strip_edges()
		var colon := part.find(":")
		var head := part.substr(0, colon).strip_edges() if colon >= 0 else "else"
		var rate_text := part.substr(colon + 1).strip_edges() if colon >= 0 else part
		if not rate_text.is_valid_int():
			return _fail(table, "tier '%s' has no whole-number rate" % raw.strip_edges())
		var rate := rate_text.to_int()
		if rate < MIN_RATE:
			return _fail(table, "tier '%s' names %d Hz; a rate is %d or more" % [raw.strip_edges(), rate, MIN_RATE])

		if head == "else" or head == "*":
			if table.fallback != 0:
				return _fail(table, "two catch-all tiers")
			table.fallback = rate
			continue

		if not head.begins_with("<="):
			return _fail(table, "tier '%s' must read <=N:RATE or else:RATE" % raw.strip_edges())
		var limit_text := head.substr(2).strip_edges()
		if not limit_text.is_valid_int() or limit_text.to_int() < 0:
			return _fail(table, "tier '%s' has no player limit" % raw.strip_edges())
		var limit := limit_text.to_int()
		if limit <= last_limit or table.fallback != 0:
			return _fail(table, "tiers must rise in player count and end with else")
		last_limit = limit
		table.tiers.append([limit, rate])

	return table


static func _fail(table: GSTickTiers, why: String) -> GSTickTiers:
	table.tiers.clear()
	table.fallback = 0
	table.error = why
	return table


## True when the table names no rate (empty or unparsed): the plain [code]sv_tickrate[/code] stands.
func is_off() -> bool:
	return tiers.is_empty() and fallback == 0


## The rate for [param players], or [param default_rate] when the table is off or no tier matches
## (a table without an [code]else[/code] tier leaves the rest at the default).
func rate_for(players: int, default_rate: int) -> int:
	for tier in tiers:
		if players <= int(tier[0]):
			return int(tier[1])
	return fallback if fallback != 0 else default_rate
