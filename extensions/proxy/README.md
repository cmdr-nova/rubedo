# Proxy (`albedo_ext_proxy`)

`"proxy"` ([`extension.gleam`](src/albedo_ext_proxy/extension.gleam), off by
default) exposes an OpenAI-compatible Chat Completions service over saved
provider profiles. See [authentication](../../robot-docs/auth.md) and
[models](../../robot-docs/models.md).

- **Requires**: `[]`
- **Uses**: `capability.Models`, `capability.Upstream`
- **Tables**: `proxy_turns`
- **Plugins**: `ServicePlugin`

## Endpoint

Routes under `/extensions/proxy`:

- `GET /v1/models`
- `GET /v1/models/{id}`
- `POST /v1/chat/completions`

Default admission requires the daemon token. Setting
`ALBEDO_PROXY_ALLOW_ANONYMOUS=1` switches these routes to `LocalAccess`.

`GET /v1/models` returns `<profile>/<model>` entries (the saved model for custom
endpoints, or the provider catalogue when available) with nonstandard `errors`
and `efforts` fields. Listing reads `Daemon.efforts` and `every_settings` once
to avoid per-entry quadratic settings reads. An entry whose model the cached
catalogs (`Daemon.model_info`) list input modalities for also carries
`architecture.input_modalities` and `architecture.output_modalities: ["text"]`,
the shape the generic OpenAI-compatible extension reads. The inputs are the
catalog's, kept only where a client can send them through the proxy to the
route's upstream (`Daemon.upstream`, resolved per entry): `image` unless the
upstream takes no images, `audio` when its clip types include WAV or MP3
(`types.chat_audio`), and no video or files, which the proxy has no part for.
Without catalog modalities, or when the upstream does not resolve, the entry has
no `architecture`, and clients fall back to their own lookup.
`GET /v1/models/{id}` resolves `<profile>/<model>` (with a literal slash or
`%2F`) or a bare profile name (its saved model), returning 404 only for unknown
profiles.

## Translation

[`chat.gleam`](src/albedo_ext_proxy/chat.gleam) splits `model` at the first
slash, defaulting to the profile's saved model. `chat.from_fields` accepts the
fields in `request_fields`, logs unknown fields at debug level, and validates
options, tool counts, and token limits, returning 400 on invalid input.

`reasoning_effort` or `reasoning.effort` must be a valid
[`Effort`](../../packages/albedo_model/src/albedo_model.gleam) supported by the
profile's model catalogue (or Bedrock Converse table). Otherwise,
`chat.check_effort` returns 400 naming accepted efforts before calling upstream.
`none` works only when listed in the model's catalogue. Non-streaming upstream
errors return 502, and SSE streams end with `[DONE]`. A streaming client that
disconnects ends its upstream request even while the provider is idle.

## Thinking

For thinking models, reasoning tokens count toward `max_tokens` or
`max_completion_tokens` and `completion_tokens`. Running out of budget while
thinking ends with `finish_reason: "length"` and little or no text.
`completion_tokens_details.reasoning_tokens` is omitted when the upstream
provider does not report a count (including Claude). Claude models think by
default when no effort is given. Because Claude's catalogue has no `none`
option, pick a lower supported effort such as `low` to reduce thinking budget
usage.

## Streaming

Text and thinking stream as `delta.content` and `delta.reasoning_content`. Tool
calls stream as the Chat Completions spec describes: each call's first chunk
carries its `index`, `id`, `type` and `function.name`, and later chunks carry
the same `index` and fragments of `function.arguments`. Indices count from 0 in
the order calls first appear.

A call streams once its provider announces it with
[`CallStarted`](../../packages/albedo_model/src/albedo_model.gleam), the id and
name the turn's `tool_calls` will give it, before its argument fragments. The
closing chunk adds what the settled turn has beyond the streamed fragments
(Claude settles an empty input as `{}`), and sends whole every call that was
never announced. A provider that rewrote arguments it already streamed cannot
take them back; the proxy logs it.

## State

Providers need a tool-calling turn's own output back on the next request: signed
thinking, encrypted reasoning, item ids. Clients echo only the call ids, so the
proxy saves that output in `proxy_turns`
([`turns.gleam`](src/albedo_ext_proxy/turns.gleam)) under a random token, and
the first call the client sees gets the id `<provider id>__albedo__<token>`. A
streamed reply mints the token before its first call goes out and saves the row
when the turn ends, before the closing chunks; a nonstreaming reply saves it
before answering. A request that echoes the id replays the saved output verbatim
to the profile that produced it, and other profiles get portable history.

A row lasts 30 days from its last use, and replaying it counts as use (refreshed
at most once a day). Saving a turn deletes the expired rows through the
`last_used` index. There is no size bound beyond that: the table grows with
model output over the window, compressed with zlib.

A token no row answers, a store that cannot be read, or state that does not read
back replays the turn portably, and the proxy logs the reason (`chat.Lost`). Ids
from before the store carried the state itself as URL-safe base64 zlib; the
proxy still reads those (decompression capped at 4 MiB) and no longer writes
them.

Synthetic conversation IDs (`proxy-` plus 12 SHA-256 hex bytes) can also key
provider metadata. The seed includes the first user message and hashes of its
inline media. One example is
[Antigravity state](../../robot-docs/provider-requests.md#antigravity-metadata).
Normal session deletion does not remove those synthetic rows from the daemon
database.
