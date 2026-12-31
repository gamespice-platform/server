@tool
class_name GSGameDescriptor
extends GSSimGameDescriptor

## One game (or map, or mode) the server can run. A [Resource] so an operator can
## configure it in the inspector and a module can build one; it only names content and a
## scene, since fetching content is GameSpice Cloud's business.

## Stable identifier, used by `changelevel` and in config filenames.
##
## Slug-safe, because it becomes a path component of the per-game config file.
@export var game_id: String = ""

## Name shown to players.
@export var display_name: String = ""

## Content version, matching the manifest's. Part of the content key.
@export var version: String = ""

@export_group("Content")

## gs-cloud manifest URL: an override, not the switch. Delivery is decided by
## [method needs_delivered_content] (a relative scene path); set this only when the content
## lives somewhere a client's bases do not reach.
@export var manifest_url: String = ""

## Content id from the manifest, if it differs from [member game_id] (one content set
## backing several modes).
@export var content_id: String = ""

## Optional content groups to fetch. Empty fetches only required content.
@export var content_groups: PackedStringArray = PackedStringArray()

## Other packs mounted beside this game's own, as `<owner>/<name>@<version>`, fetched by the
## server before a change and by every client in the same sync. A concrete version always:
## `@latest` is resolved by the installer, so all players mount the same bytes.
@export var dependencies: PackedStringArray = PackedStringArray()

## Packs only the SERVER needs (bot navigation, a ruleset, a replay recording): mounted with
## the game's own, never sent to a client, which [member dependencies] would force to
## download them. Same key rule: `<owner>/<name>@<version>`, a concrete version.
@export var server_dependencies: PackedStringArray = PackedStringArray()

## The maps this game offers, as delivered packs `<owner>/<map id>@<version>`. Not mounted at
## load: a map is fetched when the server changes to it. The game turns these into
## [code]GSMapDef[/code]s; the installer checks each pack, so a typo fails at startup.
@export var maps: PackedStringArray = PackedStringArray()

@export_group("Scenes")

## Scene the server instantiates: a [code]res://[/code] path in the build, or a path inside
## downloaded content (resolved under the mount prefix).
@export var scene: String = ""

## Scene the client instantiates, when it differs (a dedicated server loads a headless one).
## Empty means clients use [member scene].
@export var client_scene: String = ""

@export_group("Rules")

## Cvars applied when this game loads, as [code]name -> value[/code]. The per-game
## [code].cfg[/code] runs afterwards, so an operator can override these.
@export var cvars: Dictionary = {}

## Player slots for this game. 0 uses the server's.
@export var max_players: int = 0

## Minimum players before the game starts. Advisory; the game decides.
@export var min_players: int = 0

@export_group("Metadata")

## Free-form data for game code and server listings. `former_ids` (a list) are ids the game had
## before a rename; the game manager's find_game still answers to them.
@export var metadata: Dictionary = {}


## Checks the descriptor is usable before a change is attempted, so a mistake is a refused
## command rather than a half-completed switch. Called by [GSGameManager] on every change.
func validate() -> GSResult:
	if game_id.strip_edges() == "":
		return GSResult.fail(
			GSError.CODE_INVALID, "A game descriptor needs a game_id."
		)

	# A game built into a server is one name (`lobby`); a published one is its
	# publisher's and is `<owner>/<name>` (`zees-games/game-fatal-contact`), so forks and
	# same-named games from two people are two ids. Each half is a slug.
	var halves := game_id.split("/")
	if halves.size() > 2:
		return GSResult.fail(
			GSError.CODE_INVALID,
			"game_id is a name or <owner>/<name>, with one slash at most.",
			"got '%s'" % game_id
		)
	for half in halves:
		var slug := GSPaths.slugify(half)
		if half == "" or slug != half:
			return GSResult.fail(
				GSError.CODE_INVALID,
				"game_id must be lowercase alphanumeric with - or _, as a name or <owner>/<name>.",
				"got '%s', try '%s'" % [game_id, "/".join(Array(halves).map(func(h): return GSPaths.slugify(h)))]
			)

	if scene.strip_edges() == "" and client_scene.strip_edges() == "":
		return GSResult.fail(
			GSError.CODE_INVALID,
			"'%s' names no scene." % game_id
		)

	if scene != "" and not scene.contains("://"):
		var safe := GSPaths.safe_relative(scene)
		if not safe.ok:
			return safe.wrap("'%s' has an unsafe scene path." % game_id)

	for list: Array in [
		[dependencies, "dependency"],
		[server_dependencies, "server dependency"],
		[maps, "map"],
	]:
		for key in (list[0] as PackedStringArray):
			var parts := split_key(key)
			if parts[0] == "" or parts[1] == "" or not parts[0].contains("/"):
				return GSResult.fail(
					GSError.CODE_INVALID,
					"'%s' has a %s that is not <owner>/<name>@<version>." % [game_id, list[1]],
					"got '%s'; @latest is resolved when the game is installed, not here" % key
				)

	return GSResult.success(true)


## `<id>@<version>` taken apart from the right, as `[id, version]`. The same split the
## client does on a content key: an id never ends in `@`, a version never holds one.
static func split_key(key: String) -> PackedStringArray:
	var at := key.strip_edges().rfind("@")
	if at <= 0:
		return PackedStringArray([key.strip_edges(), ""])
	return PackedStringArray([key.substr(0, at).strip_edges(), key.substr(at + 1).strip_edges()])


## Whether this game's files must be fetched and mounted before it can load. A relative scene
## path IS the statement; [member manifest_url] is only an override for content whose client
## has no base for it.
## Absolute path of the scene the server loads. A relative path resolves under GameSpice Cloud's
## mount prefix, [code]res://gs_cloud/<content_id>/<version>/[/code].
func resolve_scene_path() -> String:
	return _resolve(scene)


func resolve_client_scene_path() -> String:
	var path := client_scene if client_scene != "" else scene
	return _resolve(path)


func _resolve(path: String) -> String:
	if path == "":
		return ""
	if path.contains("://"):
		return path
	return "res://gs_cloud/%s/%s/%s" % [
		effective_content_id(),
		version if version != "" else "0.0.0",
		path,
	]


## The client scene path as sent to clients: relative when downloaded, so a client resolves it
## under its own mount, never a server-named [code]res://addons/…[/code]. Empty for a game
## shipped in the build: the client reports ready and loads its own scene.
func client_scene_or_scene() -> String:
	if client_scene != "":
		return client_scene

	return scene if needs_delivered_content() else ""


func describe() -> Dictionary:
	return {
		"game_id": game_id,
		"display_name": display_name_or_id(),
		"version": version,
		"content_key": content_key(),
		"bundled": not needs_delivered_content(),
		"dependencies": Array(dependencies),
		"server_dependencies": Array(server_dependencies),
		"maps": Array(maps),
		"scene": resolve_scene_path(),
		"client_scene": client_scene_or_scene(),
	}


func _to_string() -> String:
	return "GSGameDescriptor(%s)" % game_id
