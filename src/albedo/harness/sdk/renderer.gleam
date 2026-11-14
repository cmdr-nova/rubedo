//// The optional `albedo-render` binary built from `native/render`. It runs
//// as a subprocess, so a crash is an error, never a daemon loss. Give each
//// render its own scratch directory with `in_scratch`, so concurrent renders
//// cannot collide.

import albedo/harness/sdk/protect
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/erlang/atom
import gleam/erlang/charlist.{type Charlist}
import gleam/result

/// One line of the renderer's report.
pub type Line {
  /// `image PATH WxH`: the renderer wrote an image of that size to `path`.
  Image(path: String, width: Int, height: Int)
  /// An empty line.
  Blank
  /// Anything else.
  Unparseable
}

/// The renderer's stdout with stderr merged in, after it exits with status 0.
/// The error says why it could not run, quotes its output when it failed,
/// or reports that it timed out after 30 seconds.
@external(erlang, "albedo_render", "run")
pub fn run(args: List(String)) -> Result(BitArray, String)

/// Reads one line of the renderer's report, without its newline.
pub fn parse_line(line: BitArray) -> Line {
  let parsed = parse_image_line(line)
  let image = {
    use tag <- decode.field(0, atom.decoder())
    use path <- decode.field(1, decode.string)
    use width <- decode.field(2, decode.int)
    use height <- decode.field(3, decode.int)
    case atom.to_string(tag) {
      "ok" -> decode.success(Image(path:, width:, height:))
      _ -> decode.failure(Unparseable, "image line")
    }
  }
  case decode.run(parsed, image) {
    Ok(image) -> image
    Error(_) ->
      case parsed == atom.to_dynamic(atom.create("skip")) {
        True -> Blank
        False -> Unparseable
      }
  }
}

/// Runs `render` with a new scratch directory under `TMPDIR` named from
/// `prefix`, then deletes the directory and everything in it. When the
/// directory cannot be made, or `render` crashes, the result is
/// `Error(crashed)`.
pub fn in_scratch(
  prefix: String,
  crashed: String,
  render: fn(String) -> Result(a, String),
) -> Result(a, String) {
  let directory = scratch(charlist.from_string(prefix)) |> charlist.to_string
  let outcome =
    protect.attempt(fn() {
      case make_dir(directory) == atom.to_dynamic(atom.create("ok")) {
        True -> render(directory)
        False -> Error(crashed)
      }
    })
    |> result.map_error(fn(_) { crashed })
    |> result.flatten
  let _ = del_dir_r(directory)
  outcome
}

/// Makes the directory at `path`. Its parent must exist.
pub fn make_directory(path: String) -> Result(Nil, Nil) {
  case make_dir(path) == atom.to_dynamic(atom.create("ok")) {
    True -> Ok(Nil)
    False -> Error(Nil)
  }
}

/// Writes `text` to a renderer input file, replacing it. A failed write
/// surfaces as the renderer's own error about the missing input.
pub fn write_input(path: String, text: String) -> Nil {
  let _ = write_file(path, text)
  Nil
}

@external(erlang, "albedo_render", "parse_image_line")
fn parse_image_line(line: BitArray) -> Dynamic

@external(erlang, "albedo_render", "scratch")
fn scratch(prefix: Charlist) -> Charlist

@external(erlang, "file", "make_dir")
fn make_dir(path: String) -> Dynamic

@external(erlang, "file", "del_dir_r")
fn del_dir_r(path: String) -> Dynamic

@external(erlang, "file", "write_file")
fn write_file(path: String, text: String) -> Dynamic
