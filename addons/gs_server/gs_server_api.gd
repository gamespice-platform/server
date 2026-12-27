extends RefCounted

## GameSpice Server's API level. The rule for bumping it is on [GSAddonApi].
## LEVEL rises by one for anything new a game could call; OLDEST is raised to LEVEL when something is
## removed or changes meaning, because every pack built before that no longer compiles.

# What each level added: docs/api-levels.md.
# 30: GSClientLink.content_gate, awaited before a content sync is reported ready. Additive.
const LEVEL := 30
const OLDEST := 1
