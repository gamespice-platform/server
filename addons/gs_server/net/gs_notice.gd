class_name GSNotice
extends GSSimServerNotice

## Something the server wants a player to see on their HUD and hear, that is not chat: the one
## message sent to the client APPLICATION, not the loaded game. A dictionary on the wire.
## Example: [code]GSNotice.make(&"vote_warning", "A vote starts in", 10.0, &"vote")[/code]

## Default for [member max_text]. Longest [member text] a client is asked to draw. A HUD line, not a message of the day:
## past this it is wrapping over the game, and a server that means to say more has chat.
const MAX_TEXT := 160

## Default for [member max_id]. Longest [member cue] and [member topic]. Ids, not sentences.
const MAX_ID := 64

## Longest [member text], in characters; 0 = unlimited. Cvar [code]sv_notice_max_text[/code]. Longer
## text is cut and an error naming the setting is logged (once per setting).
static var max_text: int = MAX_TEXT

## Longest [member cue] and [member topic]; 0 = unlimited. Cvar [code]sv_notice_max_id[/code].
static var max_id: int = MAX_ID

## Largest encoded [member data]; 0 = unlimited. Cvar [code]sv_notice_max_data_bytes[/code].
static var max_data_bytes: int = MAX_DATA_BYTES

static var _reported: Dictionary = {}


## Sets the length limits (0 = unlimited). A negative value is refused with an error and nothing
## changes. [member max_seconds] is set directly (0 = unlimited).
static func set_limits(text_chars: int, id_chars: int, data_bytes: int) -> bool:
	if text_chars < 0 or id_chars < 0 or data_bytes < 0:
		GSLog.error("notice", "notice limits refused: negative", {
			"sv_notice_max_text": text_chars, "sv_notice_max_id": id_chars,
			"sv_notice_max_data_bytes": data_bytes})
		return false
	max_text = text_chars
	max_id = id_chars
	max_data_bytes = data_bytes
	_reported.clear()
	return true


static func _report(setting: String, limit: int, got: int) -> void:
	if _reported.has(setting):
		return
	_reported[setting] = true
	GSLog.error("notice", "notice content over %s; cut or dropped (0 lifts the limit)" % setting, {
		"setting": setting, "limit": limit, "got": got})

## Longest countdown a notice can carry, in seconds; 0 = no limit. An hour by default: a value past it is far more likely
## milliseconds sent as seconds than a real countdown, so it is refused (no countdown, logged), not cut down to it.
## A game that wants longer sets this at startup.
static var max_seconds: float = 3600.0

## Largest [member data], encoded. Past this it is dropped whole, not cut: half a tree needs
## checking for every missing branch.
const MAX_DATA_BYTES := 65536

## A sound id. Empty is silence.
var cue: StringName = &""

## A HUD line. Empty draws nothing.
var text: String = ""

## A countdown, in seconds, from the moment this arrives. Negative is none.
var seconds: float = -1.0

## Which HUD line this is. Empty is a line of its own.
var topic: StringName = &""

## Structured content for a client that knows [member topic]. See the class notes.
var data: Dictionary = {}


## A notice. Every argument but [param cue] is optional, and [param cue] may be empty.
# hot-script: rules runs on sign-on, a command, a notice or a log line. Per-tick work here: WRITE IT IN RUST.
static func make(
	p_cue: StringName,
	p_text: String = "",
	p_seconds: float = -1.0,
	p_topic: StringName = &"",
	p_data: Dictionary = {}
) -> GSNotice:
	return GSSimServerNotice.decode({"cue": p_cue, "text": p_text, "seconds": p_seconds, "topic": p_topic, "data": p_data}) as GSNotice


static func from_wire(payload: Variant) -> GSNotice:
	return GSSimServerNotice.decode(payload) as GSNotice


# hot-script: rules runs on sign-on, a command, a notice or a log line. Per-tick work here: WRITE IT IN RUST.
static func _log_countdown(value: float) -> void:
	GSLog.warn("notice", "countdown of %s s refused, it is past max_seconds (%s); the notice has no countdown." % [value, max_seconds])


## A notice that takes [param p_topic]'s line off the HUD: only the server knows a line stopped
## being true (a countdown called off).
static func clear(p_topic: StringName) -> GSNotice:
	return make(&"", "", -1.0, p_topic)


## Whether this carries a countdown.
func has_countdown() -> bool:
	return seconds >= 0.0


## Whether this only takes a topic's line down.
func is_clear() -> bool:
	return topic != &"" and cue == &"" and text == "" and not has_countdown() and data.is_empty()


## Whether a client has anything to do with this at all.
func is_empty() -> bool:
	return cue == &"" and text == "" and not has_countdown() and topic == &"" and data.is_empty()


## [member text] for a [RichTextLabel] with BBCode on: both brackets escaped in one pass (two
## replaces would rewrite the `]` the first inserted). The wire is plain text, so only a client
## drawing rich text must escape it, or a player's name draws its own markup.
func bbcode_text() -> String:
	var out := PackedStringArray()
	for i in text.length():
		var ch := text[i]
		if ch == "[":
			out.append("[lb]")
		elif ch == "]":
			out.append("[rb]")
		else:
			out.append(ch)
	return "".join(out)


func describe() -> Dictionary:
	return {
		"cue": String(cue),
		"text": text,
		"seconds": seconds,
		"topic": String(topic),
		"data": data.size(),
	}


## A string out of [member data], cleaned as [member text] is, for a client about to draw it.
static func sanitised_string(value: Variant, max_length: int = -1) -> String:
	if not (value is String or value is StringName):
		return ""
	if max_length < 0:
		max_length = max_text
	return GSChatManager.sanitise(String(value), max_length)


