# Audio and video input

A model can read audio and video clips beside text and images. A clip travels as
a [`types.Image`](../packages/albedo_model/src/albedo_model.gleam) whose MIME
type is one of `types.clip_types`, and `types.media_kind` tells a picture from
an audio or video clip. A clip has no dimensions, so its width and height are 0.
Everything that carries images carries clips: user uploads, tool results, the
transcript, the image store, and history reads.

## Formats and limits

[`albedo_image/clip`](../packages/albedo_image/src/albedo_image/clip.gleam)
reads the MIME type from the clip's container and refuses a clip cut short where
the container can tell:

| Type         | Container                        | Checked                                                   |
| ------------ | -------------------------------- | --------------------------------------------------------- |
| `audio/wav`  | RIFF `WAVE`                      | The RIFF size covers the file, with a `fmt ` chunk.       |
| `audio/mpeg` | MP3 frames, optional ID3v2       | The first frame header is MPEG layer III.                 |
| `audio/aac`  | ADTS frames, optional ID3v2      | The frames run exactly to the end.                        |
| `audio/flac` | `fLaC`                           | STREAMINFO first, then metadata blocks and a frame.       |
| `audio/ogg`  | Ogg pages                        | The pages run to the end; the first opens an audio codec. |
| `audio/mp4`  | ISO BMFF, brand `M4A ` or `M4B ` | Top-level boxes cover the file, one of them `moov`.       |
| `video/mp4`  | ISO BMFF, any other brand        | As `audio/mp4`. QuickTime (`qt  `) is refused.            |
| `video/webm` | EBML with DocType `webm`         | The segment runs to the end, or its size is unknown.      |

Matroska other than WebM, QuickTime, and Ogg video are refused. Nothing decodes
the audio or the pictures, so a clip that passes may still fail to play.

`albedo_image.inspect_media` reads pictures and clips and `albedo_image.inspect`
reads pictures only. Use
[`image.media_from_base64`](../packages/albedo_sdk/src/albedo_sdk/image.gleam)
where a clip may arrive and `image.from_base64` where only a picture may, as
image generation references and the proxy's `image_url` parts do. A stored clip
read again is matched by `albedo_image.matches` against its first bytes only.

