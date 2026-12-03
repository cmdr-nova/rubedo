# Change the HTTP API

Use this guide when adding an operation or changing API behavior. Read the
[repository instructions](../AGENTS.md) and
[shared contribution rules](../robot-docs/contributing.md) first.

## Choose the contract owner

Keep each kind of information in its canonical document:

| Information                                                       | Owner                                           |
| ----------------------------------------------------------------- | ----------------------------------------------- |
| Routes, methods, parameters, schemas, variants, and bounds        | [OpenAPI](openapi.yaml).                        |
| Ordering, uncertain outcomes, retry rules, and caller obligations | [HTTP API behavior](http-api-design.md).        |
| State owners, durable commits, and lifecycle boundaries           | [API architecture](http-api-architecture.md).   |
| Go operations, decoding, and connection recovery                  | [Client API ownership](client-api.md).          |
| Local discovery, launch, and native services                      | [Daemon lifecycle](daemon-lifecycle.md).        |
| Feature-specific implementation contracts                         | [Robot documentation](../robot-docs/README.md). |

Update the owner in the same change as the behavior. Link other pages to it
instead of copying field or event inventories. Distinguish implemented behavior
from a new requirement. Do not describe a proposed acceptance check as existing
test coverage.

## Define the operation

Name the domain owner before adding a route. Keep HTTP parsing and response
mapping in daemon adapters, session state in its actor, durable writes on the
store owner, and extension tables with their extension.

Keep daemon protocol compatibility separate from OpenAPI document-format
versions and storage migrations. Review the effect on existing clients when
changing a wire contract.

Edit the OpenAPI operation and shared schemas. Define required, optional, and
nullable fields explicitly. Declare byte limits as well as character limits
where needed. For SSE, validate the JSON inside `data`, not just the outer
string.

A change under `/sessions/{session_id}` also declares
`x-albedo-acp-other-clients`: `refused` when only the editor holding an ACP
session's attachment may make it, or `allowed` with an `x-albedo-acp-reason`.
See [ACP ownership](../robot-docs/acp.md#ownership-and-recovery).

Specify the operation's commit point, identity, and recovery rule. Decide what a
caller can establish after losing a response. Do not add automatic retries
around uncertain external effects. Preserve the original intent and ID for
identified retries.

Keep creation provenance separate from mutable session configuration. Do not
reconstruct an old submitted request from a current name, model, or workspace.
Preserve explicit unavailable provenance for older sessions.

For family operations, preserve membership validation and mutation under the
existing owner. Keep workspace intent durable before kernel cleanup. Cleanup
failure must not be presented as rollback of committed state.

## Implement the client boundary

Add a named operation and typed result to the
[Go daemon adapter](../cli/internal/daemon). Keep path encoding, accepted
statuses, capability checks, response bounds, and recovery there. Return typed
results to application workflows and typed messages to UI models. Do not add
public generic request helpers or forwarding-only wrappers.

Regenerate the client contracts after editing OpenAPI:

```sh
go -C cli generate ./internal/daemon
npm --prefix web run generate
```

The [static gate](../test/quick.sh) also checks Go generation and the
[web generator](../web/scripts/apigen.mjs). Include generated files when their
output changes.

Keep discovery and launch outside the API connection. A failed authenticated
request does not authorize starting or replacing a daemon. Follow
[terminal screen conventions](../robot-docs/tui-contributing.md) or the
[web client contracts](../robot-docs/web.md) when integrating an operation into
a screen.

## Preserve failure boundaries

Use the settings owner and home lock for grouped settings and credential
changes. Keep secrets write-only. Bound replacement documents and recovery
records, reject unsafe destinations or permissions, and keep recovery bytes out
of logs. A committed journal completes publication after failure instead of
undoing it. See
[settings recovery](http-api-architecture.md#settings-crash-recovery).

For login identity, keep secret comparison inside the sign-in service in
[`oauth_flows`](../packages/albedo_sdk/src/albedo_sdk/oauth_flows.gleam). Use
its protected keyed fingerprint rather than a public hash of low-entropy input.
Do not persist callback codes or access tokens in admission records. Let the
credentials owner retain resulting accounts.

For live delivery, retain bounded queues before mailboxes and release
subscriptions after disconnect. Capture status, progress, pending ownership, and
cursor together. Advance a client's cursor only after successful delivery. Keep
large arguments and results in bounded content reads rather than per-client
buffers.

## Verify the change

Put each check in the cheapest tier that can observe its defect
([test tiers](../robot-docs/testing.md)). Check identity, admission and stream
rules against the owning module in process. When an encoder gains a variant or a
field, add it to the generator of the
[`openapi_encodings` contract](../robot-docs/testing.md#cross-language-contracts),
which validates every generated value against `docs/openapi.yaml`. Use the
shared real-daemon harness for wiring only the assembled daemon has, and extend
an existing scenario where possible. The Go end-to-end suite validates the real
responses it meets against the contract, because a hand-built example does not
replace either check.

Exercise the failure modes the operation introduces. For durable mutations,
check response loss, same-ID replay, conflicting intent, and post-failure state.
For settings persistence, place real interruption points around the commit
decision. For streams, check reset, stale generations, callback failure, and
overflow where affected.

Use controlled transport tests for malformed responses and uncertain network
outcomes a healthy daemon cannot reliably produce. Put parser and concurrency
checks in the cheapest tier that reaches them, and keep the end-to-end scenario
for the wiring. Do not add tests that require exact prose, Markdown headings, or
source indentation.

Run the relevant tests and the repository commit gate. Report what ran and which
failure boundaries remain untested. Link
[existing verification evidence](http-api-design.md#verification) when it helps
a reviewer, but do not treat that list as proof of complete coverage.
