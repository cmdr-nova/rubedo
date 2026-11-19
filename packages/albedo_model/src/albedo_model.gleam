//// The provider-neutral model types: a request and its inputs, tools and
//// options, the stream events and finished turn a provider answers with,
//// replay items carried between turns, images, usage, and typed errors and
//// refusals. Each protocol package encodes and decodes its own wire to and
//// from these.
////
//// Sessions persist some of these constructors as external terms, so keep
//// their names, field order and arity (robot-docs/migrations.md, "Persisted
//// terms").

import albedo_http/body as request_body
import albedo_json
import gleam/bit_array
import gleam/bool
import gleam/crypto
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/float
import gleam/int
import gleam/json.{type Json}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/pair
import gleam/result
import gleam/string

/// Loads this module, whose code names the constructors persisted images,
/// replay items and inputs hold: loading it creates their atoms, which a safe
/// `binary_to_term` of a persisted term needs (robot-docs/migrations.md,
/// "Persisted terms"). A decoder calls it before decoding, so a rename breaks
/// the build instead of the decode.
pub fn preload() -> Nil {
  Nil
}

pub type Protocol {
  Responses
  ChatCompletions
}

/// The protocol's saved-name form, as profiles and carried proxy state spell it.
pub fn protocol_name(protocol: Protocol) -> String {
  case protocol {
    Responses -> "responses"
    ChatCompletions -> "chat_completions"
  }
}

pub fn protocol_decoder() -> decode.Decoder(Protocol) {
  decode.string
  |> decode.then(fn(name) {
    case name {
      "responses" -> decode.success(Responses)
      "chat_completions" -> decode.success(ChatCompletions)
      _ -> decode.failure(Responses, "protocol")
    }
  })
}

pub const max_image_bytes = 5_242_880

pub const max_image_encoded_bytes = 6_990_508

/// Clips run longer than pictures need: 20 MiB holds minutes of compressed
/// audio or a short video.
pub const max_clip_bytes = 20_971_520

pub const max_clip_encoded_bytes = 27_962_028

/// The most base64 bytes of clips one request carries: Antigravity took a
/// 100 MB request, and two clips at the bound fit with room for the rest. A
/// clip that would take a session's history past it is refused where it
/// arrives, so a clip in history is never dropped from a later request to
/// make room for a newer one (`within_clip_budget`).
pub const request_clip_budget = 67_108_864

pub const max_image_edge = 16_384

const max_image_pixels = 40_000_000

/// The images a provider accepts. `max_edge` must hold for every image of
/// every request the session will send, so it is the strictest bound the
/// provider applies as a conversation grows, not the one for a lone image.
/// `max_images` is how many one request may carry, when the provider says.
/// `vision` is what a renderer needs to size images for the provider.
/// `media` names the audio and video types (`clip_types`) it reads; it is
/// sent no clip of any other type. `fidelity` is how much of a clip its model
/// takes in.
pub type ImageLimits {
  ImageLimits(
    max_edge: Int,
    max_images: Option(Int),
    vision: VisionProfile,
    media: List(String),
    fidelity: Fidelity,
  )
}

/// How much of a clip a provider's model takes in, which a wire declares
/// beside the types it reads. A clip is sent with every request after it, so
/// one past what the model uses goes out as a smaller copy made to these
/// bounds (`runtime/media_copies`). `max_fps` is the most frames a second a
/// request may ask a video to be sampled at; `None` when the wire cannot ask.
/// `tokens` is what the model is billed for a clip, when its provider says.
pub type Fidelity {
  Fidelity(
    audio: Option(AudioCopy),
    video: Option(VideoCopy),
    max_fps: Option(Float),
    tokens: Option(ClipTokens),
  )
}

/// Tokens for a second of `audio` and for each video `frame` sampled.
pub type ClipTokens {
  ClipTokens(audio: Int, frame: Int)
}

/// Audio copied as mono MP3 at `rate` Hz and `kbps`, from clips of the
/// `sources` types.
pub type AudioCopy {
  AudioCopy(sources: List(String), rate: Int, kbps: Int)
}

/// Video copied as H.264 MP4 with its longer side at most `edge` pixels and
/// its sound as `audio`, at the frame rate its request samples it at: `fps`
/// unless the request asks for another.
pub type VideoCopy {
  VideoCopy(edge: Int, fps: Float, audio: AudioCopy)
}

/// A model that takes every clip whole, or a wire nobody measured.
pub const full_fidelity = Fidelity(None, None, None, None)

/// Gemini reduces audio to 16 kbps and merges its channels
/// (ai.google.dev/gemini-api/docs/audio), so a 16 kHz mono MP3 at 32 kbps
/// keeps all it hears. It samples video at 1 fps unless a request asks
/// otherwise (ai.google.dev/gemini-api/docs/video-understanding), at 70
/// tokens a frame by default and 280 at high media resolution; Gemini 2
/// counted a 768 px tile of a picture as 258, so frames at that edge keep
/// what even the high setting reads. Google Cloud's reference types
/// `videoMetadata.fps` as a double above 0 and at most 24; ai.google.dev
/// states no range. Audio costs 32 tokens a second
/// (ai.google.dev/gemini-api/docs/audio) and a frame 70
/// (ai.google.dev/gemini-api/docs/media-resolution).
pub const gemini_fidelity =
  Fidelity(
    Some(AudioCopy(gemini_audio_sources, 16_000, 32)),
    Some(VideoCopy(768, 1.0, AudioCopy([], 16_000, 32))),
    Some(24.0),
    Some(ClipTokens(audio: 32, frame: 70)),
  )

