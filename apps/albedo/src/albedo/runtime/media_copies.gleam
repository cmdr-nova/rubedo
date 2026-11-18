//// Clips sent to a model as the copy it takes in. A provider declares how
//// much of a clip its model uses (`types.Fidelity`); a clip in history is sent
//// with every request, so one past that goes out re-encoded to those bounds,
//// when ffmpeg makes it meaningfully smaller. The transcript, history reads
//// and the image route keep the original, and a model that takes more is
//// sent the original again.
////
//// A copy is made once per payload and profile and kept in `image_copies`,
//// a failed or no smaller one too, so every request on one model carries the
//// same bytes and a clip ffmpeg cannot shrink is not encoded again. An encode
//// cut short is tried again after `retry_ms`. Without ffmpeg nothing is
//// recorded, and the clip is sent as it is.

import albedo/storage/images as stored_images
import albedo_clock
import albedo_image
import albedo_model as types
import albedo_process/lock
import albedo_sdk/store
import albedo_sdk/transcode
import gleam/bit_array
import gleam/dict
import gleam/erlang/process
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Clips smaller than this are sent as they are: a copy saves too little to
/// pay for an encode.
const smallest = 262_144

/// How long a clip whose encode was cut short is sent as it is before the
/// encode is tried again: long enough that a slow encode does not hold up
/// every request, short enough that a busy moment does not last a session.
const retry_ms = 600_000

/// How many encodes run at once across the daemon: each is a whole ffmpeg
/// process, and a model switch can ask for a copy of every clip in history.
const encoders = 2

/// Names the encoder arguments a profile was made with. Change it with them,
/// so new arguments make new copies rather than reuse old ones.
const version = "1"

/// The key two requests that want one copy serialise on.
type Copying {
  Copying(source: String, profile: String)
}

/// One of the `encoders` slots an encode holds while it runs.
type Encoder {
  Encoder(slot: Int)
}

/// One copy a clip can have: its profile, MIME type, how the note names it,
/// and the encode that makes it.
type Plan {
  Plan(
    profile: String,
    mime_type: String,
    description: String,
    encode: fn(BitArray) -> Result(BitArray, transcode.Failure),
  )
}

/// `inputs` with every clip `limits` says its model takes less of swapped for
/// its copy, and a note in each message that carries one. Clips the model does
/// not read are left for `types.readable_input`.
pub fn apply(
  ledger: store.Store,
  limits: types.ImageLimits,
  inputs: List(types.Input),
) -> List(types.Input) {
  list.map(inputs, fn(input) {
    case input {
      types.UserImage(text, images) -> {
        let #(images, note) = swap(ledger, limits, images)
        types.UserImage(text <> note, images)
      }
      types.ToolOutput(id, output, images) -> {
        let #(images, note) = swap(ledger, limits, images)
        types.ToolOutput(id, output <> note, images)
      }
      _ -> input
    }
  })
}

/// The base64 bytes of the clips `inputs` hold as `limits`' model receives
/// them: each as the copy made for it, or as it is when none was. It reads no
/// payload and encodes nothing, so admission can sum a whole history.
pub fn held(
  ledger: store.Store,
  limits: types.ImageLimits,
  inputs: List(types.Input),
) -> Int {
  list.fold(inputs, 0, fn(total, input) {
    case types.readable_input(limits, input) {
      types.UserImage(_, images) | types.ToolOutput(_, _, images) ->
        list.fold(images, total, fn(total, image) {
          case types.media_kind(image) {
            types.Picture -> total
            _ -> total + sent_size(ledger, limits, image)
          }
        })
      _ -> total
    }
  })
}

/// A stored clip's copy may already be made; an inline one is new.
fn sent_size(
  ledger: store.Store,
  limits: types.ImageLimits,
  image: types.Image,
) -> Int {
  let copied = case types.image_data(image), plan(limits, image) {
    types.StoredData(hash:, ..), Some(plan) ->
      case stored_images.copy(ledger, hash, plan.profile) {
        Ok(Some(stored_images.Copied(bytes:, ..))) -> Some(base64_size(bytes))
        _ -> None
      }
    _, _ -> None
  }
  option.unwrap(copied, types.image_size(image))
}

