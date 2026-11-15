# Usage feed

The usage feed drives the `usage-core` executable to obtain provider account and
limit reports. [`usage_feed.gleam`](../src/albedo/harness/sdk/usage_feed.gleam)
owns the round loop, report types, executable resolution, and request answers.
[`subprocess.gleam`](../src/albedo/harness/sdk/subprocess.gleam) owns the
command policy. The port binding
[`albedo_usage_core.erl`](../src/albedo/harness/sdk/albedo_usage_core.erl) owns
the port I/O, the timeout kill, and the stdout cap it is given. The daemon quota
component consumes the report in
[`quota.gleam`](../src/albedo/daemon/quota.gleam).

## Rounds and errors

`fetch(provider, credential, now_ms)` sends a JSON envelope to a fresh
`usage advance -` process on each round. The envelope contains the credential
and prior responses on stdin, not in arguments. The driver parses the last
nonempty output line as a report, an error, or requests to answer. It stops
after six rounds. See `fetch`, `loop`, and `step` in
[`usage_feed.gleam`](../src/albedo/harness/sdk/usage_feed.gleam).

A core error step becomes `Ok(Report(error: Some(...)))`. Driver failures,
including missing executable, invalid output, timeout, or exceeding the round
limit, return `Error`. A transport error becomes an HTTP answer with status 0
and a reason body.

## Request execution

`usage_feed.http_request` sends HTTP requests through
[`sdk/http`](../src/albedo/harness/sdk/http.gleam) with a 30-second timeout. It
moves the `content-type` header into the request body and defaults it to
`application/json`. A method that `sdk/http` does not send answers status 0 with
the body `invalid_method`. Command requests receive an environment limited to
PATH, HOME, locale, timezone, and proxy variables. Their timeout defaults to 15
seconds and is capped at 60 seconds. Stdout is capped at 64 KiB. An unavailable
command or timeout returns status 126. See `execute` and `command_environment`
in [`subprocess.gleam`](../src/albedo/harness/sdk/subprocess.gleam). The timeout
cleanup in `kill` uses a `kill` executable on PATH. Core Erlang callers reach
`command_env` and `kill` in
[`albedo_usage_core.erl`](../src/albedo/harness/sdk/albedo_usage_core.erl).

The executable resolves through `ALBEDO_USAGE_CORE` when set, otherwise
`priv/bin/usage` and then PATH. The priv directory comes from
[`albedo_priv:dir`](../src/albedo/albedo_priv.erl), which the daemon pins at
boot. An invalid override does not fall back to the bundled binary. Envelope and
response data can contain credentials and must not be logged. Resolution is
`resolve` in [`usage_feed.gleam`](../src/albedo/harness/sdk/usage_feed.gleam).

## Report and packaging

`Report` contains optional account ID, email, plan, and error, plus a list of
`Limit` values. Limits include an ID, label, status, and optional usage, window,
reset, and scope fields. Their decoding is in
[`usage_feed.gleam`](../src/albedo/harness/sdk/usage_feed.gleam). The external
core is pinned in [`flake.nix`](../flake.nix) and built by
[`usage-core.nix`](../nix/packages/usage-core.nix). Provider-specific semantics
belong to that pinned dependency, not this page.

Keep the package's `-Dcpu=baseline` build flag. Distributed binaries must not
require the build host's CPU extensions.

## Related pages

- [All topics](README.md)
- [Change guidance](contributing.md)
- [Quota](quota.md)
- [Model authentication](auth.md)