const gemini_audio_sources = [
  "audio/wav", "audio/mpeg", "audio/aac", "audio/flac", "audio/ogg", "audio/mp4",
]

/// OpenAI documents no sample rate for `input_audio`, so only a WAV, the
/// lossless type it reads, is copied, at 64 kbps and 24 kHz mono, the rate its
/// Realtime API takes audio at; an MP3 may already be all the model hears.
pub const chat_fidelity =
  Fidelity(Some(AudioCopy(["audio/wav"], 24_000, 64)), None, None, None)

/// How a provider reads and carries images, beyond what it refuses:
/// `geometry` is the vision stack whose glyph legibility frames are sized for,
/// `uploaded` is whether images reach it through a files API rather than inline
/// in the request, and `frame_cap` is how many frames a request may carry when
/// `max_images` states no count.
pub type VisionProfile {
  VisionProfile(geometry: VisionGeometry, uploaded: Bool, frame_cap: Int)
}

pub type VisionGeometry {
  AnthropicGeometry
  OpenaiGeometry
  GeminiGeometry
  /// A provider that does not say which stack answers.
  DefaultGeometry
}

/// oh-my-pi's floor for a provider nobody measured; the strictest seen is 5.
pub const default_vision = VisionProfile(DefaultGeometry, False, 5)

pub const anthropic_vision = VisionProfile(AnthropicGeometry, False, 90)

pub const openai_vision = VisionProfile(OpenaiGeometry, False, 200)

pub const gemini_vision = VisionProfile(GeminiGeometry, False, 200)

/// The bounds albedo itself validates images against, for a provider that
/// states none of its own.
pub const any_images =
  ImageLimits(max_image_edge, None, default_vision, [], full_fidelity)

/// Anthropic takes an 8000px image alone, but once a request carries more
/// than 20 images every one of them, old turns and tool results included,
/// must fit in 2000px. A working session passes 20 quickly, so that is the
/// bound an image is held to from the start. A request carries at most 100.
/// It is Anthropic's rule, so it follows the model family to every route.
pub const anthropic_images =
  ImageLimits(
    max_edge: 2000,
    max_images: Some(100),
    vision: anthropic_vision,
    media: [],
    fidelity: full_fidelity,
  )

/// The audio and video types an image may hold besides pictures, as
/// `albedo_image/clip` reads them from their containers.
pub const clip_types = [
  "audio/wav", "audio/mpeg", "audio/aac", "audio/flac", "audio/ogg", "audio/mp4",
  "video/mp4", "video/webm",
]

/// Gemini reads every clip type inline.
pub const gemini_clips = clip_types

/// Chat Completions' `input_audio` takes WAV and MP3.
pub const chat_audio = ["audio/wav", "audio/mpeg"]

/// What an image holds: a picture, or an audio or video clip.
pub type MediaKind {
  Picture
  Audio
  Video
}

pub fn media_kind(image: Image) -> MediaKind {
  case image.mime_type {
    "audio/" <> _ -> Audio
    "video/" <> _ -> Video
    _ -> Picture
  }
}

/// The text that introduces a tool result's attachments where a wire sends
/// them after the result, naming clips once there are any.
pub fn attached_label(images: List(Image)) -> String {
  case list.all(images, fn(image) { media_kind(image) == Picture }) {
    True -> "Tool result image:"
    False -> "Tool result media:"
  }
}

/// Why a provider held to `limits` refuses `image`: a picture over its edge,
/// a clip of a type it does not read, or a video asking for a frame rate it
/// does not take. `None` when it takes it.
pub fn media_refusal(limits: ImageLimits, image: Image) -> Option(String) {
  let readable = list.contains(limits.media, image.mime_type)
  case media_kind(image), clip_fps(image), limits.fidelity.max_fps {
    Picture, _, _ -> image_refusal(limits, image)
    _, _, _ if !readable -> Some("this model does not read " <> image.mime_type)
    _, None, _ -> None
    _, Some(_), None -> Some("this model takes no fps for a video")
    _, Some(fps), Some(most) if fps >. most ->
      Some(
        "this model samples a video at "
        <> decimal(most)
        <> " fps at most, not "
        <> decimal(fps),
      )
    _, Some(_), Some(_) -> None
  }
}

/// `value` as a person writes it, without a trailing `.0`.
pub fn decimal(value: Float) -> String {
  let whole = float.truncate(value)
  case int.to_float(whole) == value {
    True -> int.to_string(whole)
    False -> float.to_string(value)
  }
}

/// `input` as a provider held to `limits` reads it: every picture of a model
/// that reads text only, and every clip it does not read, becomes a note in
/// its message. The transcript keeps them for a model that reads them.
pub fn readable_input(limits: ImageLimits, input: Input) -> Input {
  case input {
    UserImage(text, images) ->
      case readable_images(limits, images) {
        #(_, "") -> input
        #([], note) -> User(text <> note)
        #(kept, note) -> UserImage(text <> note, kept)
      }
    ToolOutput(id, output, images) ->
      case readable_images(limits, images) {
        #(_, "") -> input
        #(kept, note) -> ToolOutput(id, output <> note, kept)
      }
    _ -> input
  }
}

/// The images of one message a provider held to `limits` reads, each video
/// at a frame rate it takes, and the notes that say what changed.
fn readable_images(
  limits: ImageLimits,
  images: List(Image),
) -> #(List(Image), String) {
  let #(kept, note) = unreadable(limits, images)
  let #(notes, kept) =
    list.map_fold(kept, [], fn(notes, image) {
      case sampled(limits.fidelity.max_fps, image) {
        #(image, "") -> #(notes, image)
        #(image, note) -> #([note, ..notes], image)
      }
    })
  #(kept, note <> string.concat(list.reverse(notes)))
}

