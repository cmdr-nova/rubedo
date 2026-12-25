# Release operation stream coverage

The operation barrier now covers provider model streams, token count calls,
provider file uploads and deletes, and client-held MCP requests. A provider
lease spans its synchronous stream callback, not the HTTP handler that may have
launched that callback. A held MCP lease is owned by the transport actor; the
listener receiving an id does not settle it.

For a channelled held request, only a terminal response settles the lease. For
HTTP, both a terminal response and the reader's terminal stream end are
required. Cancellation, lost transport, authorization failure, owner death, or a
stream ending without its response cannot clear the durable journal.

Modern MCP responses must explicitly declare resultType complete. A visible task
or taskId receipt is not terminal, even if the envelope claims complete. A
legacy object without resultType can complete the protocol request, unless it
includes those receipt fields. Receipt ambiguity sticks across restarts; this
change deliberately does not poll or replay a remote task. A remote service can
still hide asynchronous effects in a tool's return content.

The connection's idle notification and resource subscription workers,
unclassified extension actors, persistent queued jobs, and arbitrary remote
descendants still require independent inventory or explicit reconciliation.
Neither the stream result nor the operation status is global clearance.