A clip holds at most `types.max_clip_bytes` (20 MiB) decoded, a picture
`types.max_image_bytes` (5 MiB); `types.max_bytes(mime)` picks the bound, and
validation, uploads and stored rows all read it. A cell attaches at most 4
pictures and clips together. Its pictures hold 5 MiB together, which keeps the
result inside the kernel link's 8 MiB frame. Each clip may hold 20 MiB and a
cell's clips 40 MiB together, because clips cross the link in raw parts beside
the result (see [Kernel](kernel.md#session-layer)). The kernel's
[`clip_type`](../python/albedo_capture.py) ports the Gleam reader so the cell
fails at the call.
[`clip_header_parity_test`](../apps/albedo/test/albedo/composition/clip_header_parity_test.gleam)
holds the two to one answer over fixtures cut from real encoder output. Change
both readers together.

Size estimates count a clip at one token per 400 decoded bytes in
[`size.gleam`](../packages/albedo_model/src/albedo_model/size.gleam), because
its header gives no duration. Provider usage corrects the estimate.

## Which models read clips

`types.ImageLimits.media` names the clip types a session's provider reads. Each
upstream declares what its wire carries:

- Gemini `inlineData` takes every type (`types.gemini_clips`): Vertex,
  Antigravity's Gemini models, and OpenCode Go's Gemini route.
- Chat Completions `input_audio` takes WAV and MP3 (`types.chat_audio`): the
  OpenAI-compatible extension on that protocol, and OpenCode Go's Chat route.
- Every other wire, the Responses API and Anthropic Messages included, takes
  none.

[`runtime.upstream`](../apps/albedo/src/albedo/runtime.gleam) keeps only the
types whose kind, `audio` or `video`, the model's catalog lists in
`input_modalities`. Unlike images, a model no catalog describes reads no clips,
unless this daemon saw a catalog answer for its endpoint and model in the last
week: that answer stands, so a model dropping out of a catalog does not turn the
clips in its sessions into notes and back. The memory ends with the daemon.
Albedo reads only image support from Antigravity's discovery, so its
[catalog](../extensions/antigravity/src/albedo_ext_antigravity/catalog.gleam)
lists audio and video for its Gemini models.

### The request gate

`types.readable_input` turns every clip a provider does not read into a note in
its message, such as `[1 clip(s) omitted: this model does not read audio/wav]`.
It also stands for a text-only model's pictures. The
[model loop](../apps/albedo/src/albedo/model_loop/loop.gleam) applies it when it
builds a request, and `runtime.upstream` wraps every upstream's `stream` and
`count` with it, so no request reaches a wire with a clip it would refuse,
whoever built it. The transcript keeps the clip. A session that switches back to
a model that reads it sends it again.

A new clip is refused where it arrives:

- `show_media` raises in the cell, naming the types the model reads. The daemon
  checks a cell's clips again with `types.media_refusal` and reports the ones it
  drops in `image_errors`.
- A message's image is refused with 409 `image_rejected` by the session's
  `refused_image` check, whether it came inline or as an upload.

`types.readable_request` applies `readable_input` to a whole request, then keeps
clips newest first within `types.request_clip_budget` (64 MiB of base64). Older
clips past it become
`[N clip(s) omitted: newer clips fill this request's media budget]`, so a
session that keeps attaching clips is not refused for its size. `runtime`'s
wrapper is where the budget applies. Antigravity answered a 100 MB request with
a 75 MiB WAV inline; no other wire's ceiling has been measured, so the budget is
one constant rather than a per-wire limit.

Gemini nests only pictures in a function response. The
[Gemini](../packages/albedo_gemini/src/albedo_gemini/request.gleam) and
[Antigravity](../extensions/antigravity/src/albedo_ext_antigravity/wire.gleam)
encoders send a tool result's clips in the following user turn, labelled
`Tool result media:`.

## The kernel

`show_media(source, *sources)` attaches images and clips as bytes or paths,
telling them apart by their headers; `show_image` is the same function. Each
call refuses a file cut short or a clip of a type the model does not read. A
nested `cells.run` passes its attachments on to the outer cell. Plugins attach
either with `api.attach_media`, and `rem.show_media(path)` (or `rem.show_image`)
reads one from a remote host, up to the same 20 MiB. `files.image(index)`
returns an uploaded clip's bytes too. The daemon sends the model's types to the
kernel in each `execute` message as `media`.

## Storage

A clip is stored as an image: its payload in the `images` table under its
content hash, and the transcript row or cell result keeps the packed
`{image, Mime, {stored_data, Hash, Size}, 0, 0, Bytes}`. The layout is the one
in [Persisted terms](migrations.md#persisted-terms), so no migration runs. A
loaded history reads stored clips lazily, like stored images.

A build from before clips loads a stored clip row without checking its type and
sends it to its provider as an image, which the provider refuses. A session that
holds a clip fails on such a build until a newer one opens it again.

## Clients

The history image route serves a clip with its own `Content-Type`. It ignores
`edge` for a clip, and answers one `Range: bytes=` range with a 206, which media
players use to seek. The [OpenAPI](../docs/openapi.yaml) `ImageUpload` enum
lists the clip types.

### Raw uploads

`PUT /sessions/{session_id}/uploads/{upload_id}` takes a picture or clip as its
own bytes, its `Content-Type` naming the MIME type, so a 20 MiB clip does not
travel as base64 inside a message.
[`http_uploads`](../apps/albedo/src/albedo/http/http_uploads.gleam) admits the
route with a body limit of `types.max_clip_bytes`, and
[`media_uploads`](../apps/albedo/src/albedo/attachments/media_uploads.gleam)
checks the bytes with `image.media_from_base64` against the declared type, then
keeps them in `$ALBEDO_HOME/uploads/<session>/<upload_id>`. A repeat with the
same bytes answers the same upload; other bytes under that ID are `id_conflict`,
even when both arrive at once: saves to one home take turns under an
[`albedo_process/lock`](../packages/albedo_process/src/albedo_process/lock.gleam),
which also keeps two uploads from both taking the last room under the bound. A
message names it with `{"upload": id}` in `images`, beside inline
`{mime_type, data}` entries, which the terminal and ACP clients still send. The
message reads and checks the bytes again at admission, so the model's gate
applies to the model the session has then.

An upload waits until a message the session accepts takes it, which deletes the
file. A resend of that message, from a client that lost its answer and uploaded
again, deletes it again. A message the session refuses, a clip its model cannot
read among them, leaves the upload for the next try. One no message takes
expires a day after it was written: reads past that treat it as gone, each new
upload deletes expired ones first, and the maintenance sweep deletes the rest.
Deleting a session deletes its uploads with it. Together, the uploads waiting
across every session hold at most 256 MiB; past that a new one is refused with
429 `uploads_full`. A message naming an upload that is unknown, expired or
already taken is refused with 409 `upload_unknown`.

The [web client](web.md) takes clips in the composer and plays them in messages
and tool results with [`Clips.svelte`](../web/src/lib/chat/Clips.svelte). A
clip's marker names its kind, `[Audio #n]` or `[Video #n]`, numbered with the
pictures' `[Image #n]`, so the model reads which attachment each one is. The
daemon does not parse markers; both clients write them, and the
[terminal client](tui.md) titles a clip's card with its kind and type.

## Related pages

- [All topics](README.md)
- [Models](models.md)
- [Kernel](kernel.md)
- [Migrations](migrations.md)
- [Web client](web.md)
