extends RefCounted

## One wait for [member GSClientLinkState.content_gate], which ends when the gate returns or its time is up.
## Runs once per content sync, never per frame.

const CHANNEL := "client"

signal settled()
var open := true


## Awaits [param gate] for at most [param seconds] (0 = no limit). Past that it runs on by itself.
static func hold(tree: SceneTree, gate: Callable, info: Dictionary, seconds: float) -> void:
	var wait := new()
	_run(wait, gate, info)
	if not wait.open:
		return
	if seconds > 0.0:
		tree.create_timer(seconds).timeout.connect(wait._late.bind(seconds))
	await wait.settled


# Static, holding its wait: the gate may return long after [method hold] has.
static func _run(wait: RefCounted, gate: Callable, info: Dictionary) -> void:
	await gate.call(info)
	wait.call("_settle")


func _late(seconds: float) -> void:
	if open:
		GSLog.warn(CHANNEL, "the host's own content is taking too long; joining without waiting for it", {"seconds": seconds})
	_settle()


func _settle() -> void:
	if open:
		open = false
		settled.emit()
