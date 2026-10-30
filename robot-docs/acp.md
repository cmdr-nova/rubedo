# ACP daemon

## Ownership and recovery

`session/new` requires an absolute `cwd` and an `mcpServers` list. Creation establishes the durable ACP marker, attachment, and MCP configuration before runtime preparation. Retries retain their operation identity and compare configuration fingerprints without persisting credentials.

Each session has one writer attachment, authorized by `Albedo-Attachment-Token`, separate from daemon authentication. The daemon retains only its digest. Leases renew every five seconds and expire after twenty. Competing attachments are refused. Other clients may inspect, stop, rename, change preferences, and delete ACP sessions, but cannot submit input or change execution.

Disconnect or lease expiry releases ownership without cancelling accepted work or removing MCP state. Sessions remain visible as attached or detached. Daemon restart clears attachments and MCP credentials. Interrupted ACP prompts are not re-executed.

A stream gap or incompatible durable replacement fails observation and requires resume. Observation failure never cancels execution. After updating albedo, reconnect the editor's agent process as well as restarting the daemon; an existing process continues running its old binary.

## MCP overlays

The default-enabled `editor-mcp` extension exposes editor-supplied stdio servers separately from configured MCP servers. See [editor MCP tools](mcp.md#editor-servers-over-acp) for selection and Python-binding behavior.

Commands run directly, without a shell, in the session workspace. Literal environment values pass through the secrets path. Duplicate names and collisions with configured servers are rejected. Configuration, credentials, and catalogues stay in daemon memory across disconnects and disappear on restart.

Servers must initialize and finish discovery before publication. Preparation failure returns `409 mcp_overlay_failed` without changing the previous overlay. After confirmed publication, reload failure returns `503 overlay_installed_reload_failed` and keeps the replacement installed. An unanswered publication returns `503 overlay_update_uncertain`; installation may still complete. An identical reattach reconciles or retries reload. Active turns accept only identical overlays.

With editor MCP enabled, publication awaiting reload blocks execution; new prompts are refused before admission. Daemon or attachment-owner restart requires reattachment even for an empty overlay. Disabling editor MCP removes that execution dependency. Empty configuration removes only the editor overlay.

