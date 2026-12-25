# Release transport admission

This is an opt-in, host-controlled transport gate for a managed daemon. It is
not a readiness certificate for replacing the daemon.

## Contract

- Set `ALBEDO_RELEASE_ADMISSION_FILE` in the managed daemon's service
  environment to a dedicated absolute path. Unset or empty leaves normal
  behavior unchanged.
- The operator must own the file and its parent directory, with the daemon
  having read-only access. Do not put it in the daemon's writable home. The only
  accepting value is the exact byte sequence `open\n` (a newline, not a literal
  backslash). Missing files, read failures, and other contents reject requests.
- Change the file by atomically renaming a new file in the same directory. Do
  not replace or remove the parent directory.
- Both the main HTTP API (including paired clients and extension routes) and
  signed webhook deliveries use the gate. The separate agent MCP bridge also
  uses it. Requests rejected by the gate receive HTTP 503 with
  `release_admission_closed`. All methods are gated; a GET is not necessarily
  side-effect free.
- `GET /server/release-admission` on the main listener is the sole status
  exception. A local daemon bearer token is required, and Origin and Iroh
  forwarding headers are refused. The status carries no credentials. It reports
  `enabled`, `accepting`, `active_handlers`, `uncertain`, and
  `quiescence_proven` (always false in this version).
- A single process serializes the file check, handler admission, and status
  snapshots. Closing does not cancel already admitted handlers. A handler
  throwing or dying before acknowledging completion latches uncertainty;
  reopening the file cannot clear that latch. A failed gate process also refuses
  work. Reconciliation needs operator review, not a timed reset.

## Limits and release ordering

Close and drain cooperative public-channel lanes first while the daemon can
still service their remaining calls. Closing the transport gate then prevents
new inbound handler admissions, including direct CLI requests to the running
daemon, but can prevent existing clients from polling their work. It is not a
graceful session drain.

A handler may have queued a session input, started a model turn, opened a
stream, launched a tool, or scheduled extension work before returning. The
handler count does not cover the lifetime of those operations. Internal
background activity can also bypass HTTP admission entirely. Some already
admitted operations may depend on subsequent calls to the agent bridge.

The controller must keep promotion disabled until there is a separate
daemon-side operation barrier, a positive inventory of active and queued work,
and a launcher fence that covers CLI autostart, alternate homes, and service
restarts. A status with zero active handlers is insufficient. Any unknown state,
process replacement, timeout, or inability to check those conditions must block
automated promotion. Do not infer quiescence from an idle socket or a lack of
CLI processes.

The gate is operational coordination, not an adversarial security boundary
against root or the daemon's own OS identity. This change neither relocates nor
rotates the bearer token, changes pairing configuration, nor installs any host
state file. Existing deployments remain unaffected without explicit
configuration.
