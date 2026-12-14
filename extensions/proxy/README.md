# Proxy (`albedo_ext_proxy`)

`"proxy"` ([`extension.gleam`](src/albedo_ext_proxy/extension.gleam), off by
default) exposes OpenAI Chat Completions and Anthropic Messages, with
Anthropic's Files API, over saved provider profiles. See
[authentication](../../robot-docs/auth.md) and
[models](../../robot-docs/models.md).

- **Requires**: `[]`
- **Uses**: `capability.Models`, `capability.Upstream`
- **Tables**: `proxy_turns`, `proxy_files`
- **Plugins**: `ServicePlugin`

## Endpoint

Routes under `/extensions/proxy`:

- `GET /v1/models`
- `GET /v1/models/{id}`
- `POST /v1/chat/completions`
- `POST /v1/messages`
- `POST /v1/files`, `GET /v1/files`
- `GET /v1/files/{id}`, `DELETE /v1/files/{id}`

Default admission requires the daemon token. Setting
`ALBEDO_PROXY_ALLOW_ANONYMOUS=1` switches these routes to `LocalAccess`. The
POST routes admit a body of any size, the others 65,536 bytes. Messages and
Files routes take the `beta=true` query Anthropic's SDKs add, and
`GET /v1/files` takes `limit` (1 to 1000, default 20).

An oversized body on these relay routes is read and discarded, up to four times
the limit within 30 seconds, before the daemon answers 413 and closes the
connection, so a client that writes its whole body before reading sees the 413
instead of a reset. `albedo proxy`'s front
([`proxyserver`](../../cli/internal/webui/proxyserver/server.go)) forwards a body of
any size unless `--max-request-bytes N` sets a limit (`--save` keeps it for the
login service). With a limit it refuses a larger body with the same 413 and
drain (at most 128 MB), whether its request log is on or off. It accepts the
proxy key as `Authorization: Bearer` or as `x-api-key`. Its own errors, and the
daemon's relay errors, carry `type: "error"` and an `error` object that both
OpenAI and Anthropic clients read.

Service routes receive the whole body in memory, so an uncapped request of
pictures costs the daemon its size. A client that uploads its pictures once (see
[Files](#files)) sends kilobytes per turn instead.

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

## Messages

[`messages.gleam`](src/albedo_ext_proxy/messages.gleam) reads an Anthropic
Messages request into the same conversation Chat Completions builds
(`chat.Completion`), so every route serves both wires and carried turns replay
the same way: the first `tool_use` id the client sees carries the saved turn's
token. `system` (a string or text blocks) becomes the instructions,
`output_config.effort` the effort, `stop_sequences`, `tool_choice` (with
`disable_parallel_tool_use`), `temperature` and `top_p` the options, and custom
tools their tools. User content takes text, images (base64 or a `file` source),
and `tool_result` blocks of text and images; a `tool_result` with `is_error` is
prefixed `[tool error]`. Assistant content takes text, thinking (its signature
is not checked; a carried turn replays its own) and `tool_use`. Documents, image
URLs and server tools are refused with 400. Unknown top-level fields are logged
at debug level and ignored.

A reply is a `message` object, or a server-sent event stream: `message_start`,
then `content_block_start`, `content_block_delta` (`text_delta`,
`thinking_delta`, `input_json_delta`) and `content_block_stop` per block, then
`message_delta` with the stop reason and usage, and `message_stop`. Thinking
blocks carry an empty signature. A text or thinking block stops when another
block starts; a `tool_use` block stays open until the turn settles, so the rest
of its arguments can still follow, and a call the provider never announced goes
whole at the end. A failed upstream ends the stream with an `error` event.
`input_tokens` excludes cache reads and writes, as Anthropic counts it. Errors
use Anthropic's shape, typed by status (`invalid_request_error`,
`not_found_error`, `request_too_large`, `api_error`).

## Files

[`files.gleam`](src/albedo_ext_proxy/files.gleam) serves Anthropic's Files API
without keeping the bytes. `POST /v1/files` reads the multipart `file` part and
passes it to the file store of a profile's upstream (`Upstream.files`, which
only the [Claude](../claude/README.md) extension offers), then records the id
the provider answers in `proxy_files`: the profile, filename, MIME type, size,
picture dimensions read from the header (0 for anything else), creation time and
last use. The profile is the one named in the `x-albedo-profile` header, else
the only saved profile whose upstream keeps files; with none or several, the
upload is refused with 400. `GET` lists or describes recorded files in
Anthropic's metadata shape, and `DELETE` deletes the file upstream before
forgetting it.

A Messages request may name a file only if this proxy issued it through the
profile the request goes to. Any other id, including one the provider holds but
the proxy never issued, is refused with 400 before the upstream is called. Every
peer of a daemon shares one proxy key, so the proxy, not a client, owns the
files: any key holder may name or delete any file the proxy issued. A named file
becomes a held picture (`types.HeldData`), which the Claude wire sends as
`{"type": "file", "file_id": …}`. Only pictures are carried; a file that is not
a PNG, JPEG or WebP is refused as an image.

A route whose upstream keeps no files cannot carry a held picture, so the
request is refused with 400 asking for the picture inline. The proxy does not
fetch the file to inline it: Anthropic serves back only files its tools created,
not uploads, and keeping a copy would defeat the point of uploading. Files
belong to the Anthropic account that uploaded them; a profile that rotates
between accounts may be refused a file another account holds, which Anthropic
answers and the proxy relays as 502.

A file nobody named for 30 days (`files.kept_seconds`, the same window as saved
turns) is deleted upstream and then forgotten by a background sweep that runs
after each upload, at most 50 files at a time. Naming a file in a request counts
as use, refreshed at most once a day. A file whose deletion fails stays for the
next sweep. A client that still names a swept file gets a 400 naming its
`file_id`; that request fails, and Albedo's Anthropic clients purge their file
cache on it and send the picture inline from the next one.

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