/// A video asked to be sampled faster than `most` is sent at `most`, and to
/// a model that takes no rate, without one; the note says which.
fn sampled(most: Option(Float), image: Image) -> #(Image, String) {
  case clip_fps(image), most {
    Some(fps), Some(most) if fps >. most -> #(
      result.unwrap(with_fps(image, Some(most)), image),
      "\n[1 video sent at "
        <> decimal(most)
        <> " fps, this model's most; asked for "
        <> decimal(fps)
        <> "]",
    )
    Some(fps), None -> #(
      result.unwrap(with_fps(image, None), image),
      "\n[1 video sent without its "
        <> decimal(fps)
        <> " fps: this model samples at its own rate]",
    )
    _, _ -> #(image, "")
  }
}

/// `inputs`, oldest first, with the newest clips within
/// `request_clip_budget` and the older ones a note in their message. Clips
/// are refused where they arrive once they would not fit, so this trims only
/// a history already past the budget: after a switch to a model that is sent
/// larger copies or the originals, or once ffmpeg is gone. Nothing joins such
/// a history until it fits again, so every request trims it the same way.
pub fn within_clip_budget(inputs: List(Input)) -> List(Input) {
  inputs
  |> list.reverse
  |> list.map_fold(0, fn(spent, input) {
    case input {
      UserImage(text, images) ->
        case budgeted(spent, images) {
          #(spent, _, "") -> #(spent, input)
          #(spent, [], note) -> #(spent, User(text <> note))
          #(spent, kept, note) -> #(spent, UserImage(text <> note, kept))
        }
      ToolOutput(id, output, images) ->
        case budgeted(spent, images) {
          #(spent, _, "") -> #(spent, input)
          #(spent, kept, note) -> #(spent, ToolOutput(id, output <> note, kept))
        }
      _ -> #(spent, input)
    }
  })
  |> pair.second
  |> list.reverse
}

/// The images of one message kept once `spent` clip bytes are already in the
/// request, newest first, with the bytes spent after them and the note that
/// stands for the clips left out.
fn budgeted(spent: Int, images: List(Image)) -> #(Int, List(Image), String) {
  let #(spent, kept, dropped) =
    list.fold(list.reverse(images), #(spent, [], 0), fn(acc, image) {
      let #(spent, kept, dropped) = acc
      let size = image_size(image)
      case media_kind(image), spent + size <= request_clip_budget {
        Picture, _ -> #(spent, [image, ..kept], dropped)
        _, True -> #(spent + size, [image, ..kept], dropped)
        _, False -> #(spent, kept, dropped + 1)
      }
    })
  let note = case dropped {
    0 -> ""
    _ ->
      "\n["
      <> int.to_string(dropped)
      <> " clip(s) omitted: newer clips fill this request's media budget]"
  }
  #(spent, kept, note)
}

/// Why clips of `adding` base64 bytes do not join a history whose clips
/// already hold `held` bytes of `request_clip_budget`, or `None` when they fit.
pub fn clip_budget_refusal(held: Int, adding: Int) -> Option(String) {
  case adding > 0 && held + adding > request_clip_budget {
    False -> None
    True ->
      Some(
        "these clips take "
        <> mebibytes(adding)
        <> ", and the session's clips already hold "
        <> mebibytes(held)
        <> " of the "
        <> mebibytes(request_clip_budget)
        <> " one request carries",
      )
  }
}

/// `bytes` in MiB to one decimal, without a trailing `.0`.
pub fn mebibytes(bytes: Int) -> String {
  decimal(float.to_precision(int.to_float(bytes) /. 1_048_576.0, 1)) <> " MiB"
}

/// The images a provider held to `limits` reads, and the note that stands
/// for the rest.
fn unreadable(
  limits: ImageLimits,
  images: List(Image),
) -> #(List(Image), String) {
  let #(kept, dropped) =
    list.partition(images, fn(image) {
      case media_kind(image) {
        Picture -> limits.max_images != Some(0)
        _ -> list.contains(limits.media, image.mime_type)
      }
    })
  let #(pictures, clips) =
    list.partition(dropped, fn(image) { media_kind(image) == Picture })
  let pictures_note = case pictures {
    [] -> ""
    _ ->
      "\n["
      <> int.to_string(list.length(pictures))
      <> " image(s) omitted: this model reads text only]"
  }
  let clips_note = case clips {
    [] -> ""
    _ ->
      "\n["
      <> int.to_string(list.length(clips))
      <> " clip(s) omitted: this model does not read "
      <> string.join(
        list.unique(list.map(clips, fn(clip) { clip.mime_type })),
        ", ",
      )
      <> "]"
  }
  #(kept, pictures_note <> clips_note)
}

/// Why a provider held to `limits` refuses `image`, or `None` when it takes it.
pub fn image_refusal(limits: ImageLimits, image: Image) -> Option(String) {
  let #(_, width, height, _) = image_meta(image)
  case width > limits.max_edge || height > limits.max_edge {
    False -> None
    True ->
      Some(
        int.to_string(width)
        <> "x"
        <> int.to_string(height)
        <> " image is over this model's "
        <> int.to_string(limits.max_edge)
        <> "px edge limit",
      )
  }
}