fn swap(
  ledger: store.Store,
  limits: types.ImageLimits,
  images: List(types.Image),
) -> #(List(types.Image), String) {
  let #(copied, images) =
    list.map_fold(images, [], fn(copied, image) {
      case plan(limits, image) {
        None -> #(copied, image)
        Some(plan) ->
          case copy(ledger, image, plan) {
            Ok(copy) -> #([plan.description, ..copied], copy)
            Error(Nil) -> #(copied, image)
          }
      }
    })
  let note =
    copied
    |> list.fold(dict.new(), fn(counts, description) {
      dict.upsert(counts, description, fn(count) { option.unwrap(count, 0) + 1 })
    })
    |> dict.to_list
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
    |> list.map(fn(entry) {
      "\n["
      <> int.to_string(entry.1)
      <> " clip(s) sent re-encoded as "
      <> entry.0
      <> "]"
    })
    |> string.concat
  #(images, note)
}

/// The copy `limits` calls for `image`, if any.
fn plan(limits: types.ImageLimits, image: types.Image) -> Option(Plan) {
  let #(mime_type, _, _, bytes) = types.image_meta(image)
  let fidelity = limits.fidelity
  let readable = list.contains(limits.media, mime_type)
  case types.media_kind(image), fidelity.audio, fidelity.video {
    _, _, _ if !readable || bytes < smallest -> None
    types.Audio, Some(audio), _ ->
      case
        list.contains(audio.sources, mime_type)
        && list.contains(limits.media, "audio/mpeg")
      {
        True ->
          Some(
            Plan(
              profile: string.join(
                [version, "mp3", ..sound_profile(audio)],
                ":",
              ),
              mime_type: "audio/mpeg",
              description: sound(audio) <> " MP3",
              encode: transcode.audio(_, audio),
            ),
          )
        False -> None
      }
    types.Video, _, Some(video) ->
      case list.contains(limits.media, "video/mp4") {
        True -> {
          let fps = option.unwrap(types.clip_fps(image), video.fps)
          Some(
            Plan(
              profile: string.join(
                [
                  version,
                  "mp4",
                  int.to_string(video.edge),
                  float.to_string(fps),
                  ..sound_profile(video.audio)
                ],
                ":",
              ),
              mime_type: "video/mp4",
              description: "H.264 MP4 at "
                <> types.decimal(fps)
                <> " fps within "
                <> int.to_string(video.edge)
                <> " px, with "
                <> sound(video.audio)
                <> " sound",
              encode: transcode.video(_, video, fps),
            ),
          )
        }
        False -> None
      }
    _, _, _ -> None
  }
}

fn sound_profile(audio: types.AudioCopy) -> List(String) {
  [int.to_string(audio.rate), int.to_string(audio.kbps)]
}

fn sound(audio: types.AudioCopy) -> String {
  types.decimal(int.to_float(audio.rate) /. 1000.0) <> " kHz mono"
}

/// The stored copy of `image` to `plan`, made now when none was tried yet.
fn copy(
  ledger: store.Store,
  image: types.Image,
  plan: Plan,
) -> Result(types.Image, Nil) {
  let source = types.image_identity(image)
  case stored_images.copy(ledger, source, plan.profile) {
    Ok(Some(found)) -> copied(ledger, image, source, plan, found)
    Ok(None) ->
      case transcode.available() {
        True -> {
          make(ledger, image, source, plan)
          case stored_images.copy(ledger, source, plan.profile) {
            Ok(Some(found)) -> copied(ledger, image, source, plan, found)
            _ -> Error(Nil)
          }
        }
        False -> Error(Nil)
      }
    Error(_) -> Error(Nil)
  }
}

/// The copy as a stored image, whose payload is read only while a request
/// body is written, asking for the frame rate `image` does.
fn copied(
  ledger: store.Store,
  image: types.Image,
  source: String,
  plan: Plan,
  found: stored_images.Copy,
) -> Result(types.Image, Nil) {
  case found {
    stored_images.Uncopied(_) -> Error(Nil)
    stored_images.Copied(mime_type, hash, bytes) ->
      types.stored_image(
        mime_type,
        hash,
        base64_size(bytes),
        fn() { stored_images.copy_payload(ledger, source, plan.profile) },
        0,
        0,
        bytes,
      )
      |> result.try(types.with_fps(_, types.clip_fps(image)))
      |> result.replace_error(Nil)
  }
}

