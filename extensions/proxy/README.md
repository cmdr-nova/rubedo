# Proxy (`albedo_ext_proxy`)

`"proxy"` ([`extension.gleam`](src/albedo_ext_proxy/extension.gleam), off by
default) exposes an OpenAI-compatible Chat Completions service over saved
provider profiles. See [authentication](../../robot-docs/auth.md) and
[models](../../robot-docs/models.md).

- **Requires**: `[]`
- **Uses**: `capability.Models`, `capability.Upstream`
- **Tables**: `[]`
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
to avoid per-entry quadratic settings reads. `GET /v1/models/{id}` resolves
`<profile>/<model>` (with a literal slash or `%2F`) or a bare profile name (its
saved model), returning 404 only for unknown profiles.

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

## State

[`chat.carry`](src/albedo_ext_proxy/chat.gleam) packs provider-specific turn
state into URL-safe base64 zlib payloads (`chat.unpack` caps decompression at 4
MiB) and replays carried turns verbatim only to the originating profile. Invalid
or altered state falls back to portable replay.

Synthetic conversation IDs (`proxy-` plus 12 SHA-256 hex bytes) can also key
provider metadata. The seed includes the first user message and hashes of its
inline media. One example is
[Antigravity state](../../robot-docs/provider-requests.md#antigravity-metadata).
Normal session deletion does not remove those synthetic rows from the daemon
database.