/// A bounded, header-validated image: a picture, or an audio or video clip
/// (`media_kind`), which has no dimensions. The daemon revalidates decoded
/// bytes before constructing this value; dimensions are display metadata, not
/// decode proof.
pub opaque type Image {
  Image(mime_type: String, data: ImageData, width: Int, height: Int, bytes: Int)
  /// A clip with options every request repeats beside it. Pictures and
  /// plain clips stay `Image`, so the terms earlier daemons stored for them
  /// keep their bytes (robot-docs/migrations.md, "Persisted terms").
  Clip(
    mime_type: String,
    data: ImageData,
    width: Int,
    height: Int,
    bytes: Int,
    options: ClipOptions,
  )
}

/// How a request asks a model to read a clip: a video sampled at `fps`
/// frames a second, above 0.
pub type ClipOptions {
  ClipOptions(fps: Float)
}

/// The tokens `fidelity`'s model is billed for `clip`, which plays for
/// `duration_ms`: its seconds of sound, and for a video its frames at the
/// rate the clip asks for or the wire samples at by default. `None` for a
/// picture, or when the wire publishes no rate.
pub fn clip_tokens(
  fidelity: Fidelity,
  clip: Image,
  duration_ms: Int,
) -> Option(Int) {
  use tokens <- option.then(fidelity.tokens)
  let sound = duration_ms * tokens.audio / 1000
  case media_kind(clip) {
    Picture -> None
    Audio -> Some(sound)
    Video -> {
      let fps =
        option.or(
          clip_fps(clip),
          option.map(fidelity.video, fn(video) { video.fps }),
        )
        |> option.unwrap(1.0)
      let frames = float.ceiling(int.to_float(duration_ms) *. fps /. 1000.0)
      Some(sound + float.round(frames) * tokens.frame)
    }
  }
}

/// The frames a second `image`, a video, asks to be sampled at.
pub fn clip_fps(image: Image) -> Option(Float) {
  case image {
    Clip(options: ClipOptions(fps), ..) -> Some(fps)
    Image(..) -> None
  }
}

/// `image`, a video, sampled at `fps` frames a second, or at the model's own
/// rate with `None`. Whether a model takes that rate is `media_refusal`'s to
/// say.
pub fn with_fps(image: Image, fps: Option(Float)) -> Result(Image, Error) {
  let plain =
    Image(image.mime_type, image.data, image.width, image.height, image.bytes)
  case fps, media_kind(image) {
    None, _ -> Ok(plain)
    Some(fps), Video if fps >. 0.0 ->
      Ok(Clip(
        image.mime_type,
        image.data,
        image.width,
        image.height,
        image.bytes,
        ClipOptions(fps),
      ))
    Some(_), Video -> Error(InvalidRequest("fps must be above 0"))
    Some(_), _ -> Error(InvalidRequest("only a video takes fps"))
  }
}

/// Where an image's base64 payload lives. A saved image is a content hash into
/// the daemon's image table (see `sdk/image_codec`): its bytes are read only
/// while a request body is being written, so a loaded transcript holds
/// references rather than every screenshot it ever showed the model.
pub type ImageData {
  InlineData(data: String)
  /// `size` is the payload's byte length; `read` returns exactly those bytes.
  StoredData(hash: String, size: Int, read: fn() -> Result(String, Nil))
}

pub fn image(
  mime_type: String,
  data: String,
  width: Int,
  height: Int,
  bytes: Int,
) -> Result(Image, Error) {
  use _ <- result.try(image_error(
    mime_type,
    string.byte_size(data) > 0
      && string.byte_size(data) <= max_encoded_bytes(mime_type),
    width,
    height,
    bytes,
  ))
  Ok(Image(mime_type, InlineData(data), width, height, bytes))
}

/// The most decoded bytes an image of `mime_type` may hold.
pub fn max_bytes(mime_type: String) -> Int {
  case list.contains(clip_types, mime_type) {
    True -> max_clip_bytes
    False -> max_image_bytes
  }
}

/// The most base64 bytes an image of `mime_type` may take.
pub fn max_encoded_bytes(mime_type: String) -> Int {
  case list.contains(clip_types, mime_type) {
    True -> max_clip_encoded_bytes
    False -> max_image_encoded_bytes
  }
}

/// The validity contract of `image` and `stored_image`: an allowed MIME type,
/// a nonempty bounded payload, bounded dimensions, and a bounded byte count.
/// A clip has no dimensions, so its width and height are 0.
fn image_error(
  mime_type: String,
  payload: Bool,
  width: Int,
  height: Int,
  bytes: Int,
) -> Result(Nil, Error) {
  let clip = list.contains(clip_types, mime_type)
  let dimensions = case clip {
    True -> width == 0 && height == 0
    False ->
      width > 0
      && height > 0
      && width <= max_image_edge
      && height <= max_image_edge
      && width * height <= max_image_pixels
  }
  case
    mime_type == "image/png"
    || mime_type == "image/jpeg"
    || mime_type == "image/webp"
    || clip,
    payload,
    dimensions,
    bytes > 0 && bytes <= max_bytes(mime_type)
  {
    False, _, _, _ ->
      Error(InvalidRequest(
        "image must be PNG, JPEG, or WebP, or a clip of a type albedo carries",
      ))
    _, False, _, _ -> Error(InvalidRequest("invalid image payload size"))
    _, _, False, _ -> Error(InvalidRequest("invalid image dimensions"))
    _, _, _, False -> Error(InvalidRequest("invalid decoded image size"))
    True, True, True, True -> Ok(Nil)
  }
}