/// Encodes and records the copy in a process of its own, so a request that
/// is cancelled meanwhile does not waste it, under a lock per copy, so a
/// second request that wants it waits for the first rather than encoding
/// again, and in one of the `encoders` slots its key hashes to. A request that waits past the encode's deadline twice over sends
/// the original, and finds the copy next time.
fn make(
  ledger: store.Store,
  image: types.Image,
  source: String,
  plan: Plan,
) -> Nil {
  let worker =
    process.spawn_unlinked(fn() {
      let _ =
        lock.hold(Copying(source, plan.profile), lock.Forever, fn() {
          case stored_images.copy(ledger, source, plan.profile) {
            Ok(None) -> {
              let slot = Encoder(phash2(#(source, plan.profile), encoders))
              lock.hold(slot, lock.Forever, fn() {
                // A payload that cannot be read now is not a failed encode.
                case payload(image) {
                  Ok(bytes) -> save(ledger, image, source, plan, bytes)
                  Error(Nil) -> Ok(Nil)
                }
              })
              |> result.replace_error("no encoder slot was granted")
              |> result.flatten
            }
            _ -> Ok(Nil)
          }
        })
      Nil
    })
  let monitor = process.monitor(worker)
  let _ =
    process.new_selector()
    |> process.select_specific_monitor(monitor, fn(_) { Nil })
    |> process.selector_receive(2 * transcode.timeout_ms + 10_000)
  process.demonitor_process(monitor)
}

/// Encodes `bytes` to `plan` and records what came of it.
fn save(
  ledger: store.Store,
  image: types.Image,
  source: String,
  plan: Plan,
  bytes: BitArray,
) -> Result(Nil, String) {
  let made =
    plan.encode(bytes)
    |> result.try(fn(copy) {
      meaningful(copy, image)
      |> result.try(readable(_, plan.mime_type))
      |> result.map_error(transcode.Failed)
    })
  let retry_at = case made {
    Error(transcode.Interrupted(_)) -> Some(albedo_clock.system_ms() + retry_ms)
    _ -> None
  }
  made
  |> result.map_error(fn(failure) { failure.reason })
  |> stored_images.save_copy(ledger, source, plan.profile, _, retry_at)
}

/// A copy saves enough to be sent instead when it is at most three quarters
/// of its source.
fn meaningful(copy: BitArray, image: types.Image) -> Result(BitArray, String) {
  let #(_, _, _, original) = types.image_meta(image)
  case bit_array.byte_size(copy) * 4 <= original * 3 {
    True -> Ok(copy)
    False -> Error("the copy saves less than a quarter")
  }
}

/// A copy is kept only as the type planned, whole as albedo reads clips.
fn readable(
  copy: BitArray,
  mime_type: String,
) -> Result(#(String, BitArray), String) {
  let read =
    albedo_image.inspect_media(
      bit_array.base64_encode(copy, True),
      types.max_clip_bytes,
    )
  case read {
    Ok(albedo_image.Image(mime_type: read, ..)) if read == mime_type ->
      Ok(#(mime_type, copy))
    Ok(albedo_image.Image(mime_type: read, ..)) ->
      Error("ffmpeg wrote " <> read <> ", not " <> mime_type)
    Error(Nil) -> Error("ffmpeg wrote a clip albedo cannot read")
  }
}

fn base64_size(bytes: Int) -> Int {
  4 * { { bytes + 2 } / 3 }
}

fn payload(image: types.Image) -> Result(BitArray, Nil) {
  case types.image_data(image) {
    types.InlineData(data) -> Ok(data)
    types.StoredData(read:, ..) -> read()
  }
  |> result.try(bit_array.base64_decode)
}

@external(erlang, "erlang", "phash2")
fn phash2(term: a, range: Int) -> Int
