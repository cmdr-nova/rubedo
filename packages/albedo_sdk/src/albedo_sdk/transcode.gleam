import albedo_file
import albedo_model as types
import albedo_ports/subprocess
import albedo_sdk/renderer
import gleam/bit_array
import gleam/float
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result

/// a 20 MiB video takes seconds, the rest is headroom for a loaded machine.
pub const timeout_ms = 120_000

pub type Failure {
  /// the encode fails again. it is kept as failed rather than tried again.
  Failed(reason: String)
  /// cut short by a deadline or a signal. the copy is tried again later.
  Interrupted(reason: String)
}

pub fn available() -> Bool {
  result.is_ok(subprocess.on_path("ffmpeg"))
}

pub fn audio(
  bytes: BitArray,
  copy: types.AudioCopy,
) -> Result(BitArray, Failure) {
  encode(
    bytes,
    "mp3",
    list.flatten([["-vn"], sound(copy, "libmp3lame"), ["-f", "mp3"]]),
  )
}

pub fn video(
  bytes: BitArray,
  copy: types.VideoCopy,
  fps: Float,
) -> Result(BitArray, Failure) {
  let edge = int.to_string(copy.edge)
  let frames =
    "fps="
    <> float.to_string(fps)
    <> ",scale=w='min("
    <> edge
    <> ",iw)':h='min("
    <> edge
    <> ",ih)':force_original_aspect_ratio=decrease:force_divisible_by=2"
  encode(
    bytes,
    "mp4",
    list.flatten([
      [
        "-map", "0:v:0", "-map", "0:a:0?", "-vf", frames, "-c:v", "libx264",
        "-preset", "veryfast", "-crf", "28", "-pix_fmt", "yuv420p",
      ],
      sound(copy.audio, "aac"),
      ["-movflags", "+faststart", "-f", "mp4"],
    ]),
  )
}

fn sound(copy: types.AudioCopy, codec: String) -> List(String) {
  [
    "-ac",
    "1",
    "-ar",
    int.to_string(copy.rate),
    "-c:a",
    codec,
    "-b:a",
    int.to_string(copy.kbps) <> "k",
  ]
}

fn encode(
  bytes: BitArray,
  extension: String,
  arguments: List(String),
) -> Result(BitArray, Failure) {
  use ffmpeg <- result.try(
    subprocess.on_path("ffmpeg")
    |> result.replace_error(Interrupted("ffmpeg is not on PATH")),
  )
  let failed = Interrupted("ffmpeg could not encode the clip")
  use scratch <- renderer.in_scratch("albedo-transcode-", failed)
  let input = albedo_file.join(scratch, "in")
  let output = albedo_file.join(scratch, "out." <> extension)
  use Nil <- result.try(
    albedo_file.write_private(input, bytes) |> result.replace_error(failed),
  )
  let arguments =
    list.flatten([
      [
        "-nostdin", "-hide_banner", "-loglevel", "error", "-i", input,
        "-map_metadata", "-1",
      ],
      arguments,
      ["-y", output],
    ])
  let size = bit_array.byte_size(bytes)
  case subprocess.run(ffmpeg, arguments, None, [], timeout_ms, Some(4096)) {
    subprocess.TimedOut -> Error(Interrupted("ffmpeg timed out"))
    subprocess.Exited(0, _) ->
      // a copy past the source's size is never used. the read stops there.
      case albedo_file.read_prefix(output, size) {
        Ok(<<>>) -> Error(Failed("ffmpeg wrote nothing"))
        Ok(copy) ->
          case bit_array.byte_size(copy) < size {
            True -> Ok(copy)
            False -> Error(Failed("the copy is no smaller"))
          }
        Error(_) -> Error(failed)
      }
    // a signal exits 128 plus its number, and ffmpeg exits 255 when stopped by one.
    subprocess.Exited(status, _) if status > 128 ->
      Error(Interrupted(
        "ffmpeg was stopped with status " <> int.to_string(status),
      ))
    subprocess.Exited(status, _) ->
      Error(Failed("ffmpeg exited with status " <> int.to_string(status)))
  }
}