/// A stored image assembled directly, as compaction frames and loaded
/// transcripts need: same validity contract as `image`, payload read lazily.
pub fn stored_image(
  mime_type: String,
  hash: String,
  size: Int,
  read: fn() -> Result(String, Nil),
  width: Int,
  height: Int,
  bytes: Int,
) -> Result(Image, Error) {
  use _ <- result.try(image_error(
    mime_type,
    size > 0 && size <= max_encoded_bytes(mime_type),
    width,
    height,
    bytes,
  ))
  Ok(Image(mime_type, StoredData(hash, size, read), width, height, bytes))
}

/// The SHA-256 of an image's base64 payload, the key the image store files
/// it under, so two copies of one picture have the same identity.
pub fn image_identity(image: Image) -> String {
  case image.data {
    InlineData(data) ->
      crypto.hash(crypto.Sha256, bit_array.from_string(data))
      |> bit_array.base16_encode
      |> string.lowercase
    StoredData(hash, _, _) -> hash
  }
}

/// MIME type, width, height, and decoded byte count.
pub fn image_meta(image: Image) -> #(String, Int, Int, Int) {
  #(image.mime_type, image.width, image.height, image.bytes)
}

pub fn image_data(image: Image) -> ImageData {
  image.data
}

/// The base64 payload's byte length, known without reading a stored payload.
pub fn image_size(image: Image) -> Int {
  case image.data {
    InlineData(data) -> string.byte_size(data)
    StoredData(size: size, ..) -> size
  }
}

pub type Input {
  User(String)
  /// User text and the images attached to it, in attachment order.
  UserImage(String, List(Image))
  Assistant(String)
  ToolOutput(call_id: String, output: String, images: List(Image))
  Replay(ReplayItem)
}

pub type Tool {
  Tool(name: String, description: String, parameters: Json, strict: Bool)
}

pub type Request {
  Request(
    model: String,
    instructions: Option(String),
    input: List(Input),
    tools: List(Tool),
    max_output_tokens: Option(Int),
    options: Options,
  )
}

/// The output limit a wire that requires one sends: the request's own, which
/// `runtime.upstream` fills in, so only a request that bypassed it has none.
pub fn required_output_limit(
  request: Request,
  wire: String,
) -> Result(Int, Error) {
  case request.max_output_tokens {
    Some(tokens) if tokens > 0 -> Ok(tokens)
    Some(_) -> Error(InvalidRequest("max_output_tokens must be positive"))
    None ->
      Error(InvalidRequest(
        request.model <> ": " <> wire <> " requires max_output_tokens",
      ))
  }
}

pub type Purpose {
  GeneralRequest
  SessionTitle
}

/// A reasoning effort a request asks for, lowest first. A provider sends the
/// level its model takes: this one when the model offers it, otherwise the
/// one its own rule picks.
pub type Effort {
  /// No reasoning, for a model that can turn it off.
  NoReasoning
  Minimal
  Low
  Medium
  High
  XHigh
  Max
}

/// The name sessions, profiles, and the API spell `effort` with.
pub fn effort_name(effort: Effort) -> String {
  case effort {
    NoReasoning -> "none"
    Minimal -> "minimal"
    Low -> "low"
    Medium -> "medium"
    High -> "high"
    XHigh -> "xhigh"
    Max -> "max"
  }
}

/// The effort `name` spells, as `effort_name` writes it.
pub fn parse_effort(name: String) -> Result(Effort, Nil) {
  case name {
    "none" -> Ok(NoReasoning)
    "minimal" -> Ok(Minimal)
    "low" -> Ok(Low)
    "medium" -> Ok(Medium)
    "high" -> Ok(High)
    "xhigh" -> Ok(XHigh)
    "max" -> Ok(Max)
    _ -> Error(Nil)
  }
}

/// The efforts `names` spell, lowest first, leaving out a name that is none.
pub fn parse_efforts(names: List(String)) -> List(Effort) {
  list.filter_map(names, parse_effort)
  |> list.unique
  |> list.sort(compare_effort)
}

/// Orders efforts lowest first.
pub fn compare_effort(a: Effort, b: Effort) -> order.Order {
  int.compare(effort_rank(a), effort_rank(b))
}

/// `wanted` when `offered` holds it, else the highest offered level below it,
/// else the lowest above it; `None` when nothing is offered. Stepping down
/// never turns reasoning off.
pub fn nearest_effort(wanted: Effort, offered: List(Effort)) -> Option(Effort) {
  let rank = effort_rank(wanted)
  let below =
    list.filter(offered, fn(level) {
      level == wanted || effort_rank(level) < rank && level != NoReasoning
    })
  let above = list.filter(offered, fn(level) { effort_rank(level) > rank })
  list.max(below, compare_effort)
  |> result.lazy_or(fn() { list.max(above, fn(a, b) { compare_effort(b, a) }) })
  |> option.from_result
}

/// `request` asking for the level in `offered` nearest the one it asks for,
/// by `nearest_effort`, and for none when `offered` is empty: the rule a
/// provider applies with the levels its catalog lists for the model.
pub fn within_efforts(request: Request, offered: List(Effort)) -> Request {
  let effort = option.then(request.options.effort, nearest_effort(_, offered))
  Request(..request, options: Options(..request.options, effort: effort))
}

fn effort_rank(effort: Effort) -> Int {
  case effort {
    NoReasoning -> 0
    Minimal -> 1
    Low -> 2
    Medium -> 3
    High -> 4
    XHigh -> 5
    Max -> 6
  }
}

