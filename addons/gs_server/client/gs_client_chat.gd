class_name GSClientChat
extends GSSimServerClientChat

## The client's half of chat: a node named `Chat` under [GSClientLink].
## Chat is two envelope kinds (`chat.submit` up, `chat.line` down), so the node declares no RPC.
## It stays because games reach chat through it; [method send] is its whole job.

# No log channel: a message is logged, filtered and rate-limited by GSChatManager on the
# server, and what arrives is handed to GSClientLink.chat_received for the game to show.

## The link this reports to. Set by [GSClientLink] when it creates this node.
var link: Node = null  # a GSClientLink, held as Node so this file and the link do not keep each other's parsers alive