/// Request controls; `None` and `[]` keep the provider's default.
/// A provider applies the ones its wire can express.
pub type Options {
  Options(
    temperature: Option(Float),
    top_p: Option(Float),
    stop: List(String),
    tool_choice: Option(ToolChoice),
    parallel_tool_calls: Option(Bool),
    /// The reasoning effort to ask for; `None` leaves it to the provider.
    effort: Option(Effort),
    /// Explicit provider processing tier; absent keeps its normal default.
    service_tier: Option(String),
    /// Explicit Codex-only cyber program. Never interpreted as a model ID.
    cyber_access: Option(String),
    format: Option(Format),
    /// Whether the request asks the provider to write a prompt cache. A
    /// one-off request, such as a summary nobody sends again, should not
    /// pay for a write; providers that cache implicitly ignore it.
    cache: Bool,
    /// Whether a rate-limited request may wait for room or move to another
    /// account. One racing a cache's expiry gives up at its first limit.
    patient: Bool,
    /// The most output, thinking included, the model's window leaves after
    /// this request's prompt, when the catalogue knows the window. A wire that
    /// adds a thinking budget on top of `max_output_tokens` keeps the sum
    /// within it.
    output_room: Option(Int),
    /// How many leading bytes of `instructions` every session shares: the base
    /// prompt and tool docs, before the workspace's context. A wire that marks
    /// cache prefixes ends one there, so a new session reads them from cache;
    /// 0 marks none.
    shared_instructions: Int,
    purpose: Purpose,
  )
}

pub const defaults =
  Options(
    None,
    None,
    [],
    None,
    None,
    None,
    None,
    None,
    None,
    True,
    True,
    None,
    0,
    GeneralRequest,
  )

/// `request`'s instructions cut after the start every session shares
/// (`shared_instructions`), when there is something on both sides.
pub fn split_instructions(request: Request) -> Option(#(String, String)) {
  let shared = request.options.shared_instructions
  use <- bool.guard(shared <= 0, None)
  use text <- option.then(request.instructions)
  let bytes = bit_array.from_string(text)
  let rest = bit_array.byte_size(bytes) - shared
  case bit_array.slice(bytes, 0, shared), bit_array.slice(bytes, shared, rest) {
    Ok(head), Ok(tail) if rest > 0 ->
      case bit_array.to_string(head), bit_array.to_string(tail) {
        Ok(head), Ok(tail) -> Some(#(head, tail))
        _, _ -> None
      }
    _, _ -> None
  }
}

pub type ToolChoice {
  AnyTool
  NoTool
  AutoTool
  NamedTool(String)
}

/// Structured output: any JSON object, or one matching `schema`.
pub type Format {
  JsonObject
  JsonSchema(name: String, schema: Json, strict: Bool)
}

/// An unmodified provider output object, including opaque replay fields, and
/// its JSON, encoded once: every request and size estimate reuses it.
pub opaque type ReplayItem {
  ReplayItem(protocol: Protocol, value: Dynamic, json: String)
}

pub fn replay_protocol(item: ReplayItem) -> Protocol {
  item.protocol
}

pub fn replay_decoder(protocol: Protocol) -> decode.Decoder(ReplayItem) {
  use value <- decode.then(decode.dynamic)
  case protocol {
    Responses -> {
      use _ <- decode.field("type", decode.string)
      decode.success(replay_item(protocol, value))
    }
    ChatCompletions -> {
      use role <- decode.field("role", decode.string)
      case role {
        "assistant" -> decode.success(replay_item(protocol, value))
        _ ->
          decode.failure(ReplayItem(protocol, value, ""), "assistant message")
      }
    }
  }
}

/// A replay item for `value`, which it re-reads from its own JSON so that
/// unescaped strings share those bytes instead of holding a second copy:
/// OTP's `json:decode` returns unescaped strings as sub-binaries of its input.
pub fn replay_item(protocol: Protocol, value: Dynamic) -> ReplayItem {
  let json = albedo_json.encode(value)
  ReplayItem(protocol, json_decode(json), json)
}

/// The item's decoded object.
pub fn replay_value(item: ReplayItem) -> Dynamic {
  item.value
}

@external(erlang, "json", "decode")
fn json_decode(json: String) -> Dynamic

pub fn replay_json(item: ReplayItem) -> Json {
  preencoded(item.json)
}

/// Whether the item's object has `field`.
pub fn replay_has(item: ReplayItem, field: String) -> Bool {
  decode.run(item.value, decode.at([field], decode.dynamic)) |> result.is_ok
}

/// The item's JSON with `field` added first, which the item must lack. The
/// stored JSON is spliced in, not copied.
pub fn replay_json_with(item: ReplayItem, field: String, value: Json) -> Json {
  case item.json {
    "{" <> rest ->
      iodata([
        raw("{"),
        json.string(field),
        raw(":"),
        value,
        raw(","),
        raw(rest),
      ])
    _ -> panic as "a replay item's JSON is an object"
  }
}

/// The size of the item's JSON in bytes.
pub fn replay_bytes(item: ReplayItem) -> Int {
  string.byte_size(item.json)
}

/// Encoded JSON is already a valid `Json` on Erlang; a binary passes through.
@external(erlang, "erlang", "iolist_to_binary")
fn preencoded(json: String) -> Json

/// Decode a saved provider item with a caller-selected typed view.
pub fn inspect_item(
  item: ReplayItem,
  decoder: decode.Decoder(a),
) -> Result(a, List(decode.DecodeError)) {
  decode.run(item.value, decoder)
}

/// A decoded JSON value re-encoded, unchanged, for the adapters that decode
/// with `decode.dynamic` and must emit exactly what they read.
pub fn encode_value(value: Dynamic) -> Json {
  albedo_json.to_json(value)
}

/// A base64 image payload as a JSON string; a stored payload reads lazily.
pub fn base64_string(data: ImageData) -> Json {
  case data {
    StoredData(size:, read:, ..) ->
      iodata([raw("\""), stored_payload(size, read), raw("\"")])
    InlineData(data) -> json.string(data)
  }
}

/// A `data:` URL as a JSON string without concatenating the payload first.
/// The base64 alphabet needs no JSON escaping, so clean data is emitted as
/// is. A stored payload is always clean (see `stored_image`) and reads lazily.
pub fn data_url(mime_type: String, data: ImageData) -> Json {
  let prefix = raw("\"data:" <> mime_type <> ";base64,")
  case data {
    StoredData(size:, read:, ..) ->
      iodata([prefix, stored_payload(size, read), raw("\"")])
    InlineData(data) ->
      case base64_clean(bit_array.from_string(data)) {
        True -> iodata([prefix, raw(data), raw("\"")])
        False -> json.string("data:" <> mime_type <> ";base64," <> data)
      }
  }
}

fn base64_clean(data: BitArray) -> Bool {
  case data {
    <<byte, rest:bytes>>
      if byte >= 0x41
      && byte <= 0x5A
      || byte >= 0x61
      && byte <= 0x7A
      || byte >= 0x30
      && byte <= 0x39
      || byte == 0x2B
      || byte == 0x2F
      || byte == 0x3D
    -> base64_clean(rest)
    <<>> -> True
    _ -> False
  }
}

/// A stored payload as a deferred body part, which the streaming transport
/// reads only while it writes the request, so at most one image payload is
/// held at a time. Nothing else may serialize a body that holds one.
fn stored_payload(size: Int, read: fn() -> Result(String, Nil)) -> Json {
  coerce(
    request_body.deferred(size, fn() {
      result.map(read(), bit_array.from_string)
    }),
  )
}

// Encoded JSON is iodata on Erlang, so text and JSON pieces join as a list.
fn iodata(parts: List(Json)) -> Json {
  coerce(parts)
}

fn raw(text: String) -> Json {
  coerce(text)
}

@external(erlang, "gleam_stdlib", "identity")
fn coerce(value: a) -> b

pub type ToolCall {
  ToolCall(id: String, name: String, arguments: String)
}

/// Where a request asks its provider to end a cached prefix, and how long
/// that entry should live. Providers that cache on their own get none.
pub type CacheMark {
  CacheMark(through: CacheSpan, ttl_seconds: Int)
}

/// The part of a request a cached prefix runs through, in prefix order.
pub type CacheSpan {
  ToolsSpan
  /// Through the shared start of the system prompt (`shared_instructions`).
  SharedSystemSpan
  SystemSpan
  /// Through the projected input at this index.
  InputSpan(index: Int)
}

pub type Usage {
  Usage(
    /// Whole input context: cached reads and new cache writes included.
    input_tokens: Int,
    output_tokens: Int,
    cached_input_tokens: Option(Int),
    cache_creation_tokens: Option(Int),
    /// Cache writes the provider splits by TTL, when it reports the split.
    cache_write_5m_tokens: Option(Int),
    cache_write_1h_tokens: Option(Int),
    /// Tokens the provider names as reasoning, separate from its output
    /// count when it does. Antigravity folds thoughts into output and also
    /// reports the thought count here.
    reasoning_tokens: Option(Int),
  )
}

/// Usage as a provider reports it, with cached reads when it names them.
/// Chat Completions and the Responses API name the same fields differently.
pub fn usage_decoder(
  input_tokens: String,
  output_tokens: String,
  input_tokens_details: String,
  output_tokens_details: String,
) -> decode.Decoder(Usage) {
  use input <- decode.field(input_tokens, decode.int)
  use output <- decode.field(output_tokens, decode.int)
  use details <- decode.optional_field(
    input_tokens_details,
    None,
    decode.optional(cached_tokens_decoder()),
  )
  use reasoning <- decode.optional_field(
    output_tokens_details,
    None,
    decode.optional(reasoning_tokens_decoder()),
  )
  decode.success(Usage(
    input,
    output,
    option.flatten(details),
    None,
    None,
    None,
    option.flatten(reasoning),
  ))
}

fn cached_tokens_decoder() -> decode.Decoder(Option(Int)) {
  decode.optional_field(
    "cached_tokens",
    None,
    decode.optional(decode.int),
    decode.success,
  )
}

fn reasoning_tokens_decoder() -> decode.Decoder(Option(Int)) {
  decode.optional_field(
    "reasoning_tokens",
    None,
    decode.optional(decode.int),
    decode.success,
  )
}

/// The cost that a provider reported for one call, in US dollars. A gateway can
/// name more than one figure for the same call: a plan that covered the call
/// still says what it counted, and a call that the plan included still has a
/// list price. A reader names only the figures that it was told to read, and a
/// zero is never one of them. OpenCode reports `cost: 0` for a call that its
/// plan covered and names the allowance instead.
pub type Cost {
  Cost(
    /// Money charged to a balance or a key.
    charged_usd: Option(Float),
    /// Money counted against a plan that is already paid for: a Copilot AI
    /// credit or an OpenCode Go allowance.
    counted_usd: Option(Float),
    /// The list price of the call, when nothing was charged for it.
    listed_usd: Option(Float),
  )
}

pub type Finish {
  Complete
  ToolCalls
  LengthLimit
  ContentFiltered
  OtherFinish(String)
}

pub type Turn {
  Turn(
    response_id: Option(String),
    output: List(ReplayItem),
    tool_calls: List(ToolCall),
    usage: Option(Usage),
    finish: Finish,
    /// How long the model spent thinking before it answered, when it did:
    /// each spell runs from the event before its thinking to the one after.
    thought_ms: Option(Int),
    /// The exact provider output index for each completed native tool call.
    /// This correlates streamed argument deltas with calls after provider ID
    /// deduplication without relying on list position.
    call_indices: List(#(String, Int)),
  )
}

pub type Event {
  Started(response_id: String)
  TextDelta(output_index: Int, content_index: Int, text: String)
  /// Reasoning text, streamed separately from the user-visible answer.
  ThinkingDelta(text: String)
  /// A fragment of a call's arguments; name is the tool it calls, or empty
  /// until the provider has said.
  ArgumentsDelta(output_index: Int, name: String, text: String)
  /// The response's headers arrived with this status: the provider accepted
  /// the request, and a 2xx one is generating it.
  Responded(status: Int)
  /// A response that is not 2xx arrived with these headers, before its body
  /// becomes the `Refused` error. A provider that reads its limits from headers
  /// (Claude's subscription rate limits) hears them here; everything else
  /// ignores it.
  RefusalHeaders(status: Int, headers: List(#(String, String)))
  /// What the provider has metered for the response so far, as its latest
  /// chunk reported it. Gemini routes report usage on intermediate chunks,
  /// so a call that fails midway still says what it cost.
  Metered(usage: Usage, total_tokens: Option(Int))
  /// Which model build served the response, and the provider's trace id for
  /// it, when the provider names them.
  Served(model_version: Option(String), trace_id: Option(String))
  /// The cost that the provider reports for the call, when it names one beside
  /// its usage. GitHub Copilot bills a subscription in AI credits, and a
  /// per-token gateway brings its own price.
  Billed(cost: Cost)
}

/// The first response id starts the turn and stays its id. A provider that
/// names a different one on a later event is naming the response its own way,
/// not starting another: GitHub Copilot mints a fresh opaque id per event, and
/// the terminal one carries the turn's usage. Interleaving two responses cannot
/// reach here anyway, since one turn is one response body.
pub fn merge_response_id(
  current: Option(String),
  incoming: Option(String),
) -> #(Option(String), List(Event)) {
  case current, incoming {
    None, Some(id) -> #(Some(id), [Started(id)])
    _, _ -> #(current, [])
  }
}

pub type Control {
  Continue
  Stop
}

/// How far a request had come when its budget ran out. From
/// `AwaitingFirstEvent` on, the provider had accepted the request and was
/// generating it, billing for the work as it went.
pub type TimeoutPhase {
  Connecting
  AwaitingHeaders
  AwaitingFirstEvent
  Streaming
}

/// Whether the provider had accepted the request when it timed out.
pub fn accepted(phase: TimeoutPhase) -> Bool {
  case phase {
    Connecting | AwaitingHeaders -> False
    AwaitingFirstEvent | Streaming -> True
  }
}

/// The phase as request rows and messages spell it.
pub fn phase_name(phase: TimeoutPhase) -> String {
  case phase {
    Connecting -> "connecting"
    AwaitingHeaders -> "awaiting headers"
    AwaitingFirstEvent -> "awaiting the first event"
    Streaming -> "streaming"
  }
}

pub type Error {
  InvalidRequest(String)
  ConnectionError(String)
  /// No byte came for `waited_ms` while the request was in `phase`.
  Timeout(phase: TimeoutPhase, waited_ms: Int)
  Cancelled
  InvalidEvent(String)
  EventTooLarge
  UnexpectedEnd
  Unsupported(String)
  /// The provider answered with a failure, decoded once by the wire that
  /// spoke to it. `status` is the HTTP status when one carried it; `detail` is
  /// the provider's own words, for people and logs, never for decisions.
  Refused(reason: Refusal, status: Option(Int), detail: String)
}

/// Why a provider refused or failed a request, in the terms generic code
/// decides on. A provider maps its own error vocabulary into these.
pub type Refusal {
  /// The key or token was wrong, expired or revoked.
  CredentialRejected
  /// The account may not use this provider until a person acts on it.
  AccountBlocked(block: Block)
  /// A rate or usage limit was reached.
  RateLimited(limit: RateLimit)
  /// The provider does not serve this model to this account, key or region.
  ModelUnavailable
  /// The prompt does not fit the model's context window.
  ContextTooLong
  /// Reasoning replayed from earlier turns, such as a thought signature, was
  /// refused; the request may go again without it.
  ReplayRejected
  /// The request was refused for what it says; `category` is the provider's
  /// name for the policy, when it gives one.
  ContentRefused(category: Option(String))
  /// The provider is overloaded or briefly down; worth retrying.
  Unavailable
  /// Any other refusal of the request as sent.
  Rejected
  /// Any other failure on the provider's side.
  Failed
}

pub type Block {
  /// Suspended by the provider, with its own words and appeal link.
  Suspended(message: String, appeal: String)
  /// The provider wants the account verified at `url` first.
  NeedsVerification(url: String)
  /// The account has no access to this provider or model.
  NotEntitled
  /// The account's balance or credit ran out.
  OutOfCredit
}

/// What a limit said about the account that hit it. `limit` is None when the
/// provider did not say whose limit it was; `until_ms` is when it lifts, in
/// epoch milliseconds, and `scope` the quota it counts against, when named.
pub type RateLimit {
  RateLimit(limit: Option(Limit), until_ms: Option(Int), scope: Option(String))
}

pub type Limit {
  /// Seconds to minutes, e.g. a burst or tokens-per-minute cap.
  Brief
  /// Hours or more, e.g. a spent quota or an unpaid balance.
  Lasting
}
